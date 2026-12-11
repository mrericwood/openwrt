// Core daemon controller orchestrating config, whitelist, discovery, collector,
// shaper, engine, and store with dependency-injected sys_adapter.

import * as config_mod from './config.uc';
import * as whitelist_mod from './whitelist.uc';
import * as discovery_mod from './discovery.uc';
import * as collector_mod from './collector.uc';
import * as shaper_mod from './shaper.uc';
import * as engine_mod from './engine.uc';
import * as store_mod from './store.uc';

function safe_log(sys, level, msg) {
	if (sys && type(sys.log_syslog) == 'function')
		sys.log_syslog(level, msg);
}

function extract_whitelist_targets(entries) {
	let targets = [];
	if (type(entries) != 'array')
		return targets;
	for (let entry in entries) {
		if (type(entry) == 'string')
			push(targets, entry);
		else if (type(entry) == 'object' && type(entry.target) == 'string')
			push(targets, entry.target);
	}
	return targets;
}

function parse_nonneg_int(raw, def) {
	if (raw == null)
		return def;
	if (type(raw) == 'int')
		return raw >= 0 ? raw : null;
	if (type(raw) == 'double') {
		let v = int(raw);
		return (v >= 0 && v == raw) ? v : null;
	}
	if (type(raw) == 'string') {
		let s = trim(raw);
		if (s == '')
			return def;
		if (!match(s, /^[0-9]+$/))
			return null;
		return int(s);
	}
	return null;
}

/**
 * Create a daemon controller instance bound to the given sys_adapter.
 */
