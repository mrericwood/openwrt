import * as mock_sys from './mock_sys.uc';
import * as config_mod from '../ipratelimit/files/usr/share/ipratelimit/config.uc';

let assert_eq = mock_sys.assert_eq;
let assert_true = mock_sys.assert_true;
let assert_deep_eq = mock_sys.assert_deep_eq;

let ip_addr_br_lan_json = '[{"ifindex":5,"ifname":"br-lan","addr_info":[{"family":"inet","local":"192.168.1.1","prefixlen":24}]}]';

let tests = [
	{
		name: 'CFG-01_full_uci_and_dynamic_wan',
		fn: function() {
			let s = mock_sys.create();
			s.mock_uci('ipratelimit', {
				global: {
					'.type': 'global',
					enabled: '1',
					lan_ifname: 'br-lan',
					wan_ifname: 'wan',
					sample_interval: '3',
					detect_duration: '120',
					grace_seconds: '15',
					up_threshold: '20480',
					down_threshold: '102400',
					auto_limit_up: '512',
					auto_limit_down: '4096',
					penalty_duration: '3600',
					limit_both_dirs: '1',
					clear_conntrack: '0'
				},
				cfg01: {
					'.type': 'whitelist',
					target: '192.168.1.10',
					comment: 'NAS'
				},
				cfg02: {
					'.type': 'whitelist',
					target: 'AA:BB:CC:DD:EE:FF',
					comment: 'Admin'
				},
				cfg03: {
					'.type': 'manual_rule',
					ip: '192.168.1.105',
					up_limit: '512',
					down_limit: '1024',
					expire_at: '0',
					comment: 'Guest'
				}
			});
			s.mock_ubus('network.interface.wan', 'status', {
				up: true,
				l3_device: 'pppoe-wan',
				device: 'eth0.2'
			});
			s.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: ip_addr_br_lan_json,
				stderr: ''
			});

			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_true(res.ok, 'res.ok should be true');
			assert_deep_eq(res.errors, [], 'no errors expected');

			let c = res.config;
			assert_eq(c.enabled, true);
			assert_eq(c.lan_ifname, 'br-lan');
			assert_eq(c.wan_logical, 'wan');
			assert_eq(c.wan_ifname, 'pppoe-wan');
			assert_deep_eq(c.lan_self_ips, ['192.168.1.1']);
			assert_eq(c.sample_interval, 3);
			assert_eq(c.detect_duration, 120);
			assert_eq(c.grace_seconds, 15);
			assert_eq(c.up_threshold_kbps, 20480);
			assert_eq(c.down_threshold_kbps, 102400);
			assert_eq(c.auto_limit_up_kbps, 512);
			assert_eq(c.auto_limit_down_kbps, 4096);
			assert_eq(c.penalty_duration, 3600);
			assert_eq(c.limit_both_dirs, true);
			assert_eq(c.clear_conntrack, false);

			assert_deep_eq(c.whitelist, [
				{ target: '192.168.1.10', comment: 'NAS' },
				{ target: 'AA:BB:CC:DD:EE:FF', comment: 'Admin' }
			]);
			assert_deep_eq(c.manual_rules, [
				{ ip: '192.168.1.105', up_kbps: 512, down_kbps: 1024, expire_at: 0, comment: 'Guest' }
			]);
		}
	},
	{
		name: 'CFG-02_defaults_for_missing_optional_fields',
		fn: function() {
			let s = mock_sys.create();
			s.mock_uci('ipratelimit', {
				global: {
					'.type': 'global',
					enabled: '1'
				}
			});
			s.mock_ubus('network.interface.wan', 'status', {
				l3_device: 'eth1'
			});
			s.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: ip_addr_br_lan_json,
				stderr: ''
			});

			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_true(res.ok, 'minimal config should load cleanly');
			assert_deep_eq(res.errors, []);

			let c = res.config;
			assert_eq(c.enabled, true);
			assert_eq(c.lan_ifname, 'br-lan');
			assert_eq(c.wan_logical, 'wan');
			assert_eq(c.wan_ifname, 'eth1');
			assert_eq(c.sample_interval, 2);
			assert_eq(c.detect_duration, 300);
			assert_eq(c.grace_seconds, 10);
			assert_eq(c.up_threshold_kbps, 10240);
			assert_eq(c.down_threshold_kbps, 51200);
			assert_eq(c.auto_limit_up_kbps, 1024);
			assert_eq(c.auto_limit_down_kbps, 2048);
			assert_eq(c.penalty_duration, 86400);
			assert_eq(c.limit_both_dirs, false);
			assert_eq(c.clear_conntrack, true);
			assert_deep_eq(c.whitelist, []);
			assert_deep_eq(c.manual_rules, []);
		}
	},
	{
		name: 'CFG-03_invalid_params_clamped_and_reported',
		fn: function() {
			let s = mock_sys.create();
			s.mock_uci('ipratelimit', {
				global: {
					'.type': 'global',
					enabled: 'maybe',
					sample_interval: '-5',
					detect_duration: '5',
					grace_seconds: '999',
					up_threshold: 'not_a_number',
					down_threshold: '-100',
					penalty_duration: '999999999'
				}
			});

			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_eq(res.ok, false, 'invalid parameters should set ok=false');
			assert_true(length(res.errors) >= 5, 'should report all validation errors');

			let c = res.config;
			assert_eq(c.enabled, true, 'invalid bool falls back to default');
			assert_eq(c.sample_interval, 1, 'sample_interval clamped to min 1');
			assert_eq(c.detect_duration, 10, 'detect_duration clamped to min 10');
			assert_eq(c.grace_seconds, 60, 'grace_seconds clamped to max 60');
			assert_eq(c.up_threshold_kbps, 10240, 'non-numeric up_threshold falls back to default');
			assert_eq(c.down_threshold_kbps, 0, 'negative down_threshold clamped to 0');
			assert_eq(c.penalty_duration, 999999999, 'penalty_duration has no upper bound');
		}
	},
	{
		name: 'CFG-04_wan_not_connected_fallback',
		fn: function() {
			let s = mock_sys.create();
			s.mock_uci('ipratelimit', {
				global: {
					'.type': 'global',
					enabled: '0',
					wan_ifname: 'wan2'
				}
			});
			// No ubus mock -> ubus_call returns null
			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_true(res.ok);
			assert_eq(res.config.enabled, false);
			assert_eq(res.config.wan_logical, 'wan2');
			assert_eq(res.config.wan_ifname, 'wan2');

			// Also test ubus returning object without l3_device
			s.mock_ubus('network.interface.wan2', 'status', { up: false });
			assert_eq(cfg_mgr.resolve_wan_ifname('wan2'), 'wan2');
		}
	},
	{
		name: 'missing_uci_package_returns_error_and_defaults',
		fn: function() {
			let s = mock_sys.create();
			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_eq(res.ok, false);
			assert_true(length(res.errors) == 1);
			assert_eq(res.config.sample_interval, 2);
			assert_eq(res.config.lan_ifname, 'br-lan');
			assert_eq(res.config.wan_ifname, 'wan');
		}
	},
	{
		name: 'resolve_lan_ips_edge_cases',
		fn: function() {
			let s = mock_sys.create();
			let cfg_mgr = config_mod.create(s);

			// Multiple IPs + duplicate IP
			s.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: '[{"ifname":"br-lan","addr_info":[{"family":"inet","local":"192.168.1.1"},{"family":"inet","local":"10.0.0.1"},{"family":"inet","local":"192.168.1.1"}]}]',
				stderr: ''
			});
			assert_deep_eq(cfg_mgr.resolve_lan_ips('br-lan'), ['192.168.1.1', '10.0.0.1']);

			// Non-zero exit code
			s.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-bad'], {
				code: 1,
				stdout: '',
				stderr: 'Device "br-bad" does not exist.'
			});
			assert_deep_eq(cfg_mgr.resolve_lan_ips('br-bad'), []);

			// Malformed JSON
			s.mock_exec(['ip', '-4', '-j', 'addr', 'show', 'dev', 'br-corrupt'], {
				code: 0,
				stdout: '{invalid json',
				stderr: ''
			});
			assert_deep_eq(cfg_mgr.resolve_lan_ips('br-corrupt'), []);
		}
	},
	{
		name: 'invalid_whitelist_and_manual_rule_sections',
		fn: function() {
			let s = mock_sys.create();
			s.mock_uci('ipratelimit', {
				global: { '.type': 'global', enabled: '1' },
				wl_bad: { '.type': 'whitelist', comment: 'no target' },
				mr_bad: { '.type': 'manual_rule', up_limit: '100' },
				mr_bad_num: { '.type': 'manual_rule', ip: '192.168.1.50', up_limit: 'abc', down_limit: '-1', expire_at: 'xyz' }
			});

			let cfg_mgr = config_mod.create(s);
			let res = cfg_mgr.load();

			assert_eq(res.ok, false);
			assert_eq(length(res.config.whitelist), 0);
			assert_eq(length(res.config.manual_rules), 1);
			assert_deep_eq(res.config.manual_rules[0], {
				ip: '192.168.1.50',
				up_kbps: 0,
				down_kbps: 0,
				expire_at: 0,
				comment: ''
			});
		}
	}
];

mock_sys.run_tests('config', tests);
