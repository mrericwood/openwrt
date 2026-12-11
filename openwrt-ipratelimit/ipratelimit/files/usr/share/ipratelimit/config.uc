// UCI configuration parser and dynamic interface discovery module.

const DEFAULTS = {
	enabled: true,
	lan_ifname: 'br-lan',
	wan_logical: 'wan',
	sample_interval: 2,
	detect_duration: 300,
	grace_seconds: 10,
	up_threshold_kbps: 10240,
	down_threshold_kbps: 51200,
	auto_limit_up_kbps: 1024,
	auto_limit_down_kbps: 2048,
	penalty_duration: 86400,
	limit_both_dirs: false,
	clear_conntrack: true
};

const INT_RULES = [
	{
		key: 'sample_interval',
		uci_keys: ['sample_interval'],
		def: DEFAULTS.sample_interval,
		min: 1,
		max: 10
	},
	{
		key: 'detect_duration',
		uci_keys: ['detect_duration'],
		def: DEFAULTS.detect_duration,
		min: 10,
		max: 86400
	},
	{
		key: 'grace_seconds',
		uci_keys: ['grace_seconds'],
		def: DEFAULTS.grace_seconds,
		min: 0,
		max: 60
	},
	{
		key: 'up_threshold_kbps',
		uci_keys: ['up_threshold', 'up_threshold_kbps'],
		def: DEFAULTS.up_threshold_kbps,
		min: 0,
		max: null
	},
	{
		key: 'down_threshold_kbps',
		uci_keys: ['down_threshold', 'down_threshold_kbps'],
		def: DEFAULTS.down_threshold_kbps,
		min: 0,
		max: null
	},
	{
		key: 'auto_limit_up_kbps',
		uci_keys: ['auto_limit_up', 'auto_limit_up_kbps'],
		def: DEFAULTS.auto_limit_up_kbps,
		min: 0,
		max: null
	},
	{
		key: 'auto_limit_down_kbps',
		uci_keys: ['auto_limit_down', 'auto_limit_down_kbps'],
		def: DEFAULTS.auto_limit_down_kbps,
		min: 0,
		max: null
	},
	{
		key: 'penalty_duration',
		uci_keys: ['penalty_duration'],
		def: DEFAULTS.penalty_duration,
		min: 0,
		max: null
	}
];

function parse_bool(raw, def, field, errors) {
	if (raw == null)
		return def;
	if (type(raw) == 'bool')
		return raw;
	if (type(raw) == 'int')
		return raw != 0;

	let s = lc(trim(sprintf('%s', raw)));
	if (s == '')
		return def;
	if (s == '1' || s == 'true' || s == 'yes' || s == 'on')
		return true;
	if (s == '0' || s == 'false' || s == 'no' || s == 'off')
		return false;

	push(errors, sprintf("invalid boolean for '%s': %J", field, raw));
	return def;
}

function parse_int_strict(raw) {
	if (type(raw) == 'int')
		return raw;
	if (type(raw) != 'string')
		return null;
	let s = trim(raw);
	if (!match(s, /^-?[0-9]+$/))
		return null;
	return int(s);
}

function parse_int_field(sec, rule, errors) {
	let raw = null;
	let used_key = rule.uci_keys[0];
	for (let k in rule.uci_keys) {
		if (exists(sec, k) && sec[k] != null && trim(sprintf('%s', sec[k])) != '') {
			raw = sec[k];
			used_key = k;
			break;
		}
	}

	if (raw == null)
		return rule.def;

	let val = parse_int_strict(raw);
	if (val == null) {
		push(errors, sprintf("invalid integer for '%s': %J", used_key, raw));
		return rule.def;
	}

	if (rule.min != null && val < rule.min) {
		push(errors, sprintf("'%s' (%d) below minimum %d, clamped to %d",
			used_key, val, rule.min, rule.min));
		return rule.min;
	}

	if (rule.max != null && val > rule.max) {
		push(errors, sprintf("'%s' (%d) above maximum %d, clamped to %d",
			used_key, val, rule.max, rule.max));
		return rule.max;
	}

	return val;
}

function parse_nonempty_str(raw, def) {
	if (raw == null)
		return def;
	let s = trim(sprintf('%s', raw));
	return s != '' ? s : def;
}

function first_option(sec, keys_list) {
	for (let k in keys_list) {
		if (exists(sec, k) && sec[k] != null)
			return sec[k];
	}
	return null;
}

