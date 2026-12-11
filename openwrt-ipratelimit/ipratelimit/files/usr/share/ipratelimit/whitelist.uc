/**
 * whitelist.uc - IP / CIDR / MAC whitelist engine for ipratelimit.
 *
 * Pure computation module: pre-compiles exact IPv4 addresses, CIDR subnets,
 * normalized MAC addresses, and router self IPs for fast exemption checks.
 */

/**
 * Convert an IPv4 dotted-quad string to an unsigned 32-bit integer.
 * Returns null if the input is not a valid IPv4 address.
 */
export function ipv4_to_int(ip_str) {
	if (type(ip_str) != 'string')
		return null;

	let m = match(ip_str, /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
	if (!m)
		return null;

	let octets = [];
	for (let i = 1; i <= 4; i++) {
		if (length(m[i]) > 3)
			return null;
		let val = int(m[i]);
		if (val < 0 || val > 255)
			return null;
		push(octets, val);
	}

	return ((octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]) & 0xffffffff;
};

/**
 * Parse a CIDR string (e.g. "192.168.1.240/28") into { network, mask, prefix }.
 * Returns null if invalid.
 */
export function parse_cidr(cidr_str) {
	if (type(cidr_str) != 'string')
		return null;

	let m = match(cidr_str, /^([^\/]+)\/(\d+)$/);
	if (!m)
		return null;

	let ip_int = ipv4_to_int(m[1]);
	if (ip_int == null)
		return null;

	if (length(m[2]) > 2)
		return null;

	let prefix = int(m[2]);
	if (prefix < 0 || prefix > 32)
		return null;

	let mask = (prefix == 0) ? 0 : ((0xffffffff << (32 - prefix)) & 0xffffffff);
	let network = (ip_int & mask) & 0xffffffff;

	return {
		network: network,
		mask: mask,
		prefix: prefix
	};
};

/**
 * Normalize a MAC address by stripping ':', '-', '.' separators and
 * converting to a 12-character lowercase hex string.
 * Returns null if invalid.
 */
export function normalize_mac(mac_str) {
	if (type(mac_str) != 'string')
		return null;

	let s = trim(mac_str);
	let valid = match(s, /^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$/) ||
		match(s, /^[0-9a-fA-F]{2}(-[0-9a-fA-F]{2}){5}$/) ||
		match(s, /^[0-9a-fA-F]{4}(\.[0-9a-fA-F]{4}){2}$/) ||
		match(s, /^[0-9a-fA-F]{12}$/);
	if (!valid)
		return null;

	return lc(replace(s, /[:.-]/g, ''));
};

/**
 * Create a whitelist engine instance.
 */
export function create() {
	let self_ip_map = {};
	let exact_ip_map = {};
	let cidr_list = [];
	let mac_map = {};

	return {
		/**
		 * Compile whitelist entries and router self IPs into internal lookup structures.
		 * Invalid entries are skipped and reported in the returned warnings array.
		 */
		compile: function(entries, self_ips) {
			self_ip_map = {};
			exact_ip_map = {};
			cidr_list = [];
			mac_map = {};

			let warnings = [];

			if (self_ips != null) {
				if (type(self_ips) != 'array') {
					push(warnings, sprintf('invalid self_ips list: expected array, got %s', type(self_ips)));
				} else {
					for (let ip in self_ips) {
						let s = (type(ip) == 'string') ? trim(ip) : ip;
						let ip_int = ipv4_to_int(s);
						if (ip_int != null) {
							self_ip_map[ip_int] = true;
						} else {
							push(warnings, sprintf('invalid self_ip entry skipped: %J', ip));
						}
					}
				}
			}

			if (entries != null) {
				if (type(entries) != 'array') {
					push(warnings, sprintf('invalid entries list: expected array, got %s', type(entries)));
				} else {
					for (let entry in entries) {
						if (type(entry) != 'string') {
							push(warnings, sprintf('invalid whitelist entry skipped: %J', entry));
							continue;
						}

						let s = trim(entry);
						if (length(s) == 0) {
							push(warnings, 'empty whitelist entry skipped');
							continue;
						}

						if (index(s, '/') >= 0) {
							let cidr = parse_cidr(s);
							if (cidr != null) {
								push(cidr_list, cidr);
							} else {
								push(warnings, sprintf('invalid CIDR whitelist entry skipped: %J', entry));
							}
							continue;
						}

						let ip_int = ipv4_to_int(s);
						if (ip_int != null) {
							exact_ip_map[ip_int] = true;
							continue;
						}

						let norm_mac = normalize_mac(s);
						if (norm_mac != null) {
							mac_map[norm_mac] = true;
							continue;
						}

						push(warnings, sprintf('invalid whitelist entry skipped: %J', entry));
					}
				}
			}

			return warnings;
		},

		/**
		 * Check whether a client (by IP and/or MAC) is exempt by the whitelist.
		 */
		is_exempt: function(ip, mac) {
			if (ip != null) {
				let s_ip = (type(ip) == 'string') ? trim(ip) : ip;
				let ip_int = ipv4_to_int(s_ip);
				if (ip_int != null) {
					if (exists(self_ip_map, ip_int))
						return true;
					if (exists(exact_ip_map, ip_int))
						return true;
					for (let c in cidr_list) {
						if (((ip_int & c.mask) & 0xffffffff) == c.network)
							return true;
					}
				}
			}

			if (mac != null) {
				let norm_mac = normalize_mac(mac);
				if (norm_mac != null && exists(mac_map, norm_mac))
					return true;
			}

			return false;
		}
	};
};
