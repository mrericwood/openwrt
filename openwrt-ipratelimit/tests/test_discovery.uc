import * as mock_sys from './mock_sys.uc';
import * as discovery from '../ipratelimit/files/usr/share/ipratelimit/discovery.uc';

let assert_eq = mock_sys.assert_eq;
let assert_deep_eq = mock_sys.assert_deep_eq;

let tests = [
	{
		name: 'DISC-01_dhcp_leases_normal',
		fn: function() {
			let s = mock_sys.create();
			s.set_file('/tmp/dhcp.leases',
				"1700003600 aa:bb:cc:dd:ee:01 192.168.1.10 laptop-alice 01:aa:bb:cc:dd:ee:01\n" +
				"1700003600 aa:bb:cc:dd:ee:02 192.168.1.20 * *\n" +
				"1700003600 aa:bb:cc:dd:ee:03 192.168.1.30 phone-bob 01:aa:bb:cc:dd:ee:03\n"
			);
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: '[]',
				stderr: ''
			});

			let d = discovery.create(s, 'br-lan');
			d.refresh();

			assert_deep_eq(d.lookup('192.168.1.10'), {
				mac: 'aa:bb:cc:dd:ee:01',
				hostname: 'laptop-alice'
			}, 'first lease');

			assert_deep_eq(d.lookup('192.168.1.20'), {
				mac: 'aa:bb:cc:dd:ee:02',
				hostname: null
			}, 'star hostname normalized to null');

			assert_deep_eq(d.lookup('192.168.1.30'), {
				mac: 'aa:bb:cc:dd:ee:03',
				hostname: 'phone-bob'
			}, 'third lease');

			assert_deep_eq(d.lookup('192.168.1.99'), {
				mac: null,
				hostname: null
			}, 'unknown ip');
		}
	},
	{
		name: 'DISC-02_static_ip_from_neighbor_table',
		fn: function() {
			let s = mock_sys.create();
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: sprintf('%J', [
					{ dst: '192.168.1.50', lladdr: '11:22:33:44:55:01', state: ['REACHABLE'] },
					{ dst: '192.168.1.51', lladdr: '11:22:33:44:55:02', state: ['STALE'] },
					{ dst: '192.168.1.52', lladdr: '11:22:33:44:55:03', state: ['DELAY'] },
					{ dst: '192.168.1.53', lladdr: '11:22:33:44:55:04', state: ['PERMANENT'] },
					{ dst: '192.168.1.60', lladdr: '11:22:33:44:55:05', state: ['FAILED'] },
					{ dst: '192.168.1.61', state: ['INCOMPLETE'] }
				]),
				stderr: ''
			});

			let d = discovery.create(s, 'br-lan');
			d.refresh();

			assert_deep_eq(d.lookup('192.168.1.50'), { mac: '11:22:33:44:55:01', hostname: null }, 'REACHABLE');
			assert_deep_eq(d.lookup('192.168.1.51'), { mac: '11:22:33:44:55:02', hostname: null }, 'STALE');
			assert_deep_eq(d.lookup('192.168.1.52'), { mac: '11:22:33:44:55:03', hostname: null }, 'DELAY');
			assert_deep_eq(d.lookup('192.168.1.53'), { mac: '11:22:33:44:55:04', hostname: null }, 'PERMANENT');
			assert_deep_eq(d.lookup('192.168.1.60'), { mac: null, hostname: null }, 'FAILED ignored');
			assert_deep_eq(d.lookup('192.168.1.61'), { mac: null, hostname: null }, 'INCOMPLETE ignored');

			let hist = s.get_exec_history();
			assert_eq(length(hist), 1, 'exec called once');
			assert_deep_eq(hist[0], ['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], 'exact ip neigh command');
		}
	},
	{
		name: 'DISC-03_missing_file_and_malformed_data',
		fn: function() {
			let s = mock_sys.create();
			// Missing /tmp/dhcp.leases and invalid JSON from ip neigh
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: '{not valid json',
				stderr: ''
			});

			let d = discovery.create(s, 'br-lan');
			d.refresh();
			assert_deep_eq(d.lookup('192.168.1.10'), { mac: null, hostname: null }, 'missing file & bad json safe');

			// Malformed lease lines mixed with valid line, and non-zero ip neigh exit code
			s.set_file('/tmp/dhcp.leases',
				"\n" +
				"   # comment line\n" +
				"broken_single_field\n" +
				"1700003600 aa:bb:cc:dd:ee:01\n" +
				"1700003600 aa:bb:cc:dd:ee:02 192.168.1.12\n" +
				"1700003600 aa:bb:cc:dd:ee:09 192.168.1.15 valid-host *\n"
			);
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 1,
				stdout: '[{"dst":"192.168.1.88","lladdr":"aa:bb:cc:dd:ee:88","state":["REACHABLE"]}]',
				stderr: 'Cannot find device'
			});

			d.refresh();
			assert_deep_eq(d.lookup('192.168.1.12'), { mac: null, hostname: null }, 'incomplete 3-field line skipped');
			assert_deep_eq(d.lookup('192.168.1.15'), { mac: 'aa:bb:cc:dd:ee:09', hostname: 'valid-host' }, 'valid line parsed');
			assert_deep_eq(d.lookup('192.168.1.88'), { mac: null, hostname: null }, 'non-zero exec ignored');
			assert_deep_eq(d.lookup(null), { mac: null, hostname: null }, 'null ip lookup safe');
		}
	},
	{
		name: 'dhcp_priority_and_refresh_clears_stale',
		fn: function() {
			let s = mock_sys.create();
			s.set_file('/tmp/dhcp.leases',
				"1700003600 aa:bb:cc:dd:ee:10 192.168.1.10 nas-box *\n"
			);
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: sprintf('%J', [
					{ dst: '192.168.1.10', lladdr: 'ff:ff:ff:ff:ff:10', state: ['REACHABLE'] },
					{ dst: '192.168.1.20', lladdr: 'aa:bb:cc:dd:ee:20', state: ['STALE'] }
				]),
				stderr: ''
			});

			let d = discovery.create(s, 'br-lan');
			d.refresh();

			assert_deep_eq(d.lookup('192.168.1.10'), {
				mac: 'aa:bb:cc:dd:ee:10',
				hostname: 'nas-box'
			}, 'DHCP entry takes precedence over neighbor entry');
			assert_deep_eq(d.lookup('192.168.1.20'), {
				mac: 'aa:bb:cc:dd:ee:20',
				hostname: null
			}, 'neighbor supplements missing DHCP entry');

			// Remove lease and neighbor entry, then refresh
			s.set_file('/tmp/dhcp.leases', null);
			s.mock_exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', 'br-lan'], {
				code: 0,
				stdout: '[]',
				stderr: ''
			});

			d.refresh();
			assert_deep_eq(d.lookup('192.168.1.10'), { mac: null, hostname: null }, 'stale DHCP cleared');
			assert_deep_eq(d.lookup('192.168.1.20'), { mac: null, hostname: null }, 'stale neighbor cleared');
		}
	}
];

mock_sys.run_tests('discovery', tests);
