function deep_equal(a, b) {
	if (type(a) != type(b))
		return false;

	let t = type(a);
	if (t == 'array') {
		if (length(a) != length(b))
			return false;
		for (let i = 0; i < length(a); i++) {
			if (!deep_equal(a[i], b[i]))
				return false;
		}
		return true;
	}

	if (t == 'object') {
		let ka = keys(a);
		let kb = keys(b);
		if (length(ka) != length(kb))
			return false;
		for (let k in ka) {
			if (!exists(b, k) || !deep_equal(a[k], b[k]))
				return false;
		}
		return true;
	}

	return a === b;
}

export function assert_true(cond, msg) {
	if (!cond)
		die(sprintf('assert_true failed%s: expected truthy value, got %J',
			msg ? ' (' + msg + ')' : '', cond));
};

export function assert_eq(actual, expected, msg) {
	if (actual !== expected)
		die(sprintf('assert_eq failed%s: expected %J, got %J',
			msg ? ' (' + msg + ')' : '', expected, actual));
};

export function assert_deep_eq(actual, expected, msg) {
	if (!deep_equal(actual, expected))
		die(sprintf('assert_deep_eq failed%s:\n  expected: %J\n  actual:   %J',
			msg ? ' (' + msg + ')' : '', expected, actual));
};

export function run_tests(suite_name, tests_array, no_exit) {
	let passed = 0;
	let failed = 0;
	let total = length(tests_array);

	printf('=== Suite: %s (%d tests) ===\n', suite_name, total);

	for (let t in tests_array) {
		let name = t.name ?? t[0] ?? 'unnamed';
		let fn = t.fn ?? t[1];
		try {
			fn();
			passed++;
			printf('  [PASS] %s\n', name);
		} catch (e) {
			failed++;
			printf('  [FAIL] %s: %s\n', name, e);
		}
	}

	printf('--- Summary [%s]: %d/%d passed, %d failed ---\n',
		suite_name, passed, total, failed);

	if (failed > 0 && !no_exit)
		exit(1);

	return {
		suite: suite_name,
		total: total,
		passed: passed,
		failed: failed
	};
};

function normalize_exec_result(res) {
	if (type(res) != 'object')
		return { code: 0, stdout: '', stderr: '' };
	return {
		code: res.code ?? 0,
		stdout: res.stdout ?? '',
		stderr: res.stderr ?? ''
	};
}

function match_exec_prefix(pattern, cmd_array, cmd_str) {
	if (type(pattern) == 'array') {
		if (length(cmd_array) < length(pattern))
			return -1;
		for (let i = 0; i < length(pattern); i++) {
			if (sprintf('%s', cmd_array[i]) != sprintf('%s', pattern[i]))
				return -1;
		}
		return length(join(' ', pattern));
	}

	let pstr = sprintf('%s', pattern);
	if (index(cmd_str, pstr) == 0)
		return length(pstr);

	return -1;
}

export function create() {
	let files = {};
	let mono = 0;
	let wall = 1700000000;
	let exec_mocks = [];
	let exec_history = [];
	let uci_data = {};
	let ubus_mocks = {};
	let logs = [];

	return {
		// Virtual filesystem
		set_file: function(path, content) {
			if (content == null) {
				delete files[path];
				return;
			}
			files[path] = {
				content: sprintf('%s', content),
				mtime: wall
			};
		},

		get_file: function(path) {
			return exists(files, path) ? files[path].content : null;
		},

		read_file: function(path) {
			return exists(files, path) ? files[path].content : null;
		},

		write_file: function(path, content) {
			if (!path)
				return false;
			files[path] = {
				content: sprintf('%s', content ?? ''),
				mtime: wall
			};
			return true;
		},

		rename: function(src, dst) {
			if (!src || !dst || !exists(files, src))
				return false;
			files[dst] = {
				content: files[src].content,
				mtime: files[src].mtime
			};
			if (src != dst)
				delete files[src];
			return true;
		},

		file_stat: function(path) {
			if (!exists(files, path))
				return null;
			return {
				size: length(files[path].content),
				mtime: files[path].mtime
			};
		},

		// Virtual clock
		set_mono: function(sec) {
			mono = int(sec);
		},

		set_wall: function(sec) {
			wall = int(sec);
		},

		advance_time: function(sec) {
			let delta = int(sec);
			mono += delta;
			wall += delta;
		},

		now_mono: function() {
			return mono;
		},

		now_wall: function() {
			return wall;
		},

		// Command execution stub & recorder
		mock_exec: function(cmd_prefix_or_array, handler_or_result) {
			push(exec_mocks, {
				pattern: cmd_prefix_or_array,
				handler: handler_or_result
			});
		},

		exec: function(cmd_array) {
			let recorded = [];
			if (type(cmd_array) == 'array') {
				for (let arg in cmd_array)
					push(recorded, sprintf('%s', arg));
			}
			push(exec_history, recorded);

			let cmd_str = join(' ', recorded);
			let best_mock = null;
			let best_score = -1;

			// Pick longest matching prefix; ties broken by most recently registered
			for (let i = 0; i < length(exec_mocks); i++) {
				let m = exec_mocks[i];
				let score = match_exec_prefix(m.pattern, recorded, cmd_str);
				if (score >= 0 && score >= best_score) {
					best_score = score;
					best_mock = m;
				}
			}

			if (!best_mock)
				return { code: 0, stdout: '', stderr: '' };

			if (type(best_mock.handler) == 'function')
				return normalize_exec_result(best_mock.handler(recorded));

			return normalize_exec_result(best_mock.handler);
		},

		get_exec_history: function() {
			return exec_history;
		},

		clear_exec_history: function() {
			exec_history = [];
		},

		// UCI mock
		mock_uci: function(pkg, data) {
			uci_data[pkg] = data;
		},

		uci_get_all: function(pkg) {
			return exists(uci_data, pkg) ? uci_data[pkg] : null;
		},

		// ubus mock
		mock_ubus: function(obj, method, handler_or_result) {
			ubus_mocks[obj + ':' + method] = handler_or_result;
		},

		ubus_call: function(obj, method, params) {
			let key = obj + ':' + method;
			if (!exists(ubus_mocks, key))
				return null;
			let h = ubus_mocks[key];
			if (type(h) == 'function')
				return h(params ?? {}, obj, method);
			return h;
		},

		// syslog recorder
		log_syslog: function(level, msg) {
			push(logs, {
				level: level,
				msg: sprintf('%s', msg ?? ''),
				mono: mono,
				wall: wall
			});
		},

		get_logs: function() {
			return logs;
		}
	};
};
