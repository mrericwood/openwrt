import * as mock_sys from './mock_sys.uc';
import * as collector from '../ipratelimit/files/usr/share/ipratelimit/collector.uc';

const assert_true = mock_sys.assert_true;
const assert_eq = mock_sys.assert_eq;
const assert_deep_eq = mock_sys.assert_deep_eq;

function make_nft_json(up_elems, down_elems) {
	return sprintf('%J', {
		nftables: [
			{ metainfo: { version: '1.0.9', json_schema_version: 1 } },
			{ table: { family: 'inet', name: 'ipratelimit' } },
			{
				set: {
					family: 'inet',
					name: 'acct_up',
					table: 'ipratelimit',
					type: 'ipv4_addr',
					elem: up_elems
				}
			},
			{
				set: {
					family: 'inet',
					name: 'acct_down',
					table: 'ipratelimit',
					type: 'ipv4_addr',
					elem: down_elems
				}
			}
		]
	});
}

function nft_elem(ip, bytes) {
	return {
		elem: {
			val: ip,
			timeout: 300,
			expires: 298,
			counter: {
				packets: 10,
				bytes: bytes
			}
		}
	};
}

let tests = [
	{
		name: 'init_and_destroy_table',
		fn: function() {
			let sys = mock_sys.create();
			sys.mock_exec(['nft', 'delete'], { code: 0, stdout: '', stderr: '' });
			sys.mock_exec(['sh', '-c'], { code: 0, stdout: '', stderr: '' });

			let col = collector.create(sys, 'br-lan', 'pppoe-wan');
			assert_eq(col.init_table(), true, 'init_table returns true');

			let hist = sys.get_exec_history();
			assert_eq(length(hist), 2, 'init_table executes delete then nft -f -');
			assert_deep_eq(hist[0], ['nft', 'delete', 'table', 'inet', 'ipratelimit']);
			assert_eq(hist[1][0], 'sh');
			assert_true(index(hist[1][2], 'table inet ipratelimit') >= 0, 'nft script creates inet ipratelimit');
			assert_true(index(hist[1][2], 'iifname "br-lan" oifname "pppoe-wan"') >= 0, 'uses lan and wan ifnames');

			sys.clear_exec_history();
			assert_eq(col.destroy_table(), true);
			hist = sys.get_exec_history();
			assert_eq(length(hist), 1);
			assert_deep_eq(hist[0], ['nft', 'delete', 'table', 'inet', 'ipratelimit']);
		}
	},
	{
		name: 'COL-01_first_sample_baseline_returns_zero',
		fn: function() {
			let sys = mock_sys.create();
			sys.set_mono(10);
			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], {
				code: 0,
				stdout: make_nft_json(
					[ nft_elem('192.168.1.50', 10000) ],
					[ nft_elem('192.168.1.50', 50000) ]
				),
				stderr: ''
			});

			let col = collector.create(sys, 'br-lan', 'pppoe-wan');
			let res = col.sample();

			assert_true(exists(res, '192.168.1.50'), 'IP present in first sample');
			assert_eq(res['192.168.1.50'].up_kbps, 0, 'first sample up_kbps is 0');
			assert_eq(res['192.168.1.50'].down_kbps, 0, 'first sample down_kbps is 0');
			assert_eq(res['192.168.1.50'].up_bytes, 10000);
			assert_eq(res['192.168.1.50'].down_bytes, 50000);
		}
	},
	{
		name: 'COL-02_two_second_delta_rate_calculation',
		fn: function() {
			let sys = mock_sys.create();
			sys.set_mono(10);

			let up_bytes = 0;
			let down_bytes = 0;
			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return {
					code: 0,
					stdout: make_nft_json(
						[ nft_elem('192.168.1.50', up_bytes) ],
						[ nft_elem('192.168.1.50', down_bytes) ]
					),
					stderr: ''
				};
			});

			let col = collector.create(sys, 'br-lan', 'pppoe-wan');
			let s1 = col.sample();
			assert_eq(s1['192.168.1.50'].up_kbps, 0);

			sys.advance_time(2);
			up_bytes = 256000;
			down_bytes = 512000;
			let s2 = col.sample();

			// 256000 * 8 / 2 / 1024 = 1000 Kbps; 512000 * 8 / 2 / 1024 = 2000 Kbps
			assert_eq(s2['192.168.1.50'].up_kbps, 1000.0, 'up_kbps == 1000');
			assert_eq(s2['192.168.1.50'].down_kbps, 2000.0, 'down_kbps == 2000');
		}
	},
	{
		name: 'COL-03_counter_reset_on_fw4_reload',
		fn: function() {
			let sys = mock_sys.create();
			sys.set_mono(100);

			let up_bytes = 500000;
			let down_bytes = 800000;
			sys.mock_exec(['nft', '-j', 'list', 'table', 'inet', 'ipratelimit'], function() {
				return {
					code: 0,
					stdout: make_nft_json(
						[ nft_elem('192.168.1.60', up_bytes) ],
						[ nft_elem('192.168.1.60', down_bytes) ]
					),
					stderr: ''
				};
			});

			let col = collector.create(sys, 'br-lan', 'wan');
			col.sample();

			// Simulate fw4 reload resetting counters below previous values
			sys.advance_time(2);
			up_bytes = 1024;
			down_bytes = 2048;
			let s2 = col.sample();
			assert_eq(s2['192.168.1.60'].up_kbps, 0, 'negative delta ignored -> up_kbps 0');
			assert_eq(s2['192.168.1.60'].down_kbps, 0, 'negative delta ignored -> down_kbps 0');

			// Next sample uses the reset baseline (1024 -> 257024 in 2s = +256000B = 1000 Kbps)
			sys.advance_time(2);
			up_bytes = 257024;
			down_bytes = 2048;
			let s3 = col.sample();
			assert_eq(s3['192.168.1.60'].up_kbps, 1000.0, 'baseline reset after counter drop');
			assert_eq(s3['192.168.1.60'].down_kbps, 0);
		}
	},
	{
		name: 'error_handling_empty_and_malformed_nft_output',
		fn: function() {
			let sys = mock_sys.create();
			let col = collector.create(sys, 'br-lan', 'wan');

			// Non-zero exit code
			sys.mock_exec(['nft', '-j'], { code: 1, stdout: '', stderr: 'No such file or directory' });
			assert_deep_eq(col.sample(), {}, 'exec failure returns empty map');

			// Malformed JSON
			sys.mock_exec(['nft', '-j'], { code: 0, stdout: '{bad json', stderr: '' });
			assert_deep_eq(col.sample(), {}, 'malformed json returns empty map');

			// Empty sets
			sys.mock_exec(['nft', '-j'], { code: 0, stdout: make_nft_json([], []), stderr: '' });
			assert_deep_eq(col.sample(), {}, 'empty sets return empty map');
		}
	}
];

mock_sys.run_tests('collector', tests);
