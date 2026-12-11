import * as mock_sys from './mock_sys.uc';
import * as whitelist from '../ipratelimit/files/usr/share/ipratelimit/whitelist.uc';

let assert_eq = mock_sys.assert_eq;
let assert_true = mock_sys.assert_true;
let assert_deep_eq = mock_sys.assert_deep_eq;

let tests = [
	{
		name: 'helper_ipv4_to_int',
		fn: function() {
			assert_eq(whitelist.ipv4_to_int('0.0.0.0'), 0, '0.0.0.0');
			assert_eq(whitelist.ipv4_to_int('192.168.1.10'), 3232235786, '192.168.1.10');
			assert_eq(whitelist.ipv4_to_int('255.255.255.255'), 4294967295, '255.255.255.255');

			assert_eq(whitelist.ipv4_to_int('192.168.1.256'), null, 'octet > 255');
			assert_eq(whitelist.ipv4_to_int('192.168.1'), null, 'too few octets');
			assert_eq(whitelist.ipv4_to_int('192.168.1.1.1'), null, 'too many octets');
			assert_eq(whitelist.ipv4_to_int('192.168.1.a'), null, 'non-numeric octet');
			assert_eq(whitelist.ipv4_to_int(''), null, 'empty string');
			assert_eq(whitelist.ipv4_to_int(null), null, 'null input');
			assert_eq(whitelist.ipv4_to_int(12345), null, 'integer input');
		}
	},
	{
		name: 'helper_parse_cidr',
		fn: function() {
			assert_deep_eq(
				whitelist.parse_cidr('192.168.1.240/28'),
				{ network: 3232236016, mask: 0xfffffff0, prefix: 28 },
				'192.168.1.240/28'
			);
			assert_deep_eq(
				whitelist.parse_cidr('192.168.1.245/28'),
				{ network: 3232236016, mask: 0xfffffff0, prefix: 28 },
				'host bits masked to network'
			);
			assert_deep_eq(
				whitelist.parse_cidr('10.0.0.1/32'),
				{ network: 167772161, mask: 0xffffffff, prefix: 32 },
				'/32'
			);
			assert_deep_eq(
				whitelist.parse_cidr('0.0.0.0/0'),
				{ network: 0, mask: 0, prefix: 0 },
				'/0'
			);

			assert_eq(whitelist.parse_cidr('192.168.1.0/33'), null, 'prefix > 32');
			assert_eq(whitelist.parse_cidr('192.168.1.0/-1'), null, 'negative prefix');
			assert_eq(whitelist.parse_cidr('192.168.1.0/'), null, 'missing prefix');
			assert_eq(whitelist.parse_cidr('192.168.1.0'), null, 'no slash');
			assert_eq(whitelist.parse_cidr('999.168.1.0/24'), null, 'invalid ip');
			assert_eq(whitelist.parse_cidr(null), null, 'null input');
		}
	},
	{
		name: 'helper_normalize_mac',
		fn: function() {
			assert_eq(whitelist.normalize_mac('AA:BB:CC:DD:EE:FF'), 'aabbccddeeff', 'colon uppercase');
			assert_eq(whitelist.normalize_mac('aa-bb-cc-dd-ee-ff'), 'aabbccddeeff', 'dash lowercase');
			assert_eq(whitelist.normalize_mac('AaBb.CcDd.EeFf'), 'aabbccddeeff', 'dot mixed case');
			assert_eq(whitelist.normalize_mac('AABBCCDDEEFF'), 'aabbccddeeff', 'no separator');
			assert_eq(whitelist.normalize_mac('  aa:bb:cc:dd:ee:ff  '), 'aabbccddeeff', 'trimmed');

			assert_eq(whitelist.normalize_mac('aa:bb:cc:dd:ee'), null, 'too short');
			assert_eq(whitelist.normalize_mac('aa:bb:cc:dd:ee:ff:00'), null, 'too long');
			assert_eq(whitelist.normalize_mac('gg:bb:cc:dd:ee:ff'), null, 'invalid hex');
			assert_eq(whitelist.normalize_mac(''), null, 'empty string');
			assert_eq(whitelist.normalize_mac(null), null, 'null input');
		}
	},
	{
		name: 'WL-01_exact_ip_match',
		fn: function() {
			let wl = whitelist.create();
			let warnings = wl.compile(['192.168.1.10'], []);
			assert_deep_eq(warnings, [], 'no warnings');

			assert_eq(wl.is_exempt('192.168.1.10', null), true, 'exact IP match');
			assert_eq(wl.is_exempt('192.168.1.11', null), false, 'non-matching IP');
			assert_eq(wl.is_exempt('192.168.1.10', '00:11:22:33:44:55'), true, 'exact IP match with unrelated MAC');
		}
	},
	{
		name: 'WL-02_cidr_subnet_boundaries',
		fn: function() {
			let wl = whitelist.create();
			let warnings = wl.compile(['192.168.1.240/28'], []);
			assert_deep_eq(warnings, [], 'no warnings');

			assert_eq(wl.is_exempt('192.168.1.240', null), true, '.240 network addr in /28');
			assert_eq(wl.is_exempt('192.168.1.241', null), true, '.241 inside /28');
			assert_eq(wl.is_exempt('192.168.1.255', null), true, '.255 broadcast addr in /28');
			assert_eq(wl.is_exempt('192.168.1.239', null), false, '.239 outside /28');
			assert_eq(wl.is_exempt('192.168.2.241', null), false, 'different /24');
		}
	},
	{
		name: 'WL-03_mac_case_and_separator_compat',
		fn: function() {
			let wl = whitelist.create();
			let warnings = wl.compile(['aa:bb:cc:dd:ee:ff'], []);
			assert_deep_eq(warnings, [], 'no warnings');

			assert_eq(wl.is_exempt('192.168.1.50', 'AA-BB-CC-DD-EE-FF'), true, 'uppercase dash MAC');
			assert_eq(wl.is_exempt('192.168.1.50', 'AABB.CCDD.EEFF'), true, 'uppercase dot MAC');
			assert_eq(wl.is_exempt('192.168.1.50', 'aabbccddeeff'), true, 'compact lowercase MAC');
			assert_eq(wl.is_exempt('192.168.1.50', '11:22:33:44:55:66'), false, 'non-matching MAC');
			assert_eq(wl.is_exempt('192.168.1.50', null), false, 'null MAC');
		}
	},
	{
		name: 'WL-04_self_ip_auto_exemption',
		fn: function() {
			let wl = whitelist.create();
			let warnings = wl.compile([], ['192.168.1.1', '10.10.0.1']);
			assert_deep_eq(warnings, [], 'no warnings');

			assert_eq(wl.is_exempt('192.168.1.1', null), true, 'primary LAN self IP');
			assert_eq(wl.is_exempt('10.10.0.1', null), true, 'secondary LAN self IP');
			assert_eq(wl.is_exempt('192.168.1.2', null), false, 'non-self IP');
		}
	},
	{
		name: 'invalid_entries_tolerance_and_warnings',
		fn: function() {
			let wl = whitelist.create();
			let warnings = wl.compile(
				[
					'192.168.1.10',
					'999.999.999.999',
					'192.168.1.0/33',
					'not-a-mac',
					'',
					123,
					'10.0.0.0/8',
					'DE:AD:BE:EF:00:01'
				],
				['192.168.1.1', 'bad-self-ip']
			);

			assert_eq(length(warnings), 6, 'collected 6 warnings (5 entries + 1 self_ip)');
			assert_eq(wl.is_exempt('192.168.1.10', null), true, 'valid exact IP still compiled');
			assert_eq(wl.is_exempt('10.20.30.40', null), true, 'valid CIDR still compiled');
			assert_eq(wl.is_exempt('192.168.1.99', 'de-ad-be-ef-00-01'), true, 'valid MAC still compiled');
			assert_eq(wl.is_exempt('192.168.1.1', null), true, 'valid self IP still compiled');
			assert_eq(wl.is_exempt('192.168.1.99', null), false, 'unrelated IP not exempt');
		}
	},
	{
		name: 'recompile_and_null_safety',
		fn: function() {
			let wl = whitelist.create();
			wl.compile(['192.168.1.10'], ['192.168.1.1']);
			assert_eq(wl.is_exempt('192.168.1.10', null), true);
			assert_eq(wl.is_exempt('192.168.1.1', null), true);

			// Recompile replaces previous entries
			let w2 = wl.compile(['192.168.1.20'], []);
			assert_deep_eq(w2, []);
			assert_eq(wl.is_exempt('192.168.1.10', null), false, 'old exact IP cleared');
			assert_eq(wl.is_exempt('192.168.1.1', null), false, 'old self IP cleared');
			assert_eq(wl.is_exempt('192.168.1.20', null), true, 'new exact IP active');

			// Null inputs
			let w3 = wl.compile(null, null);
			assert_deep_eq(w3, []);
			assert_eq(wl.is_exempt(null, null), false, 'null ip and mac');
			assert_eq(wl.is_exempt('invalid-ip', 'invalid-mac'), false, 'invalid ip and mac');
		}
	}
];

mock_sys.run_tests('whitelist', tests);
