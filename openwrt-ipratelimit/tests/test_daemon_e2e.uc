import * as mock_sys from './mock_sys.uc';
import * as ctrl_mod from '../ipratelimit/files/usr/share/ipratelimit/daemon_ctrl.uc';

const assert_true = mock_sys.assert_true;
const assert_eq = mock_sys.assert_eq;

const STATE_PATH = '/etc/ipratelimit/state.json';
const LOG_PATH = '/etc/ipratelimit/events.log';

function cmd_starts_with(cmd, prefix) {
	if (length(cmd) < length(prefix))
		return false;
	for (let i = 0; i < length(prefix); i++) {
		if (cmd[i] != prefix[i])
			return false;
	}
	return true;
}

function cmd_contains(cmd, substr) {
	return index(join(' ', cmd), substr) >= 0;
}

function has_cmd(history, prefix, extra_substr) {
	for (let cmd in history) {
		if (!cmd_starts_with(cmd, prefix))
			continue;
		if (extra_substr == null || cmd_contains(cmd, extra_substr))
			return true;
	}
	return false;
}

function find_device(status_res, ip) {
	for (let d in (status_res.devices ?? [])) {
		if (d.ip == ip)
			return d;
	}
	return null;
}

function make_nft_json(up_map, down_map) {
	let up_elems = [];
	for (let ip in keys(up_map ?? {})) {
		push(up_elems, {
			elem: {
				val: ip,
				counter: { packets: 100, bytes: up_map[ip] }
			}
		});
	}
	let down_elems = [];
	for (let ip in keys(down_map ?? {})) {
		push(down_elems, {
			elem: {
				val: ip,
				counter: { packets: 100, bytes: down_map[ip] }
			}
		});
	}
	return sprintf('%J', {
		nftables: [
			{ set: { family: 'inet', table: 'ipratelimit', name: 'acct_up', elem: up_elems } },
			{ set: { family: 'inet', table: 'ipratelimit', name: 'acct_down', elem: down_elems } }
		]
	});
}

function setup_base_sys(overrides) {
	let sys = mock_sys.create();
	sys.set_mono(1000);
	sys.set_wall(1765425000);

	let ov = overrides ?? {};
	let uci_cfg = {
		global: {
			'.type': 'global',
			enabled: ov.enabled ?? '1',
			lan_ifname: 'br-lan',
			wan_ifname: 'wan',
			sample_interval: '2',
			detect_duration: sprintf('%d', ov.detect_duration ?? 10),
			grace_seconds: sprintf('%d', ov.grace_seconds ?? 4),
			up_threshold: sprintf('%d', ov.up_threshold ?? 10000),
			down_threshold: sprintf('%d', ov.down_threshold ?? 50000),
			auto_limit_up: '1024',
			auto_limit_down: '2048',
			penalty_duration: sprintf('%d', ov.penalty_duration ?? 86400),
			limit_both_dirs: '0',
			clear_conntrack: '1'
		},
		wl0: {
			'.type': 'whitelist',
			target: '192.168.1.10',
			comment: 'NAS'
		}
	};
	sys.mock_uci('ipratelimit', uci_cfg);
	sys.mock_uci('firewall', {
		defaults: {
			'.type': 'defaults',
			flow_offloading: '1',
			flow_offloading_hw: '0'
		}
	});

	sys.mock_ubus('network.interface.wan', 'status', {
		up: true,
		l3_device: 'pppoe-wan'
	});

	sys.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-lan'], {
		code: 0,
		stdout: '[{"ifname":"br-lan","addr_info":[{"family":"inet","local":"192.168.1.1","prefixlen":24}]}]',
		stderr: ''
	});

	sys.set_file('/tmp/dhcp.leases',
		"1765499999 aa:bb:cc:00:00:50 192.168.1.50 pc-alpha *\n" +
		"1765499999 aa:bb:cc:00:00:60 192.168.1.60 pc-beta *\n" +
		"1765499999 aa:bb:cc:00:00:61 192.168.1.61 pc-gamma *\n"
	);

	sys.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
		code: 0,
		stdout: '[{"dst":"192.168.1.10","lladdr":"aa:bb:cc:00:00:10","state":["REACHABLE"]}]',
		stderr: ''
	});

	return { sys: sys, uci_cfg: uci_cfg };
}