function parse_manual_rule(sec, sec_name, errors) {
	let ip = parse_nonempty_str(sec.ip, '');
	if (ip == '') {
		push(errors, sprintf("manual_rule '%s' missing required 'ip'", sec_name));
		return null;
	}

	let up_raw = first_option(sec, ['up_limit', 'up_kbps']);
	let down_raw = first_option(sec, ['down_limit', 'down_kbps']);
	let exp_raw = sec.expire_at;

	let up_kbps = 0;
	if (up_raw != null && trim(sprintf('%s', up_raw)) != '') {
		let v = parse_int_strict(up_raw);
		if (v == null || v < 0) {
			push(errors, sprintf("manual_rule '%s' invalid up_limit: %J", sec_name, up_raw));
			up_kbps = 0;
		} else {
			up_kbps = v;
		}
	}

	let down_kbps = 0;
	if (down_raw != null && trim(sprintf('%s', down_raw)) != '') {
		let v = parse_int_strict(down_raw);
		if (v == null || v < 0) {
			push(errors, sprintf("manual_rule '%s' invalid down_limit: %J", sec_name, down_raw));
			down_kbps = 0;
		} else {
			down_kbps = v;
		}
	}

	let expire_at = 0;
	if (exp_raw != null && trim(sprintf('%s', exp_raw)) != '') {
		let v = parse_int_strict(exp_raw);
		if (v == null || v < 0) {
			push(errors, sprintf("manual_rule '%s' invalid expire_at: %J", sec_name, exp_raw));
			expire_at = 0;
		} else {
			expire_at = v;
		}
	}

	return {
		ip: ip,
		up_kbps: up_kbps,
		down_kbps: down_kbps,
		expire_at: expire_at,
		comment: sec.comment != null ? sprintf('%s', sec.comment) : ''
	};
}

/**
 * Create a config module instance bound to the given sys_adapter.
 */
export function create(sys) {
	function resolve_wan_ifname(logical_wan) {
		let fallback = parse_nonempty_str(logical_wan, DEFAULTS.wan_logical);
		let res = sys.ubus_call('network.interface.' + fallback, 'status', {});
		if (type(res) == 'object' && type(res.l3_device) == 'string') {
			let dev = trim(res.l3_device);
			if (dev != '')
				return dev;
		}
		return fallback;
	}

	function resolve_lan_ips(lan_ifname) {
		let ifname = parse_nonempty_str(lan_ifname, '');
		if (ifname == '')
			return [];

		let res = sys.exec(['ip', '-4', '-j', 'addr', 'show', 'dev', ifname]);
		if (type(res) != 'object' || res.code != 0 || type(res.stdout) != 'string' || trim(res.stdout) == '')
			return [];

		let parsed = null;
		try {
			parsed = json(res.stdout);
		} catch (e) {
			return [];
		}

		if (type(parsed) != 'array')
			return [];

		let ips = [];
		let seen = {};
		for (let iface in parsed) {
			if (type(iface) != 'object' || type(iface.addr_info) != 'array')
				continue;
			for (let addr in iface.addr_info) {
				if (type(addr) != 'object')
					continue;
				if (addr.family != null && addr.family != 'inet')
					continue;
				if (type(addr.local) == 'string') {
					let ip = trim(addr.local);
					if (ip != '' && !exists(seen, ip)) {
						seen[ip] = true;
						push(ips, ip);
					}
				}
			}
		}

		return ips;
	}

	function load() {
		let errors = [];
		let uci_all = sys.uci_get_all('ipratelimit');

		let global_sec = {};
		let whitelist = [];
		let manual_rules = [];

		if (type(uci_all) != 'object') {
			push(errors, "missing or unreadable uci config 'ipratelimit'");
		} else {
			// Sort keys so anonymous section order is deterministic
			let sec_names = sort(keys(uci_all));
			let found_global = false;
			for (let k in sec_names) {
				let sec = uci_all[k];
				if (type(sec) != 'object')
					continue;

				let stype = sec['.type'] ?? (k == 'global' ? 'global' : '');
				if (stype == 'global' && !found_global) {
					global_sec = sec;
					found_global = true;
				} else if (stype == 'whitelist') {
					let target = parse_nonempty_str(sec.target, '');
					if (target == '') {
						push(errors, sprintf("whitelist '%s' missing required 'target'", k));
					} else {
						push(whitelist, {
							target: target,
							comment: sec.comment != null ? sprintf('%s', sec.comment) : ''
						});
					}
				} else if (stype == 'manual_rule') {
					let mr = parse_manual_rule(sec, k, errors);
					if (mr != null)
						push(manual_rules, mr);
				}
			}
		}

		let lan_ifname = parse_nonempty_str(global_sec.lan_ifname, DEFAULTS.lan_ifname);
		let wan_logical = parse_nonempty_str(
			first_option(global_sec, ['wan_ifname', 'wan_logical']),
			DEFAULTS.wan_logical
		);

		let cfg = {
			enabled: parse_bool(global_sec.enabled, DEFAULTS.enabled, 'enabled', errors),
			lan_ifname: lan_ifname,
			wan_logical: wan_logical,
			wan_ifname: resolve_wan_ifname(wan_logical),
			lan_self_ips: resolve_lan_ips(lan_ifname),
			limit_both_dirs: parse_bool(global_sec.limit_both_dirs, DEFAULTS.limit_both_dirs, 'limit_both_dirs', errors),
			clear_conntrack: parse_bool(global_sec.clear_conntrack, DEFAULTS.clear_conntrack, 'clear_conntrack', errors),
			whitelist: whitelist,
			manual_rules: manual_rules
		};

		for (let rule in INT_RULES)
			cfg[rule.key] = parse_int_field(global_sec, rule, errors);

		return {
			ok: length(errors) == 0,
			config: cfg,
			errors: errors
		};
	}

	return {
		load: load,
		resolve_wan_ifname: resolve_wan_ifname,
		resolve_lan_ips: resolve_lan_ips
	};
};
