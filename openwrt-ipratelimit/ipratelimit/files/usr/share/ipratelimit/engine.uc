// Core state machine & priority arbitration engine (pure in-memory, no I/O).

function default_config(cfg) {
	let c = cfg ?? {};
	return {
		sample_interval: int(c.sample_interval ?? 2),
		detect_duration: int(c.detect_duration ?? 300),
		grace_seconds: int(c.grace_seconds ?? 10),
		up_threshold_kbps: int(c.up_threshold_kbps ?? 0),
		down_threshold_kbps: int(c.down_threshold_kbps ?? 0),
		auto_limit_up_kbps: int(c.auto_limit_up_kbps ?? 1024),
		auto_limit_down_kbps: int(c.auto_limit_down_kbps ?? 2048),
		penalty_duration: int(c.penalty_duration ?? 86400),
		limit_both_dirs: !!(c.limit_both_dirs ?? false),
		offline_timeout: int(c.offline_timeout ?? 60)
	};
}

function make_ip_state(ip, now_mono) {
	return {
		ip: ip,
		mac: null,
		hostname: null,
		status: 'Normal',
		observe_up_sec: 0,
		observe_down_sec: 0,
		grace_up_used: 0,
		grace_down_used: 0,
		limit_mode: null,
		up_limit_kbps: 0,
		down_limit_kbps: 0,
		limit_start_mono: 0,
		limit_expire_mono: 0,
		comment: '',
		last_up_kbps: 0,
		last_down_kbps: 0,
		last_seen_mono: now_mono
	};
}

function reset_observe(st) {
	st.observe_up_sec = 0;
	st.observe_down_sec = 0;
	st.grace_up_used = 0;
	st.grace_down_used = 0;
}

function clear_limit_fields(st) {
	st.status = 'Normal';
	st.limit_mode = null;
	st.up_limit_kbps = 0;
	st.down_limit_kbps = 0;
	st.limit_start_mono = 0;
	st.limit_expire_mono = 0;
	st.comment = '';
	reset_observe(st);
}

function is_ip_exempt(wl, ip, mac) {
	if (!wl || type(wl.is_exempt) != 'function')
		return false;
	return !!wl.is_exempt(ip, mac);
}

function update_discovery(st, ip, discovery) {
	if (!discovery || type(discovery.lookup) != 'function')
		return;
	let info = discovery.lookup(ip);
	if (type(info) != 'object')
		return;
	if (info.mac != null)
		st.mac = info.mac;
	if (info.hostname != null)
		st.hostname = info.hostname;
}

function make_action(act_type, ip, up_kbps, down_kbps, reason) {
	return {
		type: act_type,
		ip: ip,
		up_kbps: up_kbps,
		down_kbps: down_kbps,
		reason: reason
	};
}

function make_event(ev_type, st, mode, up_kbps, down_kbps, duration_sec, reason, now_mono) {
	return {
		type: ev_type,
		ip: st.ip,
		mac: st.mac,
		hostname: st.hostname,
		mode: mode,
		up_kbps: up_kbps,
		down_kbps: down_kbps,
		duration_sec: duration_sec,
		reason: reason,
		mono: now_mono
	};
}