export function create_controller(sys, opts) {
	let options = (type(opts) == 'object') ? opts : {};
	let mods = (type(options.modules) == 'object') ? options.modules : {};

	let m_config = mods.config ?? config_mod;
	let m_whitelist = mods.whitelist ?? whitelist_mod;
	let m_discovery = mods.discovery ?? discovery_mod;
	let m_collector = mods.collector ?? collector_mod;
	let m_shaper = mods.shaper ?? shaper_mod;
	let m_engine = mods.engine ?? engine_mod;
	let m_store = mods.store ?? store_mod;

	let cfg_inst = m_config.create(sys);
	let store = m_store.create(sys, options.state_path, options.log_path, options.max_log_bytes);
	let wl = m_whitelist.create();

	let cfg = null;
	let discovery = null;
	let collector = null;
	let shaper = null;
	let engine = null;
	let running = false;

	function compile_whitelist(new_cfg) {
		let targets = extract_whitelist_targets(new_cfg.whitelist);
		let warnings = wl.compile(targets, new_cfg.lan_self_ips);
		for (let w in warnings)
			safe_log(sys, 'warning', sprintf('whitelist: %s', w));
		return warnings;
	}

	function apply_actions(actions) {
		if (!shaper || type(actions) != 'array')
			return;
		for (let act in actions) {
			if (type(act) != 'object' || !act.ip)
				continue;
			if (act.type == 'APPLY')
				shaper.apply_limit(act.ip, act.up_kbps, act.down_kbps);
			else if (act.type == 'REMOVE')
				shaper.remove_limit(act.ip);
		}
	}

	function record_events(events) {
		if (!store || type(events) != 'array')
			return;
		for (let ev in events)
			store.append_event(ev);
	}

	function apply_uci_manual_rules(new_cfg, now_mono, now_wall) {
		if (!engine || !new_cfg || type(new_cfg.manual_rules) != 'array')
			return false;

		let active_map = {};
		for (let r in engine.get_active_rules())
			active_map[r.ip] = true;

		let changed = false;
		for (let mr in new_cfg.manual_rules) {
			if (type(mr) != 'object' || !mr.ip)
				continue;
			if (exists(active_map, mr.ip))
				continue;
			if (wl.is_exempt(mr.ip, null))
				continue;
			if ((mr.up_kbps ?? 0) <= 0 && (mr.down_kbps ?? 0) <= 0)
				continue;

			let exp = int(mr.expire_at ?? 0);
			if (exp > 0 && exp <= now_wall)
				continue;

			let dur = (exp > 0) ? (exp - now_wall) : 0;
			engine.set_manual(mr.ip, mr.up_kbps, mr.down_kbps, dur, mr.comment ?? '', now_mono);
			active_map[mr.ip] = true;
			changed = true;
		}
		return changed;
	}

	function replay_active_rules() {
		if (!engine || !shaper)
			return 0;
		let rules = engine.get_active_rules();
		for (let r in rules)
			shaper.apply_limit(r.ip, r.up_kbps, r.down_kbps);
		return length(rules);
	}

	function activate_service(new_cfg) {
		let now_mono = sys.now_mono();
		let now_wall = sys.now_wall();

		discovery = m_discovery.create(sys, new_cfg.lan_ifname);
		collector = m_collector.create(sys, new_cfg.lan_ifname, new_cfg.wan_ifname);
		shaper = m_shaper.create(sys, new_cfg.lan_ifname, new_cfg.wan_ifname, new_cfg.clear_conntrack);
		engine = m_engine.create(new_cfg, wl);

		collector.init_table();
		shaper.init();
		discovery.refresh();

		let loaded = store.load_state(now_wall);
		let rest = engine.restore_rules(loaded.valid_rules, now_mono);
		let uci_added = apply_uci_manual_rules(new_cfg, now_mono, now_wall);

		let applied = replay_active_rules();
		if (length(loaded.expired_events) > 0 || rest.restored != length(loaded.valid_rules) || uci_added)
			store.save_state(engine.get_active_rules(), now_mono, now_wall);

		running = true;
		safe_log(sys, 'info', sprintf(
			'daemon started (lan=%s, wan=%s, restored=%d)',
			new_cfg.lan_ifname, new_cfg.wan_ifname, applied
		));

		return applied;
	}

	function start() {
		let cfg_res = cfg_inst.load();
		for (let err in cfg_res.errors)
			safe_log(sys, 'warning', sprintf('config: %s', err));

		cfg = cfg_res.config;
		compile_whitelist(cfg);

		if (!cfg.enabled) {
			discovery = m_discovery.create(sys, cfg.lan_ifname);
			collector = m_collector.create(sys, cfg.lan_ifname, cfg.wan_ifname);
			shaper = m_shaper.create(sys, cfg.lan_ifname, cfg.wan_ifname, cfg.clear_conntrack);
			engine = m_engine.create(cfg, wl);

			shaper.teardown();
			collector.destroy_table();
			running = false;
			safe_log(sys, 'info', 'daemon started in disabled/standby mode');

			return {
				ok: true,
				enabled: false,
				running: false,
				restored: 0,
				sample_interval: cfg.sample_interval,
				errors: cfg_res.errors
			};
		}

		let restored = activate_service(cfg);
		return {
			ok: true,
			enabled: true,
			running: true,
			restored: restored,
			sample_interval: cfg.sample_interval,
			errors: cfg_res.errors
		};
	}

	function step_tick() {
		if (!running || !cfg || !cfg.enabled) {
			return {
				ok: false,
				skipped: true,
				actions: [],
				events: []
			};
		}

		discovery.refresh();
		let samples = collector.sample();
		let now_mono = sys.now_mono();
		let now_wall = sys.now_wall();

		let res = engine.tick(samples, now_mono, discovery);
		apply_actions(res.actions);

		if (length(res.actions) > 0)
			store.save_state(engine.get_active_rules(), now_mono, now_wall);

		record_events(res.events);

		return {
			ok: true,
			skipped: false,
			actions: res.actions,
			events: res.events,
			snapshot: res.snapshot
		};
	}

	function handle_reload() {
		let cfg_res = cfg_inst.load();
		for (let err in cfg_res.errors)
			safe_log(sys, 'warning', sprintf('config reload: %s', err));

		let prev_cfg = cfg;
		let new_cfg = cfg_res.config;
		cfg = new_cfg;
		compile_whitelist(new_cfg);

		let now_mono = sys.now_mono();
		let now_wall = sys.now_wall();

		if (!new_cfg.enabled) {
			if (running && engine)
				store.save_state(engine.get_active_rules(), now_mono, now_wall);
			if (shaper)
				shaper.teardown();
			if (collector)
				collector.destroy_table();
			if (engine)
				engine.update_config(new_cfg, wl, now_mono);
			running = false;
			safe_log(sys, 'info', 'daemon reloaded: service disabled');
			return {
				ok: true,
				enabled: false,
				running: false,
				sample_interval: new_cfg.sample_interval,
				reloaded_rules: 0,
				errors: cfg_res.errors
			};
		}

		if (!running) {
			let restored = activate_service(new_cfg);
			return {
				ok: true,
				enabled: true,
				running: true,
				sample_interval: new_cfg.sample_interval,
				reloaded_rules: restored,
				errors: cfg_res.errors
			};
		}

		let upd = engine.update_config(new_cfg, wl, now_mono);
		apply_actions(upd.actions);
		record_events(upd.events);

		let ifaces_changed = !prev_cfg ||
			prev_cfg.lan_ifname != new_cfg.lan_ifname ||
			prev_cfg.wan_ifname != new_cfg.wan_ifname ||
			prev_cfg.clear_conntrack != new_cfg.clear_conntrack;

		if (ifaces_changed) {
			if (shaper)
				shaper.teardown();
			if (collector)
				collector.destroy_table();

			discovery = m_discovery.create(sys, new_cfg.lan_ifname);
			collector = m_collector.create(sys, new_cfg.lan_ifname, new_cfg.wan_ifname);
			shaper = m_shaper.create(sys, new_cfg.lan_ifname, new_cfg.wan_ifname, new_cfg.clear_conntrack);

			collector.init_table();
			shaper.init();
		} else {
			// Rebuild nft table (e.g. after fw4 restart) before replaying active rules
			collector.init_table();
		}

		discovery.refresh();
		let uci_added = apply_uci_manual_rules(new_cfg, now_mono, now_wall);
		let replayed = replay_active_rules();

		if (length(upd.actions) > 0 || uci_added)
			store.save_state(engine.get_active_rules(), now_mono, now_wall);

		safe_log(sys, 'info', sprintf(
			'daemon reloaded (lan=%s, wan=%s, active_rules=%d)',
			new_cfg.lan_ifname, new_cfg.wan_ifname, replayed
		));

		return {
			ok: true,
			enabled: true,
			running: true,
			sample_interval: new_cfg.sample_interval,
			reloaded_rules: replayed,
			actions: upd.actions,
			events: upd.events,
			errors: cfg_res.errors
		};
	}

	function handle_ubus(method, params) {
		let p = (type(params) == 'object') ? params : {};

		if (method == 'status') {
			if (!cfg)
				return { ok: false, error: 'daemon not initialized' };

			let offload = shaper
				? shaper.check_flow_offloading()
				: { sw_offload: false, hw_offload: false };
			let snap = engine
				? engine.get_snapshot()
				: {
					now_mono: sys.now_mono(),
					devices: [],
					counts: {
						total: 0,
						normal: 0,
						observing: 0,
						auto_limited: 0,
						manual_limited: 0
					}
				};

			let counts = {
				total: snap.counts.total,
				normal: snap.counts.normal,
				observing: snap.counts.observing,
				auto_limited: snap.counts.auto_limited,
				manual_limited: snap.counts.manual_limited,
				limited: (snap.counts.auto_limited ?? 0) + (snap.counts.manual_limited ?? 0)
			};

			return {
				ok: true,
				enabled: cfg.enabled,
				running: running,
				lan_ifname: cfg.lan_ifname,
				wan_ifname: cfg.wan_ifname,
				sample_interval: cfg.sample_interval,
				detect_duration: cfg.detect_duration,
				grace_seconds: cfg.grace_seconds,
				up_threshold_kbps: cfg.up_threshold_kbps,
				down_threshold_kbps: cfg.down_threshold_kbps,
				auto_limit_up_kbps: cfg.auto_limit_up_kbps,
				auto_limit_down_kbps: cfg.auto_limit_down_kbps,
				penalty_duration: cfg.penalty_duration,
				sw_offload: offload.sw_offload,
				hw_offload: offload.hw_offload,
				now_mono: snap.now_mono,
				now_wall: sys.now_wall(),
				counts: counts,
				devices: snap.devices
			};
		}

		if (method == 'set_manual') {
			if (type(p.ip) != 'string')
				return { ok: false, error: 'invalid ip' };
			let ip = trim(p.ip);
			if (m_whitelist.ipv4_to_int(ip) == null)
				return { ok: false, error: 'invalid ip' };

			let up_kbps = parse_nonneg_int(p.up_kbps, 0);
			let down_kbps = parse_nonneg_int(p.down_kbps, 0);
			let duration_sec = parse_nonneg_int(p.duration_sec, 0);

			if (up_kbps == null)
				return { ok: false, error: 'invalid up_kbps' };
			if (down_kbps == null)
				return { ok: false, error: 'invalid down_kbps' };
			if (duration_sec == null)
				return { ok: false, error: 'invalid duration_sec' };
			if (up_kbps == 0 && down_kbps == 0)
				return { ok: false, error: 'at least one of up_kbps or down_kbps must be > 0' };

			if (!running || !cfg || !cfg.enabled || !engine)
				return { ok: false, error: 'service is disabled' };

			let disc_info = discovery ? discovery.lookup(ip) : { mac: null, hostname: null };
			if (wl.is_exempt(ip, disc_info.mac))
				return { ok: false, error: 'ip is exempt by whitelist' };

			let comment = (p.comment != null) ? sprintf('%s', p.comment) : '';
			let now_mono = sys.now_mono();
			let now_wall = sys.now_wall();

			let res = engine.set_manual(ip, up_kbps, down_kbps, duration_sec, comment, now_mono);
			apply_actions(res.actions);
			store.save_state(engine.get_active_rules(), now_mono, now_wall);
			record_events(res.events);

			return {
				ok: true,
				ip: ip,
				up_kbps: up_kbps,
				down_kbps: down_kbps,
				duration_sec: duration_sec
			};
		}

		if (method == 'release') {
			if (type(p.ip) != 'string')
				return { ok: false, error: 'invalid ip' };
			let ip = trim(p.ip);
			if (m_whitelist.ipv4_to_int(ip) == null)
				return { ok: false, error: 'invalid ip' };

			if (!engine)
				return { ok: false, error: 'daemon not initialized' };

			let now_mono = sys.now_mono();
			let now_wall = sys.now_wall();

			let res = engine.release(ip, now_mono);
			apply_actions(res.actions);
			if (length(res.actions) > 0)
				store.save_state(engine.get_active_rules(), now_mono, now_wall);
			record_events(res.events);

			return {
				ok: true,
				ip: ip,
				released: length(res.actions) > 0
			};
		}

		if (method == 'get_logs') {
			if (!store)
				return { ok: false, error: 'daemon not initialized' };
			let res = store.query_logs(p.limit, p.offset, p.type, p.ip);
			return {
				ok: true,
				total: res.total,
				limit: res.limit,
				offset: res.offset,
				logs: res.logs
			};
		}

		if (method == 'clear_logs') {
			if (!store)
				return { ok: false, error: 'daemon not initialized' };
			let ok = store.clear_logs();
			return { ok: ok };
		}

		if (method == 'reload') {
			return handle_reload();
		}

		return {
			ok: false,
			error: sprintf('unknown method: %s', sprintf('%s', method ?? ''))
		};
	}

	function shutdown() {
		let now_mono = sys.now_mono();
		let now_wall = sys.now_wall();

		if (running && engine && store)
			store.save_state(engine.get_active_rules(), now_mono, now_wall);

		if (shaper)
			shaper.teardown();
		if (collector)
			collector.destroy_table();

		running = false;
		safe_log(sys, 'info', 'daemon shutdown complete');

		return { ok: true };
	}

	return {
		start: start,
		step_tick: step_tick,
		handle_ubus: handle_ubus,
		handle_reload: handle_reload,
		shutdown: shutdown,
		is_running: function() { return running; },
		get_config: function() { return cfg; }
	};
};
