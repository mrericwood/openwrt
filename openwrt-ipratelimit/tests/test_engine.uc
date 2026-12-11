import * as mock_sys from './mock_sys.uc';
import * as engine from '../ipratelimit/files/usr/share/ipratelimit/engine.uc';

const assert_true = mock_sys.assert_true;
const assert_eq = mock_sys.assert_eq;
const assert_deep_eq = mock_sys.assert_deep_eq;

function make_config(overrides) {
	let cfg = {
		sample_interval: 2,
		detect_duration: 300,
		grace_seconds: 10,
		up_threshold_kbps: 10000,
		down_threshold_kbps: 50000,
		auto_limit_up_kbps: 1024,
		auto_limit_down_kbps: 2048,
		penalty_duration: 86400,
		limit_both_dirs: false,
		offline_timeout: 60
	};
	if (overrides) {
		for (let k in keys(overrides))
			cfg[k] = overrides[k];
	}
	return cfg;
}

function make_wl(exempt_ips, exempt_macs) {
	let ip_set = {};
	let mac_set = {};
	for (let ip in (exempt_ips ?? []))
		ip_set[ip] = true;
	for (let mac in (exempt_macs ?? []))
		mac_set[lc(mac)] = true;
	return {
		is_exempt: function(ip, mac) {
			if (ip && exists(ip_set, ip))
				return true;
			if (mac && exists(mac_set, lc(mac)))
				return true;
			return false;
		}
	};
}

function make_disc(map) {
	return {
		lookup: function(ip) {
			return exists(map, ip) ? map[ip] : { mac: null, hostname: null };
		}
	};
}

function find_device(snapshot, ip) {
	for (let d in snapshot.devices) {
		if (d.ip == ip)
			return d;
	}
	return null;
}

