'use strict';
'require view';
'require form';

return view.extend({
	render: function() {
		var m, s, o;

		m = new form.Map('ip-qos', _('IP 流量配额与限速'),
			_('监控局域网 IP 流量，支持每日/每月配额及超限自动限速。'));

		s = m.section(form.TypedSection, 'global', _('全局设置'));
		s.anonymous = true;

		o = s.option(form.Flag, 'enabled', _('启用'));
		o.rmempty = false;

		o = s.option(form.Value, 'lan_iface', _('LAN 接口'));
		o.default = 'br-lan';

		o = s.option(form.Value, 'wan_iface', _('WAN 接口'));
		o.default = 'eth1';

		o = s.option(form.Value, 'default_limit_kbps', _('默认惩罚速率 (Kbps)'));
		o.datatype = 'uinteger';
		o.default = '512';

		s = m.section(form.GridSection, 'rule', _('IP 限速与配额规则'));
		s.anonymous = true;
		s.addremove = true;

		o = s.option(form.Value, 'ip', _('IP 地址'));
		o.datatype = 'ip4addr';
		o.rmempty = false;

		o = s.option(form.Value, 'max_rate_kbps', _('常规速率上限 (Kbps)'));
		o.datatype = 'uinteger';
		o.default = '0';

		o = s.option(form.Value, 'daily_quota_mb', _('每日配额 (MB)'));
		o.datatype = 'uinteger';
		o.default = '0';

		o = s.option(form.Value, 'monthly_quota_mb', _('每月配额 (MB)'));
		o.datatype = 'uinteger';
		o.default = '0';

		o = s.option(form.Value, 'limit_rate_kbps', _('超限惩罚速率 (Kbps)'));
		o.datatype = 'uinteger';
		o.default = '256';

		return m.render();
	}
});
