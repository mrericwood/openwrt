'use strict';
'require view';
'require rpc';
'require poll';

var callStatus = rpc.declare({
	object: 'ip-qos',
	method: 'status',
	expect: {}
});

return view.extend({
	load: function() {
		return callStatus();
	},

	render: function(data) {
		var table = E('table', { 'class': 'table' }, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('IP 地址')),
				E('th', { 'class': 'th' }, _('上传速率 (Kbps)')),
				E('th', { 'class': 'th' }, _('下载速率 (Kbps)')),
				E('th', { 'class': 'th' }, _('今日已用 (MB)')),
				E('th', { 'class': 'th' }, _('本月已用 (MB)')),
				E('th', { 'class': 'th' }, _('状态'))
			])
		]);

		var updateTable = function(stats) {
			var rows = [];
			Object.keys(stats || {}).forEach(function(ip) {
				var s = stats[ip];
				rows.push([
					ip,
					s.up_rate_kbps || 0,
					s.down_rate_kbps || 0,
					((s.daily_bytes || 0) / 1048576).toFixed(2),
					((s.monthly_bytes || 0) / 1048576).toFixed(2),
					s.throttled ? _('限速中') : _('正常')
				]);
			});
			cbi_update_table(table, rows, E('em', _('暂无流量数据')));
		};

		updateTable(data);
		poll.add(function() {
			return callStatus().then(updateTable);
		}, 3);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', _('IP 实时流量监控')),
			table
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
