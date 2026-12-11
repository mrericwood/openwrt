// State persistence (atomic write + NTP jump protection) and JSONL event log rotation.

const DEFAULT_STATE_PATH = '/etc/ipratelimit/state.json';
const DEFAULT_LOG_PATH = '/etc/ipratelimit/events.log';
const DEFAULT_MAX_LOG_BYTES = 262144;
const STATE_VERSION = 1;
const EXPIRED_CLEANUP_COMMENT = '重启清理过期规则';

function safe_log(sys, level, msg) {
	if (sys && type(sys.log_syslog) == 'function')
		sys.log_syslog(level, msg);
}

function resolve_mono(sys, override_mono) {
	if (override_mono != null)
		return int(override_mono);
	if (sys && type(sys.now_mono) == 'function')
		return int(sys.now_mono());
	return 0;
}

function resolve_wall(sys, override_wall) {
	if (override_wall != null)
		return int(override_wall);
	if (sys && type(sys.now_wall) == 'function')
		return int(sys.now_wall());
	return 0;
}

function normalize_mode(r) {
	let raw = r.mode ?? r.limit_mode;
	return (raw == 'manual') ? 'manual' : 'auto';
}

function serialize_rule(r, mono, wall) {
	if (type(r) != 'object' || type(r.ip) != 'string' || length(r.ip) == 0)
		return null;

	let mode = normalize_mode(r);
	let rem = 0;
	let expire_wall = 0;

	let has_expire_mono = (r.expire_mono != null) || (r.limit_expire_mono != null);
	if (has_expire_mono) {
		let em = int(r.expire_mono ?? r.limit_expire_mono);
		if (em <= 0) {
			if (mode != 'manual')
				return null;
			rem = 0;
			expire_wall = 0;
		} else {
			rem = em - mono;
			if (rem <= 0)
				return null;
			expire_wall = wall + rem;
		}
	} else if (r.expire_wall != null) {
		expire_wall = int(r.expire_wall);
		if (expire_wall <= 0) {
			if (mode != 'manual')
				return null;
			rem = 0;
			expire_wall = 0;
		} else {
			rem = (r.remaining_sec != null) ? int(r.remaining_sec) : (expire_wall - wall);
			if (rem <= 0)
				return null;
		}
	} else {
		rem = int(r.remaining_sec ?? 0);
		if (rem <= 0) {
			if (mode != 'manual')
				return null;
			rem = 0;
			expire_wall = 0;
		} else {
			expire_wall = wall + rem;
		}
	}

	let created_wall = wall;
	if (r.created_wall != null) {
		created_wall = int(r.created_wall);
	} else if (r.created_at != null) {
		created_wall = int(r.created_at);
	} else {
		let sm = r.start_mono ?? r.limit_start_mono;
		if (sm != null && int(sm) > 0 && mono >= int(sm))
			created_wall = wall - (mono - int(sm));
	}

	return {
		ip: r.ip,
		mac: r.mac ?? null,
		hostname: r.hostname ?? null,
		mode: mode,
		up_kbps: int(r.up_kbps ?? r.up_limit_kbps ?? 0),
		down_kbps: int(r.down_kbps ?? r.down_limit_kbps ?? 0),
		created_wall: created_wall,
		expire_wall: expire_wall,
		remaining_sec: rem,
		comment: r.comment ?? ''
	};
}

function make_expired_event(r, mode, wall) {
	return {
		type: 'AUTO_RELEASE',
		ip: r.ip,
		mac: r.mac ?? null,
		hostname: r.hostname ?? null,
		mode: mode,
		up_kbps: int(r.up_kbps ?? r.up_limit_kbps ?? 0),
		down_kbps: int(r.down_kbps ?? r.down_limit_kbps ?? 0),
		duration_sec: 0,
		reason: EXPIRED_CLEANUP_COMMENT,
		comment: EXPIRED_CLEANUP_COMMENT,
		wall: wall
	};
}

function rotate_log_content(content, max_bytes) {
	let lines = filter(split(content, /\r?\n/), (l) => length(l) > 0);
	let n = length(lines);
	if (n <= 1)
		return content;

	let keep = int(n * 0.7);
	if (keep < 1)
		keep = 1;
	if (keep >= n)
		keep = n - 1;

	let kept = slice(lines, n - keep);
	let rotated = join('\n', kept) + '\n';

	// Ensure rotated size drops within max_bytes when possible
	while (length(kept) > 1 && length(rotated) > max_bytes) {
		shift(kept);
		rotated = join('\n', kept) + '\n';
	}

	return rotated;
}

