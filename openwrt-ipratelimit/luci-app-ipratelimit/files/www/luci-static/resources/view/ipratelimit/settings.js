'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require ui';

var callReload = rpc.declare({
	object: 'ipratelimit',
	method: 'reload'
});

function isValidWhitelistTarget(val) {
	var s = String(val || '').trim();
	if (!s)
		return false;

	var ipv4CidrRe = /^((25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(25[0-5]|2[0-4]\d|[01]?\d\d?)(\/(3[0-2]|[12]?\d))?$/;
	var macRe = /^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$/;
	return ipv4CidrRe.test(s) || macRe.test(s);
}

return view.extend({
	map: null,

	load: function() {
		return uci.load('ipratelimit');
	},

	render: function() {
		var m, s, o;

		m = new form.Map('ipratelimit',
			_('IP Rate Limit - Settings & Whitelist'),
			_('Configure global sampling, auto-trigger thresholds, penalty rates, and exempt whitelist entries.'));
		this.map = m;

		s = m.section(form.NamedSection, 'global', 'global', _('Global Policy'));
		s.anonymous = false;
		s.addremove = false;

		s.tab('general', _('General Settings'));
		s.tab('trigger', _('Auto-Trigger Policy'));
		s.tab('penalty', _('Penalty Policy'));

		/* General Settings */
		o = s.taboption('general', form.Flag, 'enabled', _('Enable IP Rate Limit'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('general', form.Value, 'lan_ifname', _('LAN Interface'),
			_('LAN bridge interface name monitored for client traffic (default: br-lan).'));
		o.default = 'br-lan';
		o.rmempty = false;

		o = s.taboption('general', form.Value, 'wan_ifname', _('WAN Interface (Logical)'),
			_('Logical WAN interface name in UCI/ubus (default: wan).'));
		o.default = 'wan';
		o.rmempty = false;

		o = s.taboption('general', form.Value, 'sample_interval', _('Sampling Interval (seconds)'),
			_('Traffic sampling and state evaluation interval (1–10 seconds, default: 2).'));
		o.datatype = 'range(1, 10)';
		o.default = '2';
		o.rmempty = false;

		/* Auto-Trigger Policy */
		o = s.taboption('trigger', form.Value, 'up_threshold', _('Upload Threshold (Kbps)'),
			_('Trigger threshold for upload rate in Kbps (0 = disable upload monitoring).'));
		o.datatype = 'uinteger';
		o.default = '10240';
		o.rmempty = false;

		o = s.taboption('trigger', form.Value, 'down_threshold', _('Download Threshold (Kbps)'),
			_('Trigger threshold for download rate in Kbps (0 = disable download monitoring).'));
		o.datatype = 'uinteger';
		o.default = '51200';
		o.rmempty = false;

		o = s.taboption('trigger', form.Value, 'detect_duration', _('Continuous Exceed Duration (seconds)'),
			_('Continuous over-threshold duration before auto-limiting (10–86400 seconds, default: 300).'));
		o.datatype = 'range(10, 86400)';
		o.default = '300';
		o.rmempty = false;

		o = s.taboption('trigger', form.Value, 'grace_seconds', _('Grace Tolerance (seconds)'),
			_('Brief drop tolerance window without resetting the detection timer (0–60 seconds, default: 10).'));
		o.datatype = 'range(0, 60)';
		o.default = '10';
		o.rmempty = false;

		/* Penalty Policy */
		o = s.taboption('penalty', form.Value, 'auto_limit_up', _('Penalty Upload Rate (Kbps)'),
			_('Target upload rate limit applied when auto-limit triggers (0 = unlimited).'));
		o.datatype = 'uinteger';
		o.default = '1024';
		o.rmempty = false;

		o = s.taboption('penalty', form.Value, 'auto_limit_down', _('Penalty Download Rate (Kbps)'),
			_('Target download rate limit applied when auto-limit triggers (0 = unlimited).'));
		o.datatype = 'uinteger';
		o.default = '2048';
		o.rmempty = false;

		o = s.taboption('penalty', form.Value, 'penalty_duration', _('Penalty Duration (seconds)'),
			_('Duration of automatic rate limiting in seconds (default: 86400 = 24 hours).'));
		o.datatype = 'uinteger';
		o.default = '86400';
		o.rmempty = false;

		o = s.taboption('penalty', form.Flag, 'limit_both_dirs', _('Limit Both Directions on Single-Direction Trigger'),
			_('When enabled, exceeding either upload or download threshold applies limits to both directions.'));
		o.default = '0';

		o = s.taboption('penalty', form.Flag, 'clear_conntrack', _('Flush Conntrack on Limit'),
			_('Flush existing conntrack entries for limited IPs so flow-offloaded connections fall back to tc queues.'));
		o.default = '1';

		/* Whitelist TableSection */
		s = m.section(form.TableSection, 'whitelist', _('Whitelist (Exempt Devices)'),
			_('Matching IPv4 addresses, CIDR subnets, or MAC addresses are exempt from monitoring and rate limiting.'));
		s.anonymous = true;
		s.addremove = true;
		s.sortable = false;

		o = s.option(form.Value, 'target', _('Target (IP / CIDR / MAC)'));
		o.rmempty = false;
		o.placeholder = '192.168.1.10 / 192.168.1.0/24 / AA:BB:CC:DD:EE:FF';
		o.validate = function(section_id, value) {
			if (!isValidWhitelistTarget(value))
				return _('Enter a valid IPv4 address, CIDR subnet (e.g. 192.168.1.0/24), or MAC address.');
			return true;
		};

		o = s.option(form.Value, 'comment', _('Comment'));
		o.rmempty = true;
		o.placeholder = _('Optional device note');

		return m.render();
	},

	handleSaveApply: function(ev, mode) {
		var self = this;
		var basePromise;

		if (typeof this.super === 'function') {
			basePromise = this.super('handleSaveApply', [ev, mode]);
		} else {
			basePromise = (self.map && typeof self.map.save === 'function'
				? self.map.save()
				: Promise.resolve()
			).then(function() {
				return uci.apply();
			});
		}

		return Promise.resolve(basePromise).then(function() {
			return callReload();
		}).then(function() {
			ui.addNotification(null, E('p', _('Configuration saved and ipratelimit service reloaded.')), 'info');
		}).catch(function(err) {
			ui.addNotification(null, E('p', _('Failed to reload ipratelimit: %s').format(err && err.message ? err.message : err)), 'error');
		});
	}
});
