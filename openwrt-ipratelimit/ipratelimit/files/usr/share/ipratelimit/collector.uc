const TABLE_FAMILY = 'inet';
const TABLE_NAME = 'ipratelimit';
const SET_UP = 'acct_up';
const SET_DOWN = 'acct_down';
const MAP_UP_MARK = 'limit_up_mark';

function sanitize_ifname(name, fallback) {
	let s = sprintf('%s', name ?? '');
	s = replace(s, /["\\\r\n]/g, '');
	if (length(s) == 0)
		return fallback;
	return s;
}

function build_nft_script(lan_ifname, wan_ifname) {
	let lan = sanitize_ifname(lan_ifname, 'br-lan');
	let wan = sanitize_ifname(wan_ifname, 'wan');

	return sprintf(
		"table %s %s {\n" +
		"    set %s {\n" +
		"        type ipv4_addr\n" +
		"        flags dynamic, timeout\n" +
		"        timeout 5m\n" +
		"    }\n" +
		"    set %s {\n" +
		"        type ipv4_addr\n" +
		"        flags dynamic, timeout\n" +
		"        timeout 5m\n" +
		"    }\n" +
		"    map %s {\n" +
		"        type ipv4_addr : mark\n" +
		"    }\n" +
		"    chain forward {\n" +
		"        type filter hook forward priority filter - 5; policy accept;\n" +
		"        iifname \"%s\" oifname \"%s\" update @%s { ip saddr counter }\n" +
		"        iifname \"%s\" oifname \"%s\" meta mark set ip saddr map @%s\n" +
		"        iifname \"%s\" oifname \"%s\" update @%s { ip daddr counter }\n" +
		"    }\n" +
		"}\n",
		TABLE_FAMILY, TABLE_NAME,
		SET_UP,
		SET_DOWN,
		MAP_UP_MARK,
		lan, wan, SET_UP,
		lan, wan, MAP_UP_MARK,
		wan, lan, SET_DOWN
	);
}

function extract_elem_ip_bytes(entry) {
	if (type(entry) != 'object')
		return null;

	let item = exists(entry, 'elem') && type(entry.elem) == 'object'
		? entry.elem
		: entry;

	if (!exists(item, 'val') || type(item.val) != 'string')
		return null;

	let bytes = 0;
	if (exists(item, 'counter') && type(item.counter) == 'object' && exists(item.counter, 'bytes')) {
		let raw = item.counter.bytes;
		if (type(raw) == 'int' || type(raw) == 'double')
			bytes = int(raw);
		else if (type(raw) == 'string')
			bytes = int(raw) ?? 0;
	} else if (exists(item, 'bytes')) {
		let raw = item.bytes;
		if (type(raw) == 'int' || type(raw) == 'double')
			bytes = int(raw);
		else if (type(raw) == 'string')
			bytes = int(raw) ?? 0;
	}

	if (bytes < 0)
		bytes = 0;

	return {
		ip: item.val,
		bytes: bytes
	};
}

function parse_nft_table_json(stdout) {
	if (type(stdout) != 'string' || length(stdout) == 0)
		return null;

	let parsed = null;
	try {
		parsed = json(stdout);
	} catch (e) {
		return null;
	}

	if (type(parsed) != 'object' || !exists(parsed, 'nftables') || type(parsed.nftables) != 'array')
		return null;

	let up_map = {};
	let down_map = {};

	for (let obj in parsed.nftables) {
		if (type(obj) != 'object' || !exists(obj, 'set') || type(obj.set) != 'object')
			continue;

		let s = obj.set;
		if (s.table != TABLE_NAME)
			continue;

		let target = null;
		if (s.name == SET_UP)
			target = up_map;
		else if (s.name == SET_DOWN)
			target = down_map;
		else
			continue;

		if (!exists(s, 'elem') || type(s.elem) != 'array')
			continue;

		for (let entry in s.elem) {
			let kv = extract_elem_ip_bytes(entry);
			if (kv)
				target[kv.ip] = kv.bytes;
		}
	}

	return {
		up: up_map,
		down: down_map
	};
}

function calc_kbps(curr_bytes, prev_bytes, dt) {
	if (prev_bytes == null || dt <= 0)
		return 0;
	if (curr_bytes < prev_bytes)
		return 0;
	let delta = curr_bytes - prev_bytes;
	if (delta == 0)
		return 0;
	return (delta * 8.0) / dt / 1024.0;
}

export function create(sys, lan_ifname, wan_ifname) {
	let prev_mono = null;
	let prev_bytes = {};

	function destroy_table() {
		prev_mono = null;
		prev_bytes = {};
		sys.exec(['nft', 'delete', 'table', TABLE_FAMILY, TABLE_NAME]);
		return true;
	}

	function init_table() {
		destroy_table();

		let script = build_nft_script(lan_ifname, wan_ifname);
		let res = sys.exec([
			'sh', '-c',
			"nft -f - <<'EOF'\n" + script + "EOF"
		]);

		if (!res || res.code != 0) {
			if (sys && sys.log_syslog) {
				sys.log_syslog('err', sprintf(
					'collector: failed to init nft table %s %s: %s',
					TABLE_FAMILY, TABLE_NAME, res ? res.stderr : 'exec failed'
				));
			}
			return false;
		}

		return true;
	}

	function sample() {
		let res = sys.exec(['nft', '-j', 'list', 'table', TABLE_FAMILY, TABLE_NAME]);
		if (!res || res.code != 0)
			return {};

		let parsed = parse_nft_table_json(res.stdout);
		if (!parsed) {
			if (sys && sys.log_syslog)
				sys.log_syslog('warning', 'collector: failed to parse nft -j output');
			return {};
		}

		let now = sys.now_mono();
		let dt = (prev_mono != null) ? (now - prev_mono) : 0;

		let ips = {};
		for (let ip in keys(parsed.up))
			ips[ip] = true;
		for (let ip in keys(parsed.down))
			ips[ip] = true;

		let result = {};
		let next_prev = {};

		for (let ip in keys(ips)) {
			let up_bytes = parsed.up[ip] ?? 0;
			let down_bytes = parsed.down[ip] ?? 0;

			let prev_ip = exists(prev_bytes, ip) ? prev_bytes[ip] : null;
			let up_kbps = prev_ip ? calc_kbps(up_bytes, prev_ip.up, dt) : 0;
			let down_kbps = prev_ip ? calc_kbps(down_bytes, prev_ip.down, dt) : 0;

			result[ip] = {
				up_kbps: up_kbps,
				down_kbps: down_kbps,
				up_bytes: up_bytes,
				down_bytes: down_bytes
			};

			next_prev[ip] = {
				up: up_bytes,
				down: down_bytes
			};
		}

		prev_mono = now;
		prev_bytes = next_prev;

		return result;
	}

	return {
		init_table: init_table,
		destroy_table: destroy_table,
		sample: sample
	};
};