export function create(sys, state_path, log_path, max_log_bytes) {
	let spath = (type(state_path) == 'string' && length(state_path) > 0) ? state_path : DEFAULT_STATE_PATH;
	let lpath = (type(log_path) == 'string' && length(log_path) > 0) ? log_path : DEFAULT_LOG_PATH;
	let max_bytes = (max_log_bytes != null && int(max_log_bytes) > 0) ? int(max_log_bytes) : DEFAULT_MAX_LOG_BYTES;

	function append_event(event_obj) {
		if (!sys || type(event_obj) != 'object')
			return false;

		let rec = {};
		for (let k in keys(event_obj))
			rec[k] = event_obj[k];
		if (rec.wall == null)
			rec.wall = resolve_wall(sys, null);

		let line = sprintf('%J\n', rec);
		let existing = sys.read_file(lpath) ?? '';
		if (length(existing) > 0 && substr(existing, length(existing) - 1, 1) != '\n')
			existing += '\n';

		let updated = existing + line;
		if (!sys.write_file(lpath, updated)) {
			safe_log(sys, 'err', 'store: failed to write event log');
			return false;
		}

		let st = sys.file_stat(lpath);
		if (st && st.size > max_bytes) {
			let rotated = rotate_log_content(updated, max_bytes);
			let tmp_log = lpath + '.tmp';
			if (!sys.write_file(tmp_log, rotated) || !sys.rename(tmp_log, lpath)) {
				safe_log(sys, 'err', 'store: failed to rotate event log');
				return false;
			}
		}

		return true;
	}

	return {
		save_state: function(active_rules, now_mono, now_wall) {
			if (!sys)
				return false;

			let mono = resolve_mono(sys, now_mono);
			let wall = resolve_wall(sys, now_wall);
			let serialized = [];

			if (type(active_rules) == 'array') {
				for (let r in active_rules) {
					let entry = serialize_rule(r, mono, wall);
					if (entry != null)
						push(serialized, entry);
				}
			}

			let payload = {
				version: STATE_VERSION,
				saved_wall: wall,
				active_limits: serialized
			};

			let tmp_path = spath + '.tmp';
			let json_str = sprintf('%J\n', payload);
			if (!sys.write_file(tmp_path, json_str)) {
				safe_log(sys, 'err', 'store: failed to write temp state file');
				return false;
			}
			if (!sys.rename(tmp_path, spath)) {
				safe_log(sys, 'err', 'store: failed to rename temp state file');
				return false;
			}

			return true;
		},

		load_state: function(now_wall) {
			if (!sys)
				return { valid_rules: [], expired_events: [] };

			let raw = sys.read_file(spath);
			if (type(raw) != 'string' || length(trim(raw)) == 0)
				return { valid_rules: [], expired_events: [] };

			let data = null;
			try {
				data = json(raw);
			} catch (e) {
				safe_log(sys, 'warn', 'store: corrupt state.json ignored');
				return { valid_rules: [], expired_events: [] };
			}

			if (type(data) != 'object')
				return { valid_rules: [], expired_events: [] };

			let wall = resolve_wall(sys, now_wall);
			let saved_wall = int(data.saved_wall ?? data.saved_at ?? 0);
			let raw_rules = data.active_limits ?? data.rules;
			if (type(raw_rules) != 'array')
				return { valid_rules: [], expired_events: [] };

			let valid_rules = [];
			let expired_events = [];

			for (let r in raw_rules) {
				if (type(r) != 'object' || type(r.ip) != 'string' || length(r.ip) == 0)
					continue;

				let mode = normalize_mode(r);
				let expire_wall = int(r.expire_wall ?? r.expire_at ?? 0);
				let rem_saved = int(r.remaining_sec ?? 0);
				let actual_rem = 0;

				if (expire_wall > 0) {
					if (wall >= saved_wall)
						actual_rem = expire_wall - wall;
					else
						actual_rem = rem_saved;

					if (actual_rem <= 0) {
						let ev = make_expired_event(r, mode, wall);
						push(expired_events, ev);
						append_event(ev);
						continue;
					}
				} else {
					if (mode == 'manual') {
						actual_rem = 0;
					} else if (rem_saved > 0) {
						actual_rem = rem_saved;
					} else {
						let ev = make_expired_event(r, mode, wall);
						push(expired_events, ev);
						append_event(ev);
						continue;
					}
				}

				push(valid_rules, {
					ip: r.ip,
					mac: r.mac ?? null,
					hostname: r.hostname ?? null,
					mode: mode,
					up_kbps: int(r.up_kbps ?? r.up_limit_kbps ?? 0),
					down_kbps: int(r.down_kbps ?? r.down_limit_kbps ?? 0),
					created_wall: int(r.created_wall ?? r.created_at ?? saved_wall),
					expire_wall: expire_wall,
					remaining_sec: actual_rem,
					comment: r.comment ?? ''
				});
			}

			return {
				valid_rules: valid_rules,
				expired_events: expired_events
			};
		},

		append_event: append_event,

		query_logs: function(limit, offset, filter_type, filter_ip) {
			let lim = (limit != null) ? int(limit) : 50;
			if (lim < 0)
				lim = 0;

			let off = (offset != null) ? int(offset) : 0;
			if (off < 0)
				off = 0;

			let ftype = (type(filter_type) == 'string' && length(trim(filter_type)) > 0)
				? trim(filter_type)
				: null;
			let fip = (type(filter_ip) == 'string' && length(trim(filter_ip)) > 0)
				? trim(filter_ip)
				: null;

			if (!sys)
				return { total: 0, limit: lim, offset: off, logs: [] };

			let raw = sys.read_file(lpath);
			if (type(raw) != 'string' || length(raw) == 0)
				return { total: 0, limit: lim, offset: off, logs: [] };

			let lines = split(raw, /\r?\n/);
			let matched = 0;
			let page = [];

			for (let i = length(lines) - 1; i >= 0; i--) {
				let line = trim(lines[i]);
				if (length(line) == 0)
					continue;

				let obj = null;
				try {
					obj = json(line);
				} catch (e) {
					continue;
				}

				if (type(obj) != 'object')
					continue;

				if (ftype != null && obj.type != ftype)
					continue;

				if (fip != null) {
					if (obj.ip == null || index(sprintf('%s', obj.ip), fip) < 0)
						continue;
				}

				if (matched >= off && length(page) < lim)
					push(page, obj);
				matched++;
			}

			return {
				total: matched,
				limit: lim,
				offset: off,
				logs: page
			};
		},

		clear_logs: function() {
			if (!sys)
				return false;

			let tmp_log = lpath + '.tmp';
			if (!sys.write_file(tmp_log, '') || !sys.rename(tmp_log, lpath)) {
				safe_log(sys, 'err', 'store: failed to clear event log');
				return false;
			}
			return true;
		}
	};
};