let tests = [
	{
		name: 'ENG-01_continuous_over_limit_300s_triggers_auto_limit',
		fn: function() {
			let eng = engine.create(make_config(), make_wl(['192.168.1.1']));
			let disc = make_disc({ '192.168.1.120': { mac: 'aa:bb:cc:11:22:33', hostname: 'pc1' } });
			let now = 1000;

			// Initial tick at t=1000 (dt=0, establishes baseline)
			let r0 = eng.tick({ '192.168.1.120': { up_kbps: 1000, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r0.actions), 0);
			assert_eq(find_device(r0.snapshot, '192.168.1.120').status, 'Normal');

			// Advance in 100s steps up to 200s -> Observing
			now += 100;
			let r1 = eng.tick({ '192.168.1.120': { up_kbps: 1000, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r1.actions), 0);
			let d1 = find_device(r1.snapshot, '192.168.1.120');
			assert_eq(d1.status, 'Observing');
			assert_eq(d1.observe_down_sec, 100);

			now += 100;
			let r2 = eng.tick({ '192.168.1.120': { up_kbps: 1000, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r2.actions), 0);
			assert_eq(find_device(r2.snapshot, '192.168.1.120').observe_down_sec, 200);

			// Reach 300s -> AutoLimited
			now += 100;
			let r3 = eng.tick({ '192.168.1.120': { up_kbps: 1000, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r3.actions), 1, 'produces 1 APPLY action');
			assert_eq(r3.actions[0].type, 'APPLY');
			assert_eq(r3.actions[0].ip, '192.168.1.120');
			assert_eq(r3.actions[0].up_kbps, 0, 'limit_both_dirs=false: only down limited');
			assert_eq(r3.actions[0].down_kbps, 2048);

			assert_eq(length(r3.events), 1);
			assert_eq(r3.events[0].type, 'AUTO_LIMIT');
			assert_eq(r3.events[0].mac, 'aa:bb:cc:11:22:33');
			assert_eq(r3.events[0].hostname, 'pc1');

			let d3 = find_device(r3.snapshot, '192.168.1.120');
			assert_eq(d3.status, 'AutoLimited');
			assert_eq(d3.remaining_sec, 86400);
		}
	},
	{
		name: 'ENG-02_grace_tolerance_within_window_preserves_timer',
		fn: function() {
			let eng = engine.create(make_config(), make_wl());
			let disc = make_disc({});
			let now = 1000;

			eng.tick({ '192.168.1.50': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			now += 200;
			eng.tick({ '192.168.1.50': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			assert_eq(find_device(eng.get_snapshot(), '192.168.1.50').observe_down_sec, 200);

			// Brief dip for 8s (< 10s grace_seconds)
			now += 8;
			let r_dip = eng.tick({ '192.168.1.50': { up_kbps: 0, down_kbps: 1000 } }, now, disc);
			let d_dip = find_device(r_dip.snapshot, '192.168.1.50');
			assert_eq(d_dip.status, 'Observing', 'still Observing during grace');
			assert_eq(d_dip.observe_down_sec, 200, 'timer preserved');
			assert_eq(d_dip.grace_down_used, 8);

			// Resume over-limit for 100s -> total 300s -> triggers
			now += 100;
			let r_trig = eng.tick({ '192.168.1.50': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r_trig.actions), 1);
			assert_eq(r_trig.actions[0].type, 'APPLY');
			assert_eq(find_device(r_trig.snapshot, '192.168.1.50').status, 'AutoLimited');
		}
	},
	{
		name: 'ENG-03_exceeding_grace_window_resets_timer',
		fn: function() {
			let eng = engine.create(make_config(), make_wl());
			let disc = make_disc({});
			let now = 1000;

			eng.tick({ '192.168.1.51': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			now += 200;
			eng.tick({ '192.168.1.51': { up_kbps: 0, down_kbps: 60000 } }, now, disc);

			// Dip for 12s (> 10s grace_seconds) -> resets timer to 0
			now += 12;
			let r_reset = eng.tick({ '192.168.1.51': { up_kbps: 0, down_kbps: 1000 } }, now, disc);
			let d_reset = find_device(r_reset.snapshot, '192.168.1.51');
			assert_eq(d_reset.status, 'Normal');
			assert_eq(d_reset.observe_down_sec, 0);

			// Over-limit for 100s -> only 100s accumulated, should NOT trigger
			now += 100;
			let r_next = eng.tick({ '192.168.1.51': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			assert_eq(length(r_next.actions), 0);
			let d_next = find_device(r_next.snapshot, '192.168.1.51');
			assert_eq(d_next.status, 'Observing');
			assert_eq(d_next.observe_down_sec, 100);
		}
	},
	{
		name: 'ENG-04_24h_penalty_expiration_auto_releases',
		fn: function() {
			let eng = engine.create(make_config(), make_wl());
			let disc = make_disc({});
			let now = 1000;

			eng.tick({ '192.168.1.52': { up_kbps: 20000, down_kbps: 0 } }, now, disc);
			now += 300;
			let r_lim = eng.tick({ '192.168.1.52': { up_kbps: 20000, down_kbps: 0 } }, now, disc);
			assert_eq(r_lim.actions[0].type, 'APPLY');
			assert_eq(r_lim.actions[0].up_kbps, 1024);
			assert_eq(r_lim.actions[0].down_kbps, 0);

			// Advance 86399s -> still limited
			now += 86399;
			let r_mid = eng.tick({}, now, disc);
			assert_eq(length(r_mid.actions), 0);
			assert_eq(find_device(r_mid.snapshot, '192.168.1.52').status, 'AutoLimited');
			assert_eq(find_device(r_mid.snapshot, '192.168.1.52').remaining_sec, 1);

			// Advance 1s (total 86400s) -> released
			now += 1;
			let r_rel = eng.tick({}, now, disc);
			assert_eq(length(r_rel.actions), 1);
			assert_eq(r_rel.actions[0].type, 'REMOVE');
			assert_eq(r_rel.actions[0].ip, '192.168.1.52');
			assert_eq(r_rel.events[0].type, 'AUTO_RELEASE');
			assert_eq(find_device(r_rel.snapshot, '192.168.1.52').status, 'Normal');
		}
	},
	{
		name: 'ENG-05_manual_limit_overrides_auto_and_supports_permanent',
		fn: function() {
			let eng = engine.create(make_config(), make_wl());
			let disc = make_disc({});
			let now = 1000;

			eng.tick({ '192.168.1.53': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			now += 300;
			eng.tick({ '192.168.1.53': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			assert_eq(find_device(eng.get_snapshot(), '192.168.1.53').status, 'AutoLimited');

			// Override with permanent manual limit
			let r_man = eng.set_manual('192.168.1.53', 512, 1024, 0, 'BT override', now);
			assert_eq(length(r_man.actions), 1);
			assert_eq(r_man.actions[0].type, 'APPLY');
			assert_eq(r_man.actions[0].up_kbps, 512);
			assert_eq(r_man.actions[0].down_kbps, 1024);
			assert_eq(r_man.events[0].type, 'MANUAL_LIMIT');

			let d = find_device(eng.get_snapshot(), '192.168.1.53');
			assert_eq(d.status, 'ManualLimited');
			assert_eq(d.limit_expire_mono, 0);

			// Advancing 200000s should NOT expire permanent manual rule
			now += 200000;
			let r_later = eng.tick({}, now, disc);
			assert_eq(length(r_later.actions), 0);
			assert_eq(find_device(r_later.snapshot, '192.168.1.53').status, 'ManualLimited');

			// Manual release
			let r_rel = eng.release('192.168.1.53', now);
			assert_eq(length(r_rel.actions), 1);
			assert_eq(r_rel.actions[0].type, 'REMOVE');
			assert_eq(r_rel.events[0].type, 'MANUAL_RELEASE');
			assert_eq(r_rel.events[0].mode, 'manual');
			assert_eq(find_device(eng.get_snapshot(), '192.168.1.53').status, 'Normal');
		}
	},
	{
		name: 'ENG-06_whitelist_update_releases_active_limit_immediately',
		fn: function() {
			let eng = engine.create(make_config(), make_wl([]));
			let disc = make_disc({});
			let now = 1000;

			eng.tick({ '192.168.1.54': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			now += 300;
			eng.tick({ '192.168.1.54': { up_kbps: 0, down_kbps: 60000 } }, now, disc);
			assert_eq(find_device(eng.get_snapshot(), '192.168.1.54').status, 'AutoLimited');

			let r_upd = eng.update_config(null, make_wl(['192.168.1.54']), now);
			assert_eq(length(r_upd.actions), 1);
			assert_eq(r_upd.actions[0].type, 'REMOVE');
			assert_eq(r_upd.actions[0].ip, '192.168.1.54');
			assert_eq(r_upd.events[0].type, 'WHITELIST_RELEASE');
			assert_eq(find_device(eng.get_snapshot(), '192.168.1.54').status, 'Normal');
		}
	},
	{
		name: 'offline_cleanup_and_restore_rules_and_limit_both_dirs',
		fn: function() {
			let eng = engine.create(make_config({ limit_both_dirs: true, offline_timeout: 60 }), make_wl([]));
			let disc = make_disc({});
			let now = 1000;

			// Restore 1 rule
			let rest = eng.restore_rules([
				{ ip: '192.168.1.80', mode: 'manual', up_kbps: 256, down_kbps: 512, remaining_sec: 120, comment: 'restored' }
			], now);
			assert_eq(rest.restored, 1);
			assert_eq(length(eng.get_active_rules()), 1);

			// Normal idle IP should be cleaned up after > 60s, while ManualLimited & Observing remain
			eng.tick({
				'192.168.1.81': { up_kbps: 100, down_kbps: 100 },
				'192.168.1.82': { up_kbps: 20000, down_kbps: 0 }
			}, now, disc);
			now += 5;
			eng.tick({
				'192.168.1.81': { up_kbps: 100, down_kbps: 100 },
				'192.168.1.82': { up_kbps: 20000, down_kbps: 0 }
			}, now, disc);

			// Advance 61s with no traffic for .81
			now += 61;
			let r_clean = eng.tick({}, now, disc);
			assert_eq(find_device(r_clean.snapshot, '192.168.1.81'), null, 'idle Normal IP cleaned up');
			assert_true(find_device(r_clean.snapshot, '192.168.1.80') != null, 'ManualLimited IP retained');

			// Check limit_both_dirs=true on .83 (note .80 also expires at 1120)
			eng.tick({ '192.168.1.83': { up_kbps: 20000, down_kbps: 0 } }, now, disc);
			now += 300;
			let r_both = eng.tick({ '192.168.1.83': { up_kbps: 20000, down_kbps: 0 } }, now, disc);
			let apply_83 = null;
			for (let a in r_both.actions) {
				if (a.type == 'APPLY' && a.ip == '192.168.1.83')
					apply_83 = a;
			}
			assert_true(apply_83 != null, 'APPLY action for .83 produced');
			assert_eq(apply_83.up_kbps, 1024);
			assert_eq(apply_83.down_kbps, 2048, 'limit_both_dirs=true limits both directions');
		}
	}
];

mock_sys.run_tests('engine', tests);
