const DHCP_LEASES_PATH = '/tmp/dhcp.leases';

const VALID_NEIGH_STATES = {
	REACHABLE: true,
	STALE: true,
	DELAY: true,
	PERMANENT: true
};

function is_valid_neigh_state(state) {
	if (type(state) == 'array') {
		for (let s in state) {
			if (exists(VALID_NEIGH_STATES, s))
				return true;
		}
		return false;
	}
	if (type(state) == 'string')
		return exists(VALID_NEIGH_STATES, state);
	return false;
}

function parse_dhcp_leases(content, map) {
	if (type(content) != 'string' || length(content) == 0)
		return;

	let lines = split(content, /\r?\n/);
	for (let line in lines) {
		let trimmed = trim(line);
		if (length(trimmed) == 0 || substr(trimmed, 0, 1) == '#')
			continue;

		// Format: <expire> <mac> <ip> <hostname> [client_id]
		let parts = split(trimmed, /\s+/);
		if (length(parts) < 4)
			continue;

		let mac = parts[1];
		let ip = parts[2];
		let hostname = parts[3];

		if (!ip || length(ip) == 0)
			continue;

		let norm_mac = (!mac || mac == '' || mac == '*') ? null : mac;
		let norm_host = (!hostname || hostname == '' || hostname == '*') ? null : hostname;

		map[ip] = {
			mac: norm_mac,
			hostname: norm_host
		};
	}
}

function parse_neighbor_table(stdout, map) {
	if (type(stdout) != 'string' || length(trim(stdout)) == 0)
		return;

	let entries = null;
	try {
		entries = json(stdout);
	} catch (e) {
		return;
	}

	if (type(entries) != 'array')
		return;

	for (let entry in entries) {
		if (type(entry) != 'object')
			continue;

		let ip = entry.dst;
		let mac = entry.lladdr;
		if (type(ip) != 'string' || length(ip) == 0)
			continue;
		if (type(mac) != 'string' || length(mac) == 0)
			continue;
		if (!is_valid_neigh_state(entry.state))
			continue;

		if (!exists(map, ip)) {
			map[ip] = {
				mac: mac,
				hostname: null
			};
		} else if (map[ip].mac == null) {
			map[ip].mac = mac;
		}
	}
}

export function create(sys, lan_ifname) {
	let cache = {};

	return {
		refresh: function() {
			let next_map = {};

			let leases_content = sys.read_file(DHCP_LEASES_PATH);
			parse_dhcp_leases(leases_content, next_map);

			if (type(lan_ifname) == 'string' && length(lan_ifname) > 0) {
				let res = sys.exec(['ip', '-4', '-j', 'neigh', 'show', 'dev', lan_ifname]);
				if (type(res) == 'object' && res.code == 0)
					parse_neighbor_table(res.stdout, next_map);
			}

			cache = next_map;
			return true;
		},

		lookup: function(ip) {
			if (type(ip) != 'string' || !exists(cache, ip))
				return { mac: null, hostname: null };

			return {
				mac: cache[ip].mac,
				hostname: cache[ip].hostname
			};
		}
	};
};
