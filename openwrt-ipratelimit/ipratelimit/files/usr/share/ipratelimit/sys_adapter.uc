import * as fs from 'fs';

function shell_quote(arg) {
	let s = sprintf('%s', arg);
	return "'" + replace(s, "'", "'\\''") + "'";
}

function ensure_dir(dir) {
	if (!dir || dir == '.' || dir == '/')
		return true;

	let st = fs.stat(dir);
	if (st)
		return st.type == 'directory';

	let parent = fs.dirname(dir);
	if (parent && parent != dir) {
		if (!ensure_dir(parent))
			return false;
	}

	return !!fs.mkdir(dir);
}

function safe_require(name) {
	try {
		return require(name);
	} catch (e) {
		return null;
	}
}

export function create() {
	let ubus_conn = null;
	let syslog_opened = false;

	function get_ubus() {
		if (ubus_conn)
			return ubus_conn;
		let ubus_mod = safe_require('ubus');
		if (!ubus_mod)
			return null;
		try {
			ubus_conn = ubus_mod.connect();
		} catch (e) {
			ubus_conn = null;
		}
		return ubus_conn;
	}

	function resolve_syslog_level(log_mod, level) {
		if (type(level) == 'int')
			return level;

		let map = {
			emerg: log_mod.LOG_EMERG,
			emergency: log_mod.LOG_EMERG,
			alert: log_mod.LOG_ALERT,
			crit: log_mod.LOG_CRIT,
			critical: log_mod.LOG_CRIT,
			err: log_mod.LOG_ERR,
			error: log_mod.LOG_ERR,
			warn: log_mod.LOG_WARNING,
			warning: log_mod.LOG_WARNING,
			notice: log_mod.LOG_NOTICE,
			info: log_mod.LOG_INFO,
			debug: log_mod.LOG_DEBUG
		};

		let key = lc(sprintf('%s', level ?? 'info'));
		return exists(map, key) ? map[key] : log_mod.LOG_INFO;
	}

	return {
		exec: function(cmd_array) {
			if (type(cmd_array) != 'array' || length(cmd_array) == 0)
				return { code: -1, stdout: '', stderr: 'invalid command array' };

			let quoted = map(cmd_array, shell_quote);
			let cmd_str = join(' ', quoted);

			let tmpdir = (type(fs.mkdtemp) == 'function') ? fs.mkdtemp('/tmp/iprl_exec_XXXXXX') : null;
			if (!tmpdir) {
				let p = fs.popen(cmd_str, 'r');
				if (!p)
					return { code: -1, stdout: '', stderr: 'popen failed' };
				let out = p.read('all') ?? '';
				let rc = p.close();
				return { code: type(rc) == 'int' ? rc : -1, stdout: out, stderr: '' };
			}

			let err_path = tmpdir + '/err';
			let p = fs.popen(cmd_str + ' 2>' + shell_quote(err_path), 'r');
			if (!p) {
				fs.unlink(err_path);
				fs.rmdir(tmpdir);
				return { code: -1, stdout: '', stderr: 'popen failed' };
			}

			let out = p.read('all') ?? '';
			let rc = p.close();
			let err = fs.readfile(err_path) ?? '';

			fs.unlink(err_path);
			fs.rmdir(tmpdir);

			return {
				code: type(rc) == 'int' ? rc : -1,
				stdout: out,
				stderr: err
			};
		},

		read_file: function(path) {
			if (!path)
				return null;
			return fs.readfile(path);
		},

		write_file: function(path, content) {
			if (!path)
				return false;
			let dir = fs.dirname(path);
			if (dir && !ensure_dir(dir))
				return false;
			return fs.writefile(path, content ?? '') != null;
		},

		rename: function(src, dst) {
			if (!src || !dst)
				return false;
			let dir = fs.dirname(dst);
			if (dir && !ensure_dir(dir))
				return false;
			return !!fs.rename(src, dst);
		},

		file_stat: function(path) {
			if (!path)
				return null;
			let st = fs.stat(path);
			if (!st)
				return null;
			return {
				size: st.size,
				mtime: st.mtime
			};
		},

		now_mono: function() {
			return clock(true)[0];
		},

		now_wall: function() {
			return time();
		},

		uci_get_all: function(pkg) {
			let uci_mod = safe_require('uci');
			if (!uci_mod)
				return null;
			try {
				let cursor = uci_mod.cursor();
				if (!cursor)
					return null;
				return cursor.get_all(pkg);
			} catch (e) {
				return null;
			}
		},

		ubus_call: function(obj, method, params) {
			let conn = get_ubus();
			if (!conn)
				return null;
			try {
				return conn.call(obj, method, params ?? {});
			} catch (e) {
				ubus_conn = null;
				return null;
			}
		},

		log_syslog: function(level, msg) {
			let log_mod = safe_require('log');
			if (!log_mod)
				return;
			try {
				if (!syslog_opened) {
					log_mod.openlog('ipratelimit', log_mod.LOG_PID, log_mod.LOG_DAEMON);
					syslog_opened = true;
				}
				let pri = resolve_syslog_level(log_mod, level);
				log_mod.syslog(pri, sprintf('%s', msg ?? ''));
			} catch (e) {
				// Ignore syslog errors
			}
		}
	};
};
