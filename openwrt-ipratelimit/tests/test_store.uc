import * as mock_sys from './mock_sys.uc';
import * as store_mod from '../ipratelimit/files/usr/share/ipratelimit/store.uc';

let assert_eq = mock_sys.assert_eq;
let assert_true = mock_sys.assert_true;
let assert_deep_eq = mock_sys.assert_deep_eq;

const STATE_PATH = '/etc/ipratelimit/state.json';
const LOG_PATH = '/etc/ipratelimit/events.log';

let tests = [
	{
		name: 'STR-01_normal_reboot_remaining_time',
		fn: function() {
			let s = mock_sys.create();
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, 262144);

			let ok = st.save_state([
				{
					ip: '192.168.1.120',
					mac: 'AA:BB:CC:11:22:33',
					hostname: 'pc-alice',
					mode: 'auto',
					up_kbps: 1024,
					down_kbps: 2048,
					start_mono: 50,
					expire_mono: 1100,
					comment: 'auto limit'
				}
			], 100, 1000);

			assert_true(ok, 'save_state returns true');
			assert_eq(s.get_file(STATE_PATH + '.tmp'), null, 'temp state file removed after atomic rename');

			let raw = s.get_file(STATE_PATH);
			assert_true(raw != null, 'state.json exists');
			let parsed = json(raw);
			assert_eq(parsed.version, 1, 'state version');
			assert_eq(parsed.saved_wall, 1000, 'saved_wall recorded');
			assert_eq(length(parsed.active_limits), 1, '1 active limit saved');
			assert_eq(parsed.active_limits[0].expire_wall, 2000, 'expire_wall computed as 1000 + 1000');
			assert_eq(parsed.active_limits[0].remaining_sec, 1000, 'remaining_sec computed as 1000');

			// Reboot at wall=1300 -> remaining_sec = 2000 - 1300 = 700
			let loaded = st.load_state(1300);
			assert_eq(length(loaded.expired_events), 0, 'no expired events');
			assert_eq(length(loaded.valid_rules), 1, '1 valid rule restored');
			assert_eq(loaded.valid_rules[0].ip, '192.168.1.120', 'ip matches');
			assert_eq(loaded.valid_rules[0].remaining_sec, 700, 'STR-01 remaining_sec == 700');
			assert_eq(loaded.valid_rules[0].up_kbps, 1024, 'up_kbps preserved');
			assert_eq(loaded.valid_rules[0].down_kbps, 2048, 'down_kbps preserved');
		}
	},
	{
		name: 'STR-02_ntp_unsynced_clock_rollback_protection',
		fn: function() {
			let s = mock_sys.create();
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, 262144);

			let saved_wall = 1765425000;
			s.set_file(STATE_PATH, sprintf('%J', {
				version: 1,
				saved_wall: saved_wall,
				active_limits: [
					{
						ip: '192.168.1.50',
						mac: '11:22:33:44:55:66',
						mode: 'auto',
						up_kbps: 512,
						down_kbps: 1024,
						expire_wall: saved_wall + 5000,
						remaining_sec: 5000,
						comment: 'ntp test'
					}
				]
			}));

			// Boot before NTP sync: wall clock jumped back to 100
			let loaded = st.load_state(100);
			assert_eq(length(loaded.expired_events), 0, 'not marked expired on clock rollback');
			assert_eq(length(loaded.valid_rules), 1, 'rule restored');
			assert_eq(loaded.valid_rules[0].ip, '192.168.1.50', 'ip matches');
			assert_eq(loaded.valid_rules[0].remaining_sec, 5000, 'STR-02 fallback to remaining_sec=5000');
		}
	},
	{
		name: 'STR-03_expired_during_power_off_cleanup',
		fn: function() {
			let s = mock_sys.create();
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, 262144);

			st.save_state([
				{
					ip: '192.168.1.88',
					mac: 'AA:AA:AA:BB:BB:BB',
					hostname: 'phone-bob',
					mode: 'auto',
					up_kbps: 1024,
					down_kbps: 2048,
					start_mono: 10,
					expire_mono: 1010,
					comment: 'auto'
				}
			], 10, 1000);

			// Boot at wall=2500 (past expire_wall=2000)
			let loaded = st.load_state(2500);
			assert_eq(length(loaded.valid_rules), 0, 'STR-03 expired rule discarded');
			assert_eq(length(loaded.expired_events), 1, 'STR-03 1 expired cleanup event emitted');
			assert_eq(loaded.expired_events[0].type, 'AUTO_RELEASE', 'event type is AUTO_RELEASE');
			assert_eq(loaded.expired_events[0].ip, '192.168.1.88', 'event ip matches');
			assert_eq(loaded.expired_events[0].comment, '重启清理过期规则', 'cleanup comment matches');

			// Also verify the cleanup event was written to events.log
			let q = st.query_logs(10, 0, null, null);
			assert_eq(q.total, 1, 'cleanup event persisted in events.log');
			assert_eq(q.logs[0].type, 'AUTO_RELEASE', 'persisted log type');
			assert_eq(q.logs[0].ip, '192.168.1.88', 'persisted log ip');
		}
	},
	{
		name: 'STR-04_log_rotation_on_size_exceeded',
		fn: function() {
			let s = mock_sys.create();
			let max_bytes = 600;
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, max_bytes);

			// Append 12 events; each JSONL line is ~90-100 bytes, so total > 600 bytes triggers rotation
			for (let i = 1; i <= 12; i++) {
				s.set_wall(1700000000 + i);
				let ok = st.append_event({
					type: 'AUTO_LIMIT',
					ip: sprintf('192.168.1.%d', 100 + i),
					up_kbps: 1024,
					down_kbps: 2048,
					seq: i
				});
				assert_true(ok, sprintf('append_event %d succeeds', i));
			}

			let stat = s.file_stat(LOG_PATH);
			assert_true(stat != null, 'events.log exists');
			assert_true(stat.size > 0 && stat.size <= max_bytes,
				sprintf('STR-04 file size (%d) rotated within max_log_bytes (%d)', stat.size, max_bytes));
			assert_eq(s.get_file(LOG_PATH + '.tmp'), null, 'temp log file cleaned up after rotation');

			let q = st.query_logs(50, 0, null, null);
			assert_true(q.total >= 1 && q.total < 12, 'oldest entries truncated while keeping newest');
			assert_eq(q.logs[0].seq, 12, 'newest entry (seq=12) retained at index 0');
			assert_eq(q.logs[1].seq, 11, 'second newest entry (seq=11) retained at index 1');
			// Ensure wall timestamps are monotonic with newest first
			assert_true(q.logs[0].wall > q.logs[length(q.logs) - 1].wall, 'newest entries kept, oldest dropped');
		}
	},
	{
		name: 'query_logs_reverse_pagination_filter_and_clear',
		fn: function() {
			let s = mock_sys.create();
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, 262144);

			let events = [
				{ type: 'AUTO_LIMIT', ip: '192.168.1.10', wall: 1001, seq: 1 },
				{ type: 'MANUAL_LIMIT', ip: '192.168.1.25', wall: 1002, seq: 2 },
				{ type: 'AUTO_RELEASE', ip: '192.168.1.10', wall: 1003, seq: 3 },
				{ type: 'AUTO_LIMIT', ip: '192.168.2.10', wall: 1004, seq: 4 },
				{ type: 'WHITELIST_RELEASE', ip: '10.0.0.5', wall: 1005, seq: 5 },
				{ type: 'AUTO_LIMIT', ip: '192.168.1.99', wall: 1006, seq: 6 }
			];

			for (let ev in events)
				assert_true(st.append_event(ev), 'append succeeds');

			// 1. Reverse order & pagination
			let p1 = st.query_logs(2, 0, null, null);
			assert_eq(p1.total, 6, 'total 6 logs');
			assert_eq(length(p1.logs), 2, 'page 1 has 2 logs');
			assert_eq(p1.logs[0].seq, 6, 'newest first (seq 6)');
			assert_eq(p1.logs[1].seq, 5, 'second newest (seq 5)');

			let p2 = st.query_logs(2, 2, null, null);
			assert_eq(p2.total, 6, 'total still 6');
			assert_eq(length(p2.logs), 2, 'page 2 has 2 logs');
			assert_eq(p2.logs[0].seq, 4, 'seq 4');
			assert_eq(p2.logs[1].seq, 3, 'seq 3');

			let p_oob = st.query_logs(2, 10, null, null);
			assert_eq(p_oob.total, 6, 'total accurate when offset >= total');
			assert_eq(length(p_oob.logs), 0, 'empty logs when offset >= total');

			// 2. Filter by event type
			let by_type = st.query_logs(10, 0, 'AUTO_LIMIT', null);
			assert_eq(by_type.total, 3, '3 AUTO_LIMIT events');
			assert_eq(by_type.logs[0].seq, 6, 'newest AUTO_LIMIT first');
			assert_eq(by_type.logs[1].seq, 4, 'middle AUTO_LIMIT');
			assert_eq(by_type.logs[2].seq, 1, 'oldest AUTO_LIMIT');

			// 3. Filter by IP substring
			let by_ip_sub = st.query_logs(10, 0, null, '.10');
			assert_eq(by_ip_sub.total, 3, '3 events matching IP substring ".10"');
			assert_eq(by_ip_sub.logs[0].ip, '192.168.2.10', 'newest .10 match');
			assert_eq(by_ip_sub.logs[1].seq, 3, 'second .10 match');
			assert_eq(by_ip_sub.logs[2].seq, 1, 'oldest .10 match');

			// 4. Combined filter_type + filter_ip + pagination
			let combined = st.query_logs(1, 1, 'AUTO_LIMIT', '192.168.1.');
			assert_eq(combined.total, 2, '2 AUTO_LIMIT events in 192.168.1.*');
			assert_eq(length(combined.logs), 1, 'limit=1 returns 1');
			assert_eq(combined.logs[0].seq, 1, 'offset=1 skips seq 6 and returns seq 1');

			// 5. clear_logs
			assert_true(st.clear_logs(), 'clear_logs returns true');
			assert_eq(s.get_file(LOG_PATH + '.tmp'), null, 'temp log file removed after clear');
			let after_clear = st.query_logs(10, 0, null, null);
			assert_eq(after_clear.total, 0, 'total 0 after clear_logs');
			assert_deep_eq(after_clear.logs, [], 'logs empty after clear_logs');
		}
	},
	{
		name: 'edge_cases_missing_corrupt_and_permanent_manual_rule',
		fn: function() {
			let s = mock_sys.create();
			let st = store_mod.create(s, STATE_PATH, LOG_PATH, 262144);

			// Missing files
			assert_deep_eq(st.load_state(1700000000), { valid_rules: [], expired_events: [] }, 'missing state.json safe');
			assert_deep_eq(st.query_logs(10, 0, null, null), { total: 0, limit: 10, offset: 0, logs: [] }, 'missing events.log safe');

			// Corrupt state.json
			s.set_file(STATE_PATH, '{corrupt json!!!');
			assert_deep_eq(st.load_state(1700000000), { valid_rules: [], expired_events: [] }, 'corrupt state.json safe');

			// Permanent manual rule (expire_mono == 0) survives huge wall-clock jump
			assert_true(st.save_state([
				{
					ip: '192.168.1.77',
					mac: 'DE:AD:BE:EF:00:01',
					mode: 'manual',
					up_kbps: 500,
					down_kbps: 1000,
					start_mono: 100,
					expire_mono: 0,
					comment: 'permanent ban'
				}
			], 200, 1700000000), 'save permanent manual rule');

			let res = st.load_state(1999999999);
			assert_eq(length(res.valid_rules), 1, 'permanent manual rule restored');
			assert_eq(length(res.expired_events), 0, 'permanent manual rule never expires');
			assert_eq(res.valid_rules[0].mode, 'manual', 'mode manual');
			assert_eq(res.valid_rules[0].expire_wall, 0, 'expire_wall == 0');
			assert_eq(res.valid_rules[0].remaining_sec, 0, 'remaining_sec == 0');
			assert_eq(res.valid_rules[0].comment, 'permanent ban', 'comment preserved');

			// Empty save_state clears persisted rules
			assert_true(st.save_state([], 300, 1700000100), 'save empty rules');
			let res_empty = st.load_state(1700000200);
			assert_deep_eq(res_empty, { valid_rules: [], expired_events: [] }, 'empty rules persisted');

			// Corrupt lines mixed with valid JSONL lines
			s.set_file(LOG_PATH,
				'{"type":"AUTO_LIMIT","ip":"192.168.1.1","wall":10}\n' +
				'{bad json line\n' +
				'\n' +
				'{"type":"MANUAL_RELEASE","ip":"192.168.1.2","wall":20}\n'
			);
			let q = st.query_logs(10, 0, null, null);
			assert_eq(q.total, 2, 'corrupt JSONL line skipped cleanly');
			assert_eq(q.logs[0].ip, '192.168.1.2', 'newest valid line first');
			assert_eq(q.logs[1].ip, '192.168.1.1', 'oldest valid line second');
		}
	}
];

mock_sys.run_tests('store', tests);