let tests = [
	{
		name: 'E2E-01_startup_restore_persisted_state_and_apply_shaper',
		fn: function() {
			let env = setup_base_sys();
			let sys = env.sys;
			let now_wall = sys.now_wall();

			sys.set_file(STATE_PATH, sprintf('%J\n', {
				version: 1,
				saved_wall: now_wall - 100,
				active_limits: [
					{
						ip: '192.168.1.90',
						mac: 'aa:bb:cc:00:00:90',
						hostname: 'restored-host',
						mode: 'auto',
						up_kbps: 0,
						down_kbps: 2048,
						created_wall: now_wall - 200,
						expire_wall: now_wall + 3600,
						remaining_sec: 3700,
						comment: 'persisted'
					},
					{
						ip: '192.168.1.91',
						mac: 'aa:bb:cc:00:00:91',
						mode: 'auto',
						up_kbps: 1024,
						down_kbps: 0,
						created_wall: now_wall - 500,
						expire_wall: now_wall - 10,
						remaining_sec: 90,
						comment: 'expired offline'
					}
				]
			}));

			let ctrl = ctrl_mod.create_controller(sys);
			let start_res = ctrl.start();
			assert_true(start_res.ok, 'start ok');
			assert_eq(start_res.enabled, true);
			assert_eq(start_res.running, true);
			assert_eq(start_res.restored, 1, '1 valid rule restored, 1 expired dropped');

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['sh', '-c'], 'table inet ipratelimit'), 'nft table initialized');
			assert_true(has_cmd(hist, ['tc', 'qdisc', 'add', 'dev', 'br-lan'], 'htb'), 'br-lan root qdisc added');
			assert_true(has_cmd(hist, ['tc', 'qdisc', 'add', 'dev', 'pppoe-wan'], 'htb'), 'pppoe-wan root qdisc added');
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'br-lan'], 'rate 2048kbit'), 'restored rule applied to tc');
			assert_true(has_cmd(hist, ['tc', 'filter', 'replace', 'dev', 'br-lan'], '192.168.1.90/32'), 'restored filter applied');
			assert_true(!has_cmd(hist, ['tc', 'class', 'replace'], '192.168.1.91'), 'expired rule not applied');
			assert_true(!has_cmd(hist, ['nft', 'add', 'element'], '192.168.1.91'), 'expired rule not marked');

			let st = ctrl.handle_ubus('status', {});
			assert_true(st.ok);
			assert_eq(st.wan_ifname, 'pppoe-wan');
			assert_eq(st.sw_offload, true);
			assert_eq(st.hw_offload, false);
			assert_eq(st.counts.auto_limited, 1);

			let d90 = find_device(st, '192.168.1.90');
			assert_true(d90 != null);
			assert_eq(d90.status, 'AutoLimited');
			assert_eq(d90.remaining_sec, 3600);

			let logs = ctrl.handle_ubus('get_logs', { type: 'AUTO_RELEASE' });
			assert_eq(logs.total, 1);
			assert_eq(logs.logs[0].ip, '192.168.1.91');
		}
	},
	{
		name: 'E2E-02_periodic_sampling_rate_calculation_and_whitelist_exempt',
		fn: function() {
			let env = setup_base_sys();
			let sys = env.sys;
			let up_bytes = { '192.168.1.50': 0, '192.168.1.10': 0 };
			let down_bytes = { '192.168.1.50': 0, '192.168.1.10': 0 };

			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return { code: 0, stdout: make_nft_json(up_bytes, down_bytes), stderr: '' };
			});

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();

			// First sample establishes baseline -> 0 Kbps
			let t0 = ctrl.step_tick();
			assert_true(t0.ok);
			let d0 = find_device(ctrl.handle_ubus('status', {}), '192.168.1.50');
			assert_eq(d0.up_kbps, 0);
			assert_eq(d0.down_kbps, 0);
			assert_eq(d0.mac, 'aa:bb:cc:00:00:50');
			assert_eq(d0.hostname, 'pc-alpha');

			// Advance 2s: 256000 B up = 1000 Kbps; 2560000 B down = 10000 Kbps
			// Whitelisted .10 sends huge traffic -> must stay Normal & exempt
			sys.advance_time(2);
			up_bytes['192.168.1.50'] = 256000;
			down_bytes['192.168.1.50'] = 2560000;
			down_bytes['192.168.1.10'] = 50000000;

			ctrl.step_tick();
			let st = ctrl.handle_ubus('status', {});
			let d50 = find_device(st, '192.168.1.50');
			assert_eq(d50.up_kbps, 1000.0);
			assert_eq(d50.down_kbps, 10000.0);
			assert_eq(d50.status, 'Normal');

			let d10 = find_device(st, '192.168.1.10');
			assert_eq(d10.status, 'Normal');
			assert_eq(d10.exempt, true);
			assert_eq(d10.mac, 'aa:bb:cc:00:00:10');
		}
	},
	{
		name: 'E2E-03_continuous_over_threshold_triggers_auto_limit',
		fn: function() {
			let env = setup_base_sys({ detect_duration: 10, grace_seconds: 4, down_threshold: 50000 });
			let sys = env.sys;
			let up_bytes = {};
			let down_bytes = { '192.168.1.60': 0 };

			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return { code: 0, stdout: make_nft_json(up_bytes, down_bytes), stderr: '' };
			});

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();
			sys.clear_exec_history();

			// Baseline tick
			ctrl.step_tick();

			// 5 ticks * 2s = 10s at 80000 Kbps (20480000 bytes per 2s)
			for (let i = 1; i <= 4; i++) {
				sys.advance_time(2);
				down_bytes['192.168.1.60'] += 20480000;
				let r = ctrl.step_tick();
				assert_eq(length(r.actions), 0, 'not triggered before detect_duration');
				let dev = find_device(ctrl.handle_ubus('status', {}), '192.168.1.60');
				assert_eq(dev.status, 'Observing');
				assert_eq(dev.observe_down_sec, i * 2);
			}

			// 5th tick reaches 10s -> AUTO_LIMIT
			sys.advance_time(2);
			down_bytes['192.168.1.60'] += 20480000;
			let trig = ctrl.step_tick();
			assert_eq(length(trig.actions), 1);
			assert_eq(trig.actions[0].type, 'APPLY');
			assert_eq(trig.actions[0].ip, '192.168.1.60');
			assert_eq(trig.actions[0].down_kbps, 2048);

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'br-lan'], 'rate 2048kbit'));
			assert_true(has_cmd(hist, ['tc', 'filter', 'replace', 'dev', 'br-lan'], '192.168.1.60/32'));
			assert_true(has_cmd(hist, ['conntrack', '-D', '-s', '192.168.1.60']));

			let st = ctrl.handle_ubus('status', {});
			let d60 = find_device(st, '192.168.1.60');
			assert_eq(d60.status, 'AutoLimited');
			assert_eq(d60.down_limit_kbps, 2048);

			let saved = json(sys.read_file(STATE_PATH));
			assert_eq(length(saved.active_limits), 1);
			assert_eq(saved.active_limits[0].ip, '192.168.1.60');
			assert_eq(saved.active_limits[0].mode, 'auto');

			let logs = ctrl.handle_ubus('get_logs', { type: 'AUTO_LIMIT', ip: '192.168.1.60' });
			assert_eq(logs.total, 1);
		}
	},
	{
		name: 'E2E-04_grace_window_preserves_timer_and_exceeding_resets',
		fn: function() {
			let env = setup_base_sys({ detect_duration: 10, grace_seconds: 4, up_threshold: 10000 });
			let sys = env.sys;
			let up_bytes = { '192.168.1.61': 0, '192.168.1.62': 0 };
			let down_bytes = {};

			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return { code: 0, stdout: make_nft_json(up_bytes, down_bytes), stderr: '' };
			});

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();
			ctrl.step_tick(); // baseline

			// Both .61 and .62 exceed upload (20000 Kbps = 5120000 B per 2s) for 6s
			for (let i = 0; i < 3; i++) {
				sys.advance_time(2);
				up_bytes['192.168.1.61'] += 5120000;
				up_bytes['192.168.1.62'] += 5120000;
				ctrl.step_tick();
			}
			assert_eq(find_device(ctrl.handle_ubus('status', {}), '192.168.1.61').observe_up_sec, 6);
			assert_eq(find_device(ctrl.handle_ubus('status', {}), '192.168.1.62').observe_up_sec, 6);

			// Brief dip for 4s (<= grace_seconds=4): .61 and .62 drop to 1000 Kbps (256000 B per 2s)
			for (let i = 0; i < 2; i++) {
				sys.advance_time(2);
				up_bytes['192.168.1.61'] += 256000;
				up_bytes['192.168.1.62'] += 256000;
				ctrl.step_tick();
			}
			let d61_dip = find_device(ctrl.handle_ubus('status', {}), '192.168.1.61');
			assert_eq(d61_dip.status, 'Observing');
			assert_eq(d61_dip.observe_up_sec, 6, 'timer preserved within grace window');
			assert_eq(d61_dip.grace_up_used, 4);

			// .61 resumes over-limit for 4s -> reaches 10s -> triggers upload AutoLimited
			// .62 stays low 2 more seconds (total 6s > grace 4s) -> resets to Normal
			sys.advance_time(2);
			up_bytes['192.168.1.61'] += 5120000;
			up_bytes['192.168.1.62'] += 256000;
			ctrl.step_tick();

			let d62_reset = find_device(ctrl.handle_ubus('status', {}), '192.168.1.62');
			assert_eq(d62_reset.status, 'Normal');
			assert_eq(d62_reset.observe_up_sec, 0);

			sys.advance_time(2);
			up_bytes['192.168.1.61'] += 5120000;
			let res_trig = ctrl.step_tick();
			assert_eq(length(res_trig.actions), 1);
			assert_eq(res_trig.actions[0].ip, '192.168.1.61');
			assert_eq(res_trig.actions[0].up_kbps, 1024);
			assert_eq(res_trig.actions[0].down_kbps, 0);

			let d61_lim = find_device(ctrl.handle_ubus('status', {}), '192.168.1.61');
			assert_eq(d61_lim.status, 'AutoLimited');
			assert_true(has_cmd(sys.get_exec_history(), ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark'], '192.168.1.61'));
		}
	},
	{
		name: 'E2E-05_manual_limit_overrides_auto_and_validates_params',
		fn: function() {
			let env = setup_base_sys({ detect_duration: 10, down_threshold: 50000 });
			let sys = env.sys;
			let down_bytes = { '192.168.1.60': 0 };

			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return { code: 0, stdout: make_nft_json({}, down_bytes), stderr: '' };
			});

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();
			ctrl.step_tick();

			// Trigger auto limit on .60
			for (let i = 0; i < 5; i++) {
				sys.advance_time(2);
				down_bytes['192.168.1.60'] += 20480000;
				ctrl.step_tick();
			}
			assert_eq(find_device(ctrl.handle_ubus('status', {}), '192.168.1.60').status, 'AutoLimited');

			sys.clear_exec_history();

			// Override with permanent manual limit
			let man_res = ctrl.handle_ubus('set_manual', {
				ip: '192.168.1.60',
				up_kbps: 512,
				down_kbps: 1024,
				duration_sec: 0,
				comment: 'Admin override'
			});
			assert_true(man_res.ok);

			let d60 = find_device(ctrl.handle_ubus('status', {}), '192.168.1.60');
			assert_eq(d60.status, 'ManualLimited');
			assert_eq(d60.limit_mode, 'manual');
			assert_eq(d60.up_limit_kbps, 512);
			assert_eq(d60.down_limit_kbps, 1024);
			assert_eq(d60.limit_expire_mono, 0);
			assert_eq(d60.comment, 'Admin override');

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'br-lan'], 'rate 1024kbit'));
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'pppoe-wan'], 'rate 512kbit'));
			assert_true(has_cmd(hist, ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark'], '192.168.1.60'));

			let saved = json(sys.read_file(STATE_PATH));
			assert_eq(saved.active_limits[0].mode, 'manual');
			assert_eq(saved.active_limits[0].expire_wall, 0);

			// Invalid params rejected cleanly
			assert_eq(ctrl.handle_ubus('set_manual', { ip: 'not-an-ip', up_kbps: 100 }).ok, false);
			assert_eq(ctrl.handle_ubus('set_manual', { ip: '192.168.1.60', up_kbps: 0, down_kbps: 0 }).ok, false);
			assert_eq(ctrl.handle_ubus('set_manual', { ip: '192.168.1.10', up_kbps: 512 }).ok, false, 'whitelisted IP rejected');

			// Manual limit & release on another IP (.70)
			assert_true(ctrl.handle_ubus('set_manual', { ip: '192.168.1.70', up_kbps: 256, down_kbps: 0, duration_sec: 600 }).ok);
			let rel_res = ctrl.handle_ubus('release', { ip: '192.168.1.70' });
			assert_true(rel_res.ok);
			assert_eq(rel_res.released, true);
			assert_eq(find_device(ctrl.handle_ubus('status', {}), '192.168.1.70').status, 'Normal');
			assert_eq(ctrl.handle_ubus('get_logs', { type: 'MANUAL_RELEASE', ip: '192.168.1.70' }).total, 1);
		}
	},
	{
		name: 'E2E-06_whitelist_addition_and_reload_releases_immediately',
		fn: function() {
			let env = setup_base_sys();
			let sys = env.sys;

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();

			assert_true(ctrl.handle_ubus('set_manual', {
				ip: '192.168.1.60',
				up_kbps: 512,
				down_kbps: 1024,
				duration_sec: 3600
			}).ok);
			assert_true(ctrl.handle_ubus('set_manual', {
				ip: '192.168.1.61',
				up_kbps: 256,
				down_kbps: 512,
				duration_sec: 3600
			}).ok);

			sys.clear_exec_history();

			// Add .60 to whitelist and trigger reload
			env.uci_cfg.wl1 = {
				'.type': 'whitelist',
				target: '192.168.1.60',
				comment: 'Newly exempted'
			};

			let rel_res = ctrl.handle_ubus('reload', {});
			assert_true(rel_res.ok);
			assert_eq(rel_res.reloaded_rules, 1, 'only .61 remains limited');

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['tc', 'filter', 'del', 'dev', 'br-lan'], 'u32'));
			assert_true(has_cmd(hist, ['tc', 'class', 'del', 'dev', 'br-lan']));
			assert_true(has_cmd(hist, ['nft', 'delete', 'element', 'inet', 'ipratelimit', 'limit_up_mark'], '192.168.1.60'));

			let st = ctrl.handle_ubus('status', {});
			let d60 = find_device(st, '192.168.1.60');
			assert_eq(d60.status, 'Normal');
			assert_eq(d60.exempt, true);
			assert_eq(find_device(st, '192.168.1.61').status, 'ManualLimited');

			let wl_logs = ctrl.handle_ubus('get_logs', { type: 'WHITELIST_RELEASE', ip: '192.168.1.60' });
			assert_eq(wl_logs.total, 1);

			let saved = json(sys.read_file(STATE_PATH));
			assert_eq(length(saved.active_limits), 1);
			assert_eq(saved.active_limits[0].ip, '192.168.1.61');
		}
	},
	{
		name: 'E2E-07_fw4_reload_rebuilds_nft_table_and_replays_active_rules',
		fn: function() {
			let env = setup_base_sys();
			let sys = env.sys;

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();

			assert_true(ctrl.handle_ubus('set_manual', {
				ip: '192.168.1.61',
				up_kbps: 512,
				down_kbps: 2048,
				duration_sec: 1800,
				comment: 'keep across fw4 reload'
			}).ok);

			sys.clear_exec_history();

			// Simulate fw4 hotplug invoking reload
			let r = ctrl.handle_reload();
			assert_true(r.ok);
			assert_eq(r.reloaded_rules, 1);

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['nft', 'delete', 'table', 'inet', 'ipratelimit']), 'old table cleaned before rebuild');
			assert_true(has_cmd(hist, ['sh', '-c'], 'table inet ipratelimit'), 'nft table rebuilt');
			assert_true(has_cmd(hist, ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark'], '192.168.1.61'), 'upload mark replayed');
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'br-lan'], 'rate 2048kbit'), 'downlink tc class replayed');
			assert_true(has_cmd(hist, ['tc', 'class', 'replace', 'dev', 'pppoe-wan'], 'rate 512kbit'), 'uplink tc class replayed');
		}
	},
	{
		name: 'E2E-08_shutdown_persists_state_and_cleans_tc_nft_and_reboot_restores',
		fn: function() {
			let env = setup_base_sys();
			let sys = env.sys;

			let ctrl = ctrl_mod.create_controller(sys);
			ctrl.start();

			assert_true(ctrl.handle_ubus('set_manual', {
				ip: '192.168.1.88',
				up_kbps: 400,
				down_kbps: 800,
				duration_sec: 1000,
				comment: 'persist across reboot'
			}).ok);

			// Advance 250s -> remaining should become 750s on shutdown
			sys.advance_time(250);
			sys.clear_exec_history();

			let sd = ctrl.shutdown();
			assert_true(sd.ok);
			assert_eq(ctrl.is_running(), false);

			let hist = sys.get_exec_history();
			assert_true(has_cmd(hist, ['tc', 'qdisc', 'del', 'dev', 'br-lan', 'root']));
			assert_true(has_cmd(hist, ['tc', 'qdisc', 'del', 'dev', 'pppoe-wan', 'root']));
			assert_true(has_cmd(hist, ['nft', 'flush', 'map', 'inet', 'ipratelimit', 'limit_up_mark']));
			assert_true(has_cmd(hist, ['nft', 'delete', 'table', 'inet', 'ipratelimit']));

			let saved = json(sys.read_file(STATE_PATH));
			assert_eq(length(saved.active_limits), 1);
			assert_eq(saved.active_limits[0].ip, '192.168.1.88');
			assert_eq(saved.active_limits[0].remaining_sec, 750);

			// Simulate 150s downtime during reboot, then start a fresh controller
			sys.advance_time(150);
			sys.clear_exec_history();
			let ctrl2 = ctrl_mod.create_controller(sys);
			let start2 = ctrl2.start();
			assert_eq(start2.restored, 1);

			let d88 = find_device(ctrl2.handle_ubus('status', {}), '192.168.1.88');
			assert_eq(d88.status, 'ManualLimited');
			assert_eq(d88.remaining_sec, 600);
			assert_true(has_cmd(sys.get_exec_history(), ['tc', 'class', 'replace', 'dev', 'br-lan'], 'rate 800kbit'));
			assert_true(has_cmd(sys.get_exec_history(), ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark'], '192.168.1.88'));
		}
	},
	{
		name: 'E2E-09_disabled_standby_and_clear_logs',
		fn: function() {
			let env = setup_base_sys({ enabled: '0' });
			let sys = env.sys;

			let ctrl = ctrl_mod.create_controller(sys);
			let s1 = ctrl.start();
			assert_true(s1.ok);
			assert_eq(s1.enabled, false);
			assert_eq(s1.running, false);

			let tk = ctrl.step_tick();
			assert_eq(tk.skipped, true);

			// Enabling in UCI and reloading activates daemon
			env.uci_cfg.global.enabled = '1';
			let r = ctrl.handle_ubus('reload', {});
			assert_true(r.ok);
			assert_eq(r.enabled, true);
			assert_eq(r.running, true);

			assert_true(ctrl.handle_ubus('set_manual', { ip: '192.168.1.99', up_kbps: 100, down_kbps: 200 }).ok);
			assert_eq(ctrl.handle_ubus('get_logs', {}).total, 1);
			assert_true(ctrl.handle_ubus('clear_logs', {}).ok);
			assert_eq(ctrl.handle_ubus('get_logs', {}).total, 0);
		}
	}
];

mock_sys.run_tests('daemon_e2e', tests);
