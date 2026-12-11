import * as mock_sys from './mock_sys.uc';
import * as real_sys_mod from '../ipratelimit/files/usr/share/ipratelimit/sys_adapter.uc';
import * as fs from 'fs';

let assert_eq = mock_sys.assert_eq;
let assert_true = mock_sys.assert_true;
let assert_deep_eq = mock_sys.assert_deep_eq;

let tests = [
	{
		name: 'assertions_pass_and_fail_detection',
		fn: function() {
			assert_eq(1 + 1, 2, 'basic math');
			assert_true(true, 'bool true');
			assert_deep_eq({ a: [1, 2], b: { c: 'x' } }, { b: { c: 'x' }, a: [1, 2] }, 'nested object');

			let threw = false;
			try {
				assert_eq(1, 2, 'should fail');
			} catch (e) {
				threw = true;
			}
			assert_true(threw, 'assert_eq should throw on mismatch');

			threw = false;
			try {
				assert_deep_eq([1, 2], [1, 3], 'should fail');
			} catch (e) {
				threw = true;
			}
			assert_true(threw, 'assert_deep_eq should throw on mismatch');
		}
	},
	{
		name: 'mock_vfs_operations',
		fn: function() {
			let s = mock_sys.create();
			s.set_wall(1700001000);

			assert_eq(s.read_file('/missing'), null, 'missing file returns null');
			assert_eq(s.file_stat('/missing'), null, 'missing stat returns null');

			s.set_file('/tmp/test.txt', 'hello');
			assert_eq(s.get_file('/tmp/test.txt'), 'hello', 'get_file');
			assert_eq(s.read_file('/tmp/test.txt'), 'hello', 'read_file');
			assert_deep_eq(s.file_stat('/tmp/test.txt'), { size: 5, mtime: 1700001000 }, 'stat ascii');

			assert_true(s.write_file('/tmp/utf8.txt', '你好'), 'write_file utf8');
			assert_deep_eq(s.file_stat('/tmp/utf8.txt'), { size: 6, mtime: 1700001000 }, 'stat utf8 byte size');

			assert_true(s.rename('/tmp/test.txt', '/tmp/test2.txt'), 'rename existing');
			assert_eq(s.read_file('/tmp/test.txt'), null, 'old path removed after rename');
			assert_eq(s.read_file('/tmp/test2.txt'), 'hello', 'new path has content');
			assert_eq(s.rename('/tmp/no_such_file', '/tmp/x'), false, 'rename missing returns false');

			s.set_file('/tmp/test2.txt', null);
			assert_eq(s.read_file('/tmp/test2.txt'), null, 'set_file(null) deletes file');
		}
	},
	{
		name: 'mock_virtual_clock',
		fn: function() {
			let s = mock_sys.create();
			s.set_mono(100);
			s.set_wall(1700000000);
			assert_eq(s.now_mono(), 100);
			assert_eq(s.now_wall(), 1700000000);

			s.advance_time(45);
			assert_eq(s.now_mono(), 145);
			assert_eq(s.now_wall(), 1700000045);
		}
	},
	{
		name: 'mock_exec_stubs_and_history',
		fn: function() {
			let s = mock_sys.create();

			// Default unmocked command
			let r0 = s.exec(['echo', 'hi']);
			assert_deep_eq(r0, { code: 0, stdout: '', stderr: '' });

			// String prefix & more specific array prefix
			s.mock_exec('tc', { code: 0, stdout: 'generic tc', stderr: '' });
			s.mock_exec(['tc', 'class', 'replace'], function(cmd) {
				return { code: 0, stdout: 'replaced:' + cmd[3], stderr: '' };
			});

			let r1 = s.exec(['tc', 'qdisc', 'show']);
			assert_eq(r1.stdout, 'generic tc');

			let r2 = s.exec(['tc', 'class', 'replace', 'dev']);
			assert_eq(r2.stdout, 'replaced:dev');

			let hist = s.get_exec_history();
			assert_eq(length(hist), 3);
			assert_deep_eq(hist[2], ['tc', 'class', 'replace', 'dev']);

			s.clear_exec_history();
			assert_eq(length(s.get_exec_history()), 0);
		}
	},
	{
		name: 'mock_uci_ubus_syslog',
		fn: function() {
			let s = mock_sys.create();

			assert_eq(s.uci_get_all('ipratelimit'), null);
			s.mock_uci('ipratelimit', { global: { enabled: '1' } });
			assert_deep_eq(s.uci_get_all('ipratelimit'), { global: { enabled: '1' } });

			assert_eq(s.ubus_call('network.interface.wan', 'status', {}), null);
			s.mock_ubus('network.interface.wan', 'status', { l3_device: 'pppoe-wan' });
			assert_deep_eq(s.ubus_call('network.interface.wan', 'status', {}), { l3_device: 'pppoe-wan' });

			s.mock_ubus('echo', 'ping', function(params) {
				return { pong: params.val };
			});
			assert_deep_eq(s.ubus_call('echo', 'ping', { val: 42 }), { pong: 42 });

			s.set_mono(10);
			s.set_wall(2000);
			s.log_syslog('info', 'started');
			assert_deep_eq(s.get_logs(), [
				{ level: 'info', msg: 'started', mono: 10, wall: 2000 }
			]);
		}
	},
	{
		name: 'real_sys_adapter_smoke_test',
		fn: function() {
			let sys = real_sys_mod.create();
			assert_true(type(sys.now_mono()) == 'int', 'now_mono is int');
			assert_true(type(sys.now_wall()) == 'int', 'now_wall is int');

			let res = sys.exec(['sh', '-c', 'echo out_line; echo err_line >&2; exit 7']);
			assert_eq(res.code, 7, 'exec exit code');
			assert_eq(res.stdout, "out_line\n", 'exec stdout');
			assert_eq(res.stderr, "err_line\n", 'exec stderr');

			let tmpdir = fs.mkdtemp('/tmp/iprl_real_test_XXXXXX');
			let f1 = tmpdir + '/sub/data.txt';
			let f2 = tmpdir + '/sub/data2.txt';

			assert_true(sys.write_file(f1, 'abc123'), 'real write_file with parent mkdir');
			assert_eq(sys.read_file(f1), 'abc123', 'real read_file');
			let st = sys.file_stat(f1);
			assert_true(st != null && st.size == 6 && type(st.mtime) == 'int', 'real file_stat');
			assert_true(sys.rename(f1, f2), 'real rename');
			assert_eq(sys.read_file(f1), null, 'real old path gone');
			assert_eq(sys.read_file(f2), 'abc123', 'real new path ok');

			fs.unlink(f2);
			fs.rmdir(tmpdir + '/sub');
			fs.rmdir(tmpdir);

			// Should not crash on dev machine without uci/ubus
			assert_eq(sys.uci_get_all('ipratelimit'), null, 'uci_get_all safe on dev');
			assert_eq(sys.ubus_call('system', 'info', {}), null, 'ubus_call safe on dev');
		}
	}
];

mock_sys.run_tests('sys_adapter & mock_sys', tests);
