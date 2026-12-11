import * as mock_sys from './mock_sys.uc';
import * as shaper_mod from '../ipratelimit/files/usr/share/ipratelimit/shaper.uc';

let assert_eq = mock_sys.assert_eq;
let assert_true = mock_sys.assert_true;
let assert_deep_eq = mock_sys.assert_deep_eq;

function cmd_starts_with(cmd, prefix) {
	if (length(cmd) < length(prefix))
		return false;
	for (let i = 0; i < length(prefix); i++) {
		if (cmd[i] != prefix[i])
			return false;
	}
	return true;
}

function find_cmd(hist, prefix) {
	for (let c in hist) {
		if (cmd_starts_with(c, prefix))
			return c;
	}
	return null;
}

function count_cmd(hist, prefix) {
	let n = 0;
	for (let c in hist) {
		if (cmd_starts_with(c, prefix))
			n++;
	}
	return n;
}

let tests = [
	{
		name: 'SHP-01_init_and_teardown_root_qdiscs',
		fn: function() {
			let s = mock_sys.create();
			// Simulate qdisc del failing when no qdisc exists yet (fault-tolerant)
			s.mock_exec(['tc', 'qdisc', 'del'], { code: 2, stdout: '', stderr: 'Cannot delete qdisc with handle of zero.' });

			let sh = shaper_mod.create(s, 'br-lan', 'pppoe-wan', false);
			assert_true(sh.init(), 'init succeeds even if qdisc del returns non-zero');

			let hist = s.get_exec_history();
			assert_eq(length(hist), 6, 'expected 6 tc commands for 2 interfaces');

			assert_deep_eq(hist[0], ['tc', 'qdisc', 'del', 'dev', 'br-lan', 'root']);
			assert_deep_eq(hist[1], ['tc', 'qdisc', 'add', 'dev', 'br-lan', 'root', 'handle', '1:', 'htb', 'default', '1', 'r2q', '100']);
			assert_deep_eq(hist[2], ['tc', 'class', 'add', 'dev', 'br-lan', 'parent', '1:', 'classid', '1:1', 'htb', 'rate', '10000mbit', 'ceil', '10000mbit']);

			assert_deep_eq(hist[3], ['tc', 'qdisc', 'del', 'dev', 'pppoe-wan', 'root']);
			assert_deep_eq(hist[4], ['tc', 'qdisc', 'add', 'dev', 'pppoe-wan', 'root', 'handle', '1:', 'htb', 'default', '1', 'r2q', '100']);
			assert_deep_eq(hist[5], ['tc', 'class', 'add', 'dev', 'pppoe-wan', 'parent', '1:', 'classid', '1:1', 'htb', 'rate', '10000mbit', 'ceil', '10000mbit']);

			s.clear_exec_history();
			assert_true(sh.teardown(), 'teardown succeeds');
			let thist = s.get_exec_history();
			assert_deep_eq(thist[0], ['tc', 'qdisc', 'del', 'dev', 'br-lan', 'root']);
			assert_deep_eq(thist[1], ['tc', 'qdisc', 'del', 'dev', 'pppoe-wan', 'root']);
			assert_deep_eq(thist[2], ['nft', 'flush', 'map', 'inet', 'ipratelimit', 'limit_up_mark']);
		}
	},
	{
		name: 'SHP-02_unidirectional_download_only_and_upload_only',
		fn: function() {
			let s = mock_sys.create();
			let sh = shaper_mod.create(s, 'br-lan', 'pppoe-wan', false);
			sh.init();
			s.clear_exec_history();

			// Download-only limit
			assert_true(sh.apply_limit('192.168.1.50', 0, 2048), 'apply download-only');
			let hist = s.get_exec_history();

			assert_eq(length(hist), 3, 'only 3 lan tc commands for download-only');
			assert_deep_eq(hist[0], ['tc', 'class', 'replace', 'dev', 'br-lan', 'parent', '1:', 'classid', '1:a', 'htb', 'rate', '2048kbit', 'ceil', '2048kbit']);
			assert_deep_eq(hist[1], ['tc', 'qdisc', 'replace', 'dev', 'br-lan', 'parent', '1:a', 'handle', 'a:', 'fq_codel']);
			assert_deep_eq(hist[2], ['tc', 'filter', 'replace', 'dev', 'br-lan', 'protocol', 'ip', 'parent', '1:0', 'prio', '10', 'handle', '800::a', 'u32', 'match', 'ip', 'dst', '192.168.1.50/32', 'flowid', '1:a']);
			assert_eq(find_cmd(hist, ['nft']), null, 'no nft mark added for download-only');
			assert_eq(find_cmd(hist, ['tc', 'class', 'replace', 'dev', 'pppoe-wan']), null, 'no wan tc class for download-only');

			// Upload-only limit for another IP (gets ID 11 -> 0xb, mark 0x1000b)
			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.51', 1024, 0), 'apply upload-only');
			let hist2 = s.get_exec_history();

			assert_eq(length(hist2), 4, 'only 1 nft + 3 wan tc commands for upload-only');
			assert_deep_eq(hist2[0], ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.51 : 0x1000b }']);
			assert_deep_eq(hist2[1], ['tc', 'class', 'replace', 'dev', 'pppoe-wan', 'parent', '1:', 'classid', '1:b', 'htb', 'rate', '1024kbit', 'ceil', '1024kbit']);
			assert_deep_eq(hist2[2], ['tc', 'qdisc', 'replace', 'dev', 'pppoe-wan', 'parent', '1:b', 'handle', 'b:', 'fq_codel']);
			assert_deep_eq(hist2[3], ['tc', 'filter', 'replace', 'dev', 'pppoe-wan', 'protocol', 'ip', 'parent', '1:0', 'prio', '10', 'handle', '0x1000b', 'fw', 'flowid', '1:b']);
			assert_eq(find_cmd(hist2, ['tc', 'class', 'replace', 'dev', 'br-lan']), null, 'no lan tc class for upload-only');
		}
	},
	{
		name: 'SHP-03_update_existing_ip_reuses_id_and_clears_removed_direction',
		fn: function() {
			let s = mock_sys.create();
			let sh = shaper_mod.create(s, 'br-lan', 'pppoe-wan', false);
			sh.init();
			s.clear_exec_history();

			// Initial bidirectional limit -> ID 10 (0xa / 0x1000a)
			assert_true(sh.apply_limit('192.168.1.50', 1024, 2048), 'initial bidirectional limit');
			let hist1 = s.get_exec_history();
			assert_true(find_cmd(hist1, ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.50 : 0x1000a }']) != null, 'nft mark 0x1000a');

			// Update rate on same IP -> must reuse 1:a and 0x1000a
			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.50', 512, 4096), 'update bidirectional limit');
			let hist2 = s.get_exec_history();

			assert_true(find_cmd(hist2, ['tc', 'class', 'replace', 'dev', 'br-lan', 'parent', '1:', 'classid', '1:a', 'htb', 'rate', '4096kbit', 'ceil', '4096kbit']) != null, 'reuses classid 1:a on lan');
			assert_true(find_cmd(hist2, ['tc', 'class', 'replace', 'dev', 'pppoe-wan', 'parent', '1:', 'classid', '1:a', 'htb', 'rate', '512kbit', 'ceil', '512kbit']) != null, 'reuses classid 1:a on wan');
			assert_true(find_cmd(hist2, ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.50 : 0x1000a }']) != null, 'reuses mark 0x1000a');

			// Update to download-only (up_kbps = 0) -> must clean up upload rules while keeping download
			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.50', 0, 1024), 'disable upload direction');
			let hist3 = s.get_exec_history();

			assert_true(find_cmd(hist3, ['tc', 'class', 'replace', 'dev', 'br-lan', 'parent', '1:', 'classid', '1:a', 'htb', 'rate', '1024kbit', 'ceil', '1024kbit']) != null, 'updates lan download');
			assert_true(find_cmd(hist3, ['nft', 'delete', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.50 }']) != null, 'deletes nft mark');
			assert_true(find_cmd(hist3, ['tc', 'filter', 'del', 'dev', 'pppoe-wan', 'parent', '1:0', 'prio', '10', 'handle', '0x1000a', 'fw']) != null, 'deletes wan filter');
			assert_true(find_cmd(hist3, ['tc', 'class', 'del', 'dev', 'pppoe-wan', 'classid', '1:a']) != null, 'deletes wan class');
		}
	},
	{
		name: 'SHP-04_remove_limit_and_recycle_id',
		fn: function() {
			let s = mock_sys.create();
			let sh = shaper_mod.create(s, 'br-lan', 'pppoe-wan', false);
			sh.init();

			sh.apply_limit('192.168.1.50', 1024, 2048); // ID 10 (0xa)
			sh.apply_limit('192.168.1.51', 1024, 2048); // ID 11 (0xb)
			s.clear_exec_history();

			assert_true(sh.remove_limit('192.168.1.50'), 'remove_limit existing IP returns true');
			let hist = s.get_exec_history();

			assert_deep_eq(hist[0], ['tc', 'filter', 'del', 'dev', 'br-lan', 'parent', '1:0', 'prio', '10', 'handle', '800::a', 'u32']);
			assert_deep_eq(hist[1], ['tc', 'class', 'del', 'dev', 'br-lan', 'classid', '1:a']);
			assert_deep_eq(hist[2], ['nft', 'delete', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.50 }']);
			assert_deep_eq(hist[3], ['tc', 'filter', 'del', 'dev', 'pppoe-wan', 'parent', '1:0', 'prio', '10', 'handle', '0x1000a', 'fw']);
			assert_deep_eq(hist[4], ['tc', 'class', 'del', 'dev', 'pppoe-wan', 'classid', '1:a']);

			// Removing again is a no-op returning false
			s.clear_exec_history();
			assert_eq(sh.remove_limit('192.168.1.50'), false, 'remove_limit non-existent IP returns false');
			assert_eq(length(s.get_exec_history()), 0, 'no commands run for unknown IP');

			// New IP should reuse recycled ID 10 (0xa / 0x1000a)
			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.60', 512, 1024), 'apply limit to new IP');
			let hist2 = s.get_exec_history();
			assert_true(find_cmd(hist2, ['tc', 'class', 'replace', 'dev', 'br-lan', 'parent', '1:', 'classid', '1:a']) != null, 'recycled classid 1:a');
			assert_true(find_cmd(hist2, ['nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark', '{ 192.168.1.60 : 0x1000a }']) != null, 'recycled mark 0x1000a');
		}
	},
	{
		name: 'SHP-05_clear_conntrack_enabled_and_disabled',
		fn: function() {
			let s1 = mock_sys.create();
			let sh_on = shaper_mod.create(s1, 'br-lan', 'pppoe-wan', true);
			sh_on.init();
			s1.clear_exec_history();

			sh_on.apply_limit('192.168.1.50', 1024, 2048);
			let h1 = s1.get_exec_history();
			assert_true(find_cmd(h1, ['conntrack', '-D', '-s', '192.168.1.50']) != null, 'clears src conntrack');
			assert_true(find_cmd(h1, ['conntrack', '-D', '-d', '192.168.1.50']) != null, 'clears dst conntrack');

			let s2 = mock_sys.create();
			let sh_off = shaper_mod.create(s2, 'br-lan', 'pppoe-wan', false);
			sh_off.init();
			s2.clear_exec_history();

			sh_off.apply_limit('192.168.1.50', 1024, 2048);
			let h2 = s2.get_exec_history();
			assert_eq(count_cmd(h2, ['conntrack']), 0, 'does not run conntrack when disabled');
		}
	},
	{
		name: 'edge_cases_and_check_flow_offloading',
		fn: function() {
			let s = mock_sys.create();
			let sh = shaper_mod.create(s, 'br-lan', 'pppoe-wan', false);

			// Flow offloading: missing UCI
			assert_deep_eq(sh.check_flow_offloading(), { sw_offload: false, hw_offload: false }, 'missing firewall uci');

			// Flow offloading: disabled
			s.mock_uci('firewall', {
				cfg01e63d: { '.type': 'defaults', flow_offloading: '0', flow_offloading_hw: '0' }
			});
			assert_deep_eq(sh.check_flow_offloading(), { sw_offload: false, hw_offload: false }, 'offloading disabled');

			// Flow offloading: sw only
			s.mock_uci('firewall', {
				cfg01e63d: { '.type': 'defaults', flow_offloading: '1', flow_offloading_hw: '0' }
			});
			assert_deep_eq(sh.check_flow_offloading(), { sw_offload: true, hw_offload: false }, 'sw_offload enabled');

			// Flow offloading: both sw & hw
			s.mock_uci('firewall', {
				cfg01e63d: { '.type': 'defaults', flow_offloading: '1', flow_offloading_hw: '1' }
			});
			assert_deep_eq(sh.check_flow_offloading(), { sw_offload: true, hw_offload: true }, 'both sw & hw offload enabled');

			// Invalid IP & 0,0 edge cases
			assert_eq(sh.apply_limit('', 100, 100), false, 'empty IP returns false');
			assert_eq(sh.apply_limit(null, 100, 100), false, 'null IP returns false');

			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.99', 0, 0), '0,0 on unlimited IP is no-op');
			assert_eq(length(s.get_exec_history()), 0, 'no commands for 0,0 on unlimited IP');

			sh.apply_limit('192.168.1.99', 500, 500);
			s.clear_exec_history();
			assert_true(sh.apply_limit('192.168.1.99', 0, 0), '0,0 on limited IP removes limit');
			assert_true(find_cmd(s.get_exec_history(), ['nft', 'delete', 'element']) != null, '0,0 removed nft mark');

			// init failure returns false and logs syslog
			let s_err = mock_sys.create();
			s_err.mock_exec(['tc', 'qdisc', 'add'], { code: 1, stdout: '', stderr: 'RTNETLINK answers: Operation not permitted' });
			let sh_err = shaper_mod.create(s_err, 'br-lan', 'pppoe-wan', false);
			assert_eq(sh_err.init(), false, 'init returns false when tc qdisc add fails');
			assert_true(length(s_err.get_logs()) > 0, 'logs error on init failure');
		}
	}
];

mock_sys.run_tests('shaper', tests);
