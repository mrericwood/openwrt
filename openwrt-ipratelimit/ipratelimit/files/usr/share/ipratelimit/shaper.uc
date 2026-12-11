const ID_MIN = 10;
const ID_MAX = 65530;
const MARK_BASE = 0x10000;

function is_uci_bool(val) {
	let t = type(val);
	if (t == 'bool')
		return val;
	if (t == 'int')
		return val != 0;
	if (t == 'string') {
		let s = lc(trim(val));
		return s == '1' || s == 'true' || s == 'yes' || s == 'on';
	}
	return false;
}

export function create(sys, lan_ifname, wan_ifname, clear_conntrack) {
	let do_clear_conntrack = !!clear_conntrack;
	let next_id = ID_MIN;
	let free_ids = [];
	let ip_to_id = {};
	let ip_dirs = {};

	function alloc_id(ip) {
		if (exists(ip_to_id, ip))
			return ip_to_id[ip];

		let id = null;
		if (length(free_ids) > 0) {
			id = pop(free_ids);
		} else if (next_id <= ID_MAX) {
			id = next_id;
			next_id++;
		}

		if (id == null) {
			sys.log_syslog('err', sprintf('shaper: class/mark ID pool exhausted (%d-%d)', ID_MIN, ID_MAX));
			return null;
		}

		ip_to_id[ip] = id;
		ip_dirs[ip] = { up: false, down: false };
		return id;
	}

	function release_id(ip) {
		if (!exists(ip_to_id, ip))
			return;
		let id = ip_to_id[ip];
		delete ip_to_id[ip];
		delete ip_dirs[ip];
		push(free_ids, id);
	}

	function format_id_hex(id) {
		return sprintf('%x', id);
	}

	function format_mark_hex(id) {
		return sprintf('0x%x', MARK_BASE + id);
	}

	function init_iface_qdisc(ifname) {
		if (!ifname)
			return true;

		// Fault-tolerant cleanup of any existing root qdisc
		sys.exec(['tc', 'qdisc', 'del', 'dev', ifname, 'root']);

		let r1 = sys.exec([
			'tc', 'qdisc', 'add', 'dev', ifname,
			'root', 'handle', '1:', 'htb', 'default', '1', 'r2q', '100'
		]);
		if (r1.code != 0) {
			sys.log_syslog('err', sprintf('shaper: failed to add root qdisc on %s: %s', ifname, r1.stderr));
			return false;
		}

		let r2 = sys.exec([
			'tc', 'class', 'add', 'dev', ifname,
			'parent', '1:', 'classid', '1:1', 'htb',
			'rate', '10000mbit', 'ceil', '10000mbit'
		]);
		if (r2.code != 0) {
			sys.log_syslog('err', sprintf('shaper: failed to add default class on %s: %s', ifname, r2.stderr));
			return false;
		}

		return true;
	}

	function remove_down_rules(id_hex) {
		if (!lan_ifname)
			return;
		sys.exec([
			'tc', 'filter', 'del', 'dev', lan_ifname,
			'parent', '1:0', 'prio', '10', 'handle', '800::' + id_hex, 'u32'
		]);
		sys.exec([
			'tc', 'class', 'del', 'dev', lan_ifname,
			'classid', '1:' + id_hex
		]);
	}

	function remove_up_rules(ip, id_hex, mark_hex) {
		sys.exec([
			'nft', 'delete', 'element', 'inet', 'ipratelimit', 'limit_up_mark',
			sprintf('{ %s }', ip)
		]);
		if (!wan_ifname)
			return;
		sys.exec([
			'tc', 'filter', 'del', 'dev', wan_ifname,
			'parent', '1:0', 'prio', '10', 'handle', mark_hex, 'fw'
		]);
		sys.exec([
			'tc', 'class', 'del', 'dev', wan_ifname,
			'classid', '1:' + id_hex
		]);
	}

	function apply_down_rules(ip, id_hex, down_kbps) {
		if (!lan_ifname)
			return true;

		let rate_str = sprintf('%dkbit', down_kbps);
		let r1 = sys.exec([
			'tc', 'class', 'replace', 'dev', lan_ifname,
			'parent', '1:', 'classid', '1:' + id_hex, 'htb',
			'rate', rate_str, 'ceil', rate_str
		]);
		let r2 = sys.exec([
			'tc', 'qdisc', 'replace', 'dev', lan_ifname,
			'parent', '1:' + id_hex, 'handle', id_hex + ':', 'fq_codel'
		]);
		let r3 = sys.exec([
			'tc', 'filter', 'replace', 'dev', lan_ifname,
			'protocol', 'ip', 'parent', '1:0', 'prio', '10',
			'handle', '800::' + id_hex, 'u32', 'match', 'ip', 'dst', ip + '/32',
			'flowid', '1:' + id_hex
		]);

		return r1.code == 0 && r2.code == 0 && r3.code == 0;
	}

	function apply_up_rules(ip, id_hex, mark_hex, up_kbps) {
		let r0 = sys.exec([
			'nft', 'add', 'element', 'inet', 'ipratelimit', 'limit_up_mark',
			sprintf('{ %s : %s }', ip, mark_hex)
		]);
		if (!wan_ifname)
			return r0.code == 0;

		let rate_str = sprintf('%dkbit', up_kbps);
		let r1 = sys.exec([
			'tc', 'class', 'replace', 'dev', wan_ifname,
			'parent', '1:', 'classid', '1:' + id_hex, 'htb',
			'rate', rate_str, 'ceil', rate_str
		]);
		let r2 = sys.exec([
			'tc', 'qdisc', 'replace', 'dev', wan_ifname,
			'parent', '1:' + id_hex, 'handle', id_hex + ':', 'fq_codel'
		]);
		let r3 = sys.exec([
			'tc', 'filter', 'replace', 'dev', wan_ifname,
			'protocol', 'ip', 'parent', '1:0', 'prio', '10',
			'handle', mark_hex, 'fw', 'flowid', '1:' + id_hex
		]);

		return r0.code == 0 && r1.code == 0 && r2.code == 0 && r3.code == 0;
	}

	function remove_limit(ip) {
		if (!ip || !exists(ip_to_id, ip))
			return false;

		let id = ip_to_id[ip];
		let id_hex = format_id_hex(id);
		let mark_hex = format_mark_hex(id);
		let dirs = ip_dirs[ip];

		if (dirs && dirs.down)
			remove_down_rules(id_hex);
		if (dirs && dirs.up)
			remove_up_rules(ip, id_hex, mark_hex);

		release_id(ip);
		return true;
	}

	return {
		init: function() {
			let ok_lan = init_iface_qdisc(lan_ifname);
			let ok_wan = init_iface_qdisc(wan_ifname);
			return ok_lan && ok_wan;
		},

		teardown: function() {
			if (lan_ifname)
				sys.exec(['tc', 'qdisc', 'del', 'dev', lan_ifname, 'root']);
			if (wan_ifname)
				sys.exec(['tc', 'qdisc', 'del', 'dev', wan_ifname, 'root']);
			sys.exec(['nft', 'flush', 'map', 'inet', 'ipratelimit', 'limit_up_mark']);

			next_id = ID_MIN;
			free_ids = [];
			ip_to_id = {};
			ip_dirs = {};
			return true;
		},

		apply_limit: function(ip, up_kbps, down_kbps) {
			if (!ip || type(ip) != 'string' || length(ip) == 0)
				return false;

			let up = int(up_kbps ?? 0);
			let down = int(down_kbps ?? 0);

			if (up <= 0 && down <= 0) {
				if (exists(ip_to_id, ip))
					remove_limit(ip);
				return true;
			}

			let id = alloc_id(ip);
			if (id == null)
				return false;

			let id_hex = format_id_hex(id);
			let mark_hex = format_mark_hex(id);
			let dirs = ip_dirs[ip];
			let ok = true;

			if (down > 0) {
				if (!apply_down_rules(ip, id_hex, down))
					ok = false;
				dirs.down = true;
			} else if (dirs.down) {
				remove_down_rules(id_hex);
				dirs.down = false;
			}

			if (up > 0) {
				if (!apply_up_rules(ip, id_hex, mark_hex, up))
					ok = false;
				dirs.up = true;
			} else if (dirs.up) {
				remove_up_rules(ip, id_hex, mark_hex);
				dirs.up = false;
			}

			if (do_clear_conntrack) {
				sys.exec(['conntrack', '-D', '-s', ip]);
				sys.exec(['conntrack', '-D', '-d', ip]);
			}

			return ok;
		},

		remove_limit: remove_limit,

		check_flow_offloading: function() {
			let sw_offload = false;
			let hw_offload = false;

			let fw = sys.uci_get_all('firewall');
			if (type(fw) == 'object') {
				for (let k in keys(fw)) {
					let sec = fw[k];
					if (type(sec) != 'object')
						continue;
					if (sec['.type'] == 'defaults' || k == 'defaults') {
						if (is_uci_bool(sec.flow_offloading))
							sw_offload = true;
						if (is_uci_bool(sec.flow_offloading_hw))
							hw_offload = true;
					}
				}
			}

			return {
				sw_offload: sw_offload,
				hw_offload: hw_offload
			};
		}
	};
};