export function create(initial_config, initial_whitelist) {
	let config = default_config(initial_config);
	let whitelist = initial_whitelist;
	let ip_states = {};
	let last_tick_mono = null;
	let last_now_mono = 0;

	function get_or_create_state(ip, now_mono) {
		if (!exists(ip_states, ip))
			ip_states[ip] = make_ip_state(ip, now_mono);
		return ip_states[ip];
	}

	function compute_remaining(st, ref_mono) {
		if (st.status != 'AutoLimited' && st.status != 'ManualLimited')
			return 0;
		if (st.limit_expire_mono <= 0)
			return 0;
		let rem = st.limit_expire_mono - ref_mono;
		return rem > 0 ? rem : 0;
	}

	function build_snapshot() {
		let ips = sort(keys(ip_states));
		let devices = [];
		let counts = {
			total: 0,
			normal: 0,
			observing: 0,
			auto_limited: 0,
			manual_limited: 0
		};

		for (let ip in ips) {
			let st = ip_states[ip];
			counts.total++;
			if (st.status == 'Normal')
				counts.normal++;
			else if (st.status == 'Observing')
				counts.observing++;
			else if (st.status == 'AutoLimited')
				counts.auto_limited++;
			else if (st.status == 'ManualLimited')
				counts.manual_limited++;

			push(devices, {
				ip: st.ip,
				mac: st.mac,
				hostname: st.hostname,
				status: st.status,
				up_kbps: st.last_up_kbps,
				down_kbps: st.last_down_kbps,
				observe_up_sec: st.observe_up_sec,
				observe_down_sec: st.observe_down_sec,
				grace_up_used: st.grace_up_used,
				grace_down_used: st.grace_down_used,
				limit_mode: st.limit_mode,
				up_limit_kbps: st.up_limit_kbps,
				down_limit_kbps: st.down_limit_kbps,
				limit_start_mono: st.limit_start_mono,
				limit_expire_mono: st.limit_expire_mono,
				remaining_sec: compute_remaining(st, last_now_mono),
				comment: st.comment,
				exempt: is_ip_exempt(whitelist, st.ip, st.mac)
			});
		}

		return {
			now_mono: last_now_mono,
			devices: devices,
			counts: counts
		};
	}

	function build_active_rules() {
		let ips = sort(keys(ip_states));
		let rules = [];

		for (let ip in ips) {
			let st = ip_states[ip];
			if (st.status != 'AutoLimited' && st.status != 'ManualLimited')
				continue;
			push(rules, {
				ip: st.ip,
				mac: st.mac,
				hostname: st.hostname,
				mode: st.limit_mode,
				up_kbps: st.up_limit_kbps,
				down_kbps: st.down_limit_kbps,
				start_mono: st.limit_start_mono,
				expire_mono: st.limit_expire_mono,
				remaining_sec: compute_remaining(st, last_now_mono),
				comment: st.comment
			});
		}

		return rules;
	}

	function check_whitelist_releases(now_mono, actions, events) {
		for (let ip in keys(ip_states)) {
			let st = ip_states[ip];
			if (!is_ip_exempt(whitelist, ip, st.mac))
				continue;

			if (st.status == 'AutoLimited' || st.status == 'ManualLimited') {
				let prev_mode = st.limit_mode;
				clear_limit_fields(st);
				push(actions, make_action('REMOVE', ip, 0, 0, 'WHITELIST_RELEASE'));
				push(events, make_event('WHITELIST_RELEASE', st, prev_mode, 0, 0, 0, 'WHITELIST_RELEASE', now_mono));
			} else if (st.status == 'Observing') {
				reset_observe(st);
				st.status = 'Normal';
			}
		}
	}

	function update_direction_timer(is_over, observe_sec, grace_used, dt, grace_seconds) {
		if (is_over) {
			return {
				observe_sec: observe_sec + dt,
				grace_used: 0
			};
		}

		if (observe_sec > 0) {
			let next_grace = grace_used + dt;
			if (next_grace > grace_seconds) {
				return {
					observe_sec: 0,
					grace_used: 0
				};
			}
			return {
				observe_sec: observe_sec,
				grace_used: next_grace
			};
		}

		return {
			observe_sec: 0,
			grace_used: 0
		};
	}

	return {
		restore_rules: function(saved_rules, now_mono) {
			let mono = int(now_mono ?? 0);
			last_now_mono = mono;
			let restored = 0;

			if (type(saved_rules) != 'array')
				return { restored: 0 };

			for (let r in saved_rules) {
				if (type(r) != 'object' || !r.ip)
					continue;

				let ip = r.ip;
				let mac = r.mac ?? null;
				if (is_ip_exempt(whitelist, ip, mac))
					continue;

				let mode = (r.mode ?? r.limit_mode) == 'manual' ? 'manual' : 'auto';
				let rem = int(r.remaining_sec ?? 0);
				if (mode == 'auto' && rem <= 0)
					continue;

				let st = get_or_create_state(ip, mono);
				if (mac != null)
					st.mac = mac;
				if (r.hostname != null)
					st.hostname = r.hostname;

				reset_observe(st);
				st.status = (mode == 'manual') ? 'ManualLimited' : 'AutoLimited';
				st.limit_mode = mode;
				st.up_limit_kbps = int(r.up_kbps ?? r.up_limit_kbps ?? 0);
				st.down_limit_kbps = int(r.down_kbps ?? r.down_limit_kbps ?? 0);
				st.limit_start_mono = mono;
				st.limit_expire_mono = (rem > 0) ? (mono + rem) : 0;
				st.comment = r.comment ?? '';
				st.last_seen_mono = mono;
				restored++;
			}

			return { restored: restored };
		},

		tick: function(samples, now_mono, discovery) {
			let mono = int(now_mono ?? 0);
			last_now_mono = mono;

			let dt = 0;
			if (last_tick_mono != null) {
				dt = mono - last_tick_mono;
				if (dt < 0)
					dt = 0;
			}
			last_tick_mono = mono;

			let actions = [];
			let events = [];

			// 1. Check expired AutoLimited and non-permanent ManualLimited rules
			for (let ip in keys(ip_states)) {
				let st = ip_states[ip];
				if ((st.status == 'AutoLimited' || st.status == 'ManualLimited') &&
				    st.limit_expire_mono > 0 && mono >= st.limit_expire_mono) {
					let prev_mode = st.limit_mode;
					clear_limit_fields(st);
					st.last_seen_mono = mono;
					push(actions, make_action('REMOVE', ip, 0, 0, 'AUTO_RELEASE'));
					push(events, make_event('AUTO_RELEASE', st, prev_mode, 0, 0, 0, 'AUTO_RELEASE', mono));
				}
			}

			// 2. Process sampled IPs
			let sample_map = (type(samples) == 'object') ? samples : {};
			for (let ip in keys(sample_map)) {
				let s = sample_map[ip];
				if (type(s) != 'object')
					continue;

				let up_kbps = s.up_kbps ?? 0;
				let down_kbps = s.down_kbps ?? 0;

				let st = get_or_create_state(ip, mono);
				update_discovery(st, ip, discovery);
				st.last_up_kbps = up_kbps;
				st.last_down_kbps = down_kbps;
				if (up_kbps > 0 || down_kbps > 0)
					st.last_seen_mono = mono;

				if (is_ip_exempt(whitelist, ip, st.mac)) {
					if (st.status == 'AutoLimited' || st.status == 'ManualLimited') {
						let prev_mode = st.limit_mode;
						clear_limit_fields(st);
						push(actions, make_action('REMOVE', ip, 0, 0, 'WHITELIST_RELEASE'));
						push(events, make_event('WHITELIST_RELEASE', st, prev_mode, 0, 0, 0, 'WHITELIST_RELEASE', mono));
					} else if (st.status == 'Observing') {
						reset_observe(st);
						st.status = 'Normal';
					}
					continue;
				}

				if (st.status == 'AutoLimited' || st.status == 'ManualLimited')
					continue;

				let up_over = (config.up_threshold_kbps > 0) && (up_kbps > config.up_threshold_kbps);
				let down_over = (config.down_threshold_kbps > 0) && (down_kbps > config.down_threshold_kbps);

				let up_res = update_direction_timer(up_over, st.observe_up_sec, st.grace_up_used, dt, config.grace_seconds);
				let down_res = update_direction_timer(down_over, st.observe_down_sec, st.grace_down_used, dt, config.grace_seconds);

				st.observe_up_sec = up_res.observe_sec;
				st.grace_up_used = up_res.grace_used;
				st.observe_down_sec = down_res.observe_sec;
				st.grace_down_used = down_res.grace_used;

				let up_triggered = st.observe_up_sec >= config.detect_duration;
				let down_triggered = st.observe_down_sec >= config.detect_duration;

				if (up_triggered || down_triggered) {
					let lim_up = (config.limit_both_dirs || up_triggered) ? config.auto_limit_up_kbps : 0;
					let lim_down = (config.limit_both_dirs || down_triggered) ? config.auto_limit_down_kbps : 0;
					let dur = config.penalty_duration;

					st.status = 'AutoLimited';
					st.limit_mode = 'auto';
					st.up_limit_kbps = lim_up;
					st.down_limit_kbps = lim_down;
					st.limit_start_mono = mono;
					st.limit_expire_mono = (dur > 0) ? (mono + dur) : 0;
					st.comment = '';
					reset_observe(st);

					push(actions, make_action('APPLY', ip, lim_up, lim_down, 'AUTO_LIMIT'));
					push(events, make_event('AUTO_LIMIT', st, 'auto', lim_up, lim_down, dur, 'AUTO_LIMIT', mono));
				} else if (st.observe_up_sec > 0 || st.observe_down_sec > 0) {
					st.status = 'Observing';
				} else {
					st.status = 'Normal';
				}
			}

			// 3. Handle Observing IPs that were NOT present in samples this tick (rate effectively 0)
			for (let ip in keys(ip_states)) {
				if (exists(sample_map, ip))
					continue;
				let st = ip_states[ip];
				update_discovery(st, ip, discovery);
				st.last_up_kbps = 0;
				st.last_down_kbps = 0;

				if (is_ip_exempt(whitelist, ip, st.mac)) {
					if (st.status == 'AutoLimited' || st.status == 'ManualLimited') {
						let prev_mode = st.limit_mode;
						clear_limit_fields(st);
						push(actions, make_action('REMOVE', ip, 0, 0, 'WHITELIST_RELEASE'));
						push(events, make_event('WHITELIST_RELEASE', st, prev_mode, 0, 0, 0, 'WHITELIST_RELEASE', mono));
					} else if (st.status == 'Observing') {
						reset_observe(st);
						st.status = 'Normal';
					}
					continue;
				}

				if (st.status != 'Observing')
					continue;

				let up_res = update_direction_timer(false, st.observe_up_sec, st.grace_up_used, dt, config.grace_seconds);
				let down_res = update_direction_timer(false, st.observe_down_sec, st.grace_down_used, dt, config.grace_seconds);
				st.observe_up_sec = up_res.observe_sec;
				st.grace_up_used = up_res.grace_used;
				st.observe_down_sec = down_res.observe_sec;
				st.grace_down_used = down_res.grace_used;

				if (st.observe_up_sec == 0 && st.observe_down_sec == 0)
					st.status = 'Normal';
			}

			// 4. Clean up idle Normal records offline > offline_timeout (default 60s)
			for (let ip in keys(ip_states)) {
				let st = ip_states[ip];
				if (st.status == 'Normal' && (mono - st.last_seen_mono) > config.offline_timeout)
					delete ip_states[ip];
			}

			return {
				actions: actions,
				events: events,
				snapshot: build_snapshot()
			};
		},

		set_manual: function(ip, up_kbps, down_kbps, duration_sec, comment, now_mono) {
			let mono = int(now_mono ?? last_now_mono);
			last_now_mono = mono;

			let up = int(up_kbps ?? 0);
			let down = int(down_kbps ?? 0);
			let dur = int(duration_sec ?? 0);
			let cmt = comment ?? '';

			let st = get_or_create_state(ip, mono);
			reset_observe(st);
			st.status = 'ManualLimited';
			st.limit_mode = 'manual';
			st.up_limit_kbps = up;
			st.down_limit_kbps = down;
			st.limit_start_mono = mono;
			st.limit_expire_mono = (dur > 0) ? (mono + dur) : 0;
			st.comment = cmt;
			st.last_seen_mono = mono;

			return {
				actions: [ make_action('APPLY', ip, up, down, 'MANUAL_LIMIT') ],
				events: [ make_event('MANUAL_LIMIT', st, 'manual', up, down, dur, cmt, mono) ]
			};
		},

		release: function(ip, now_mono) {
			let mono = int(now_mono ?? last_now_mono);
			last_now_mono = mono;

			if (!exists(ip_states, ip))
				return { actions: [], events: [] };

			let st = ip_states[ip];
			if (st.status == 'AutoLimited' || st.status == 'ManualLimited') {
				let prev_mode = st.limit_mode;
				clear_limit_fields(st);
				return {
					actions: [ make_action('REMOVE', ip, 0, 0, 'MANUAL_RELEASE') ],
					events: [ make_event('MANUAL_RELEASE', st, prev_mode, 0, 0, 0, 'MANUAL_RELEASE', mono) ]
				};
			}

			if (st.status == 'Observing') {
				reset_observe(st);
				st.status = 'Normal';
			}

			return { actions: [], events: [] };
		},

		update_config: function(new_config, new_whitelist, now_mono) {
			let mono = int(now_mono ?? last_now_mono);
			last_now_mono = mono;

			if (new_config != null)
				config = default_config(new_config);
			if (new_whitelist != null)
				whitelist = new_whitelist;

			let actions = [];
			let events = [];
			check_whitelist_releases(mono, actions, events);

			return {
				actions: actions,
				events: events
			};
		},

		get_snapshot: function() {
			return build_snapshot();
		},

		get_active_rules: function() {
			return build_active_rules();
		}
	};
};
