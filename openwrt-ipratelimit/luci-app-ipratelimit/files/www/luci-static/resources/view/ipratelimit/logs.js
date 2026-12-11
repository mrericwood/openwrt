'use strict';
'require view';
'require rpc';
'require ui';

var callGetLogs = rpc.declare({
	object: 'ipratelimit',
	method: 'get_logs',
	params: [ 'limit', 'offset', 'type', 'ip' ],
	expect: { '': {} }
});

var callClearLogs = rpc.declare({
	object: 'ipratelimit',
	method: 'clear_logs'
});

var PAGE_SIZE = 20;

var EVENT_LABELS = {
	'AUTO_LIMIT': 'Auto Limit',
	'AUTO_RELEASE': 'Auto Release',
	'MANUAL_LIMIT': 'Manual Limit',
	'MANUAL_RELEASE': 'Manual Release',
	'WHITELIST_RELEASE': 'Whitelist Release'
};

function formatTimestamp(epochSec) {
	var ts = Number(epochSec) || 0;
	if (ts <= 0)
		return '-';

	var d = new Date(ts * 1000);
	var pad = function(n) { return String(n).padStart(2, '0'); };
	return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' +
		pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
}

function formatDurationShort(sec) {
	var total = Math.floor(Number(sec) || 0);
	if (total <= 0)
		return _('Permanent');
	if (total % 86400 === 0)
		return (total / 86400) + 'd';
	if (total % 3600 === 0)
		return (total / 3600) + 'h';
	if (total % 60 === 0)
		return (total / 60) + 'm';
	return total + 's';
}

function formatEventDetails(entry) {
	var t = entry.type || '';
	if (t === 'AUTO_RELEASE' || t === 'MANUAL_RELEASE' || t === 'WHITELIST_RELEASE') {
		return entry.mode ? (_('Previous mode: %s').format(entry.mode)) : '-';
	}

	var up = Number(entry.up_kbps) || 0;
	var down = Number(entry.down_kbps) || 0;
	var upStr = up > 0 ? (up + ' Kbps') : _('Unlimited');
	var downStr = down > 0 ? (down + ' Kbps') : _('Unlimited');
	var durStr = (t === 'MANUAL_LIMIT' || t === 'AUTO_LIMIT')
		? (' (' + formatDurationShort(entry.duration_sec) + ')')
		: '';
	return '↑ ' + upStr + ' / ↓ ' + downStr + durStr;
}

function renderEventBadge(evType) {
	var label = EVENT_LABELS[evType] ? _(EVENT_LABELS[evType]) : (evType || '-');
	var color = '#6c757d';
	if (evType === 'AUTO_LIMIT') color = '#fd7e14';
	else if (evType === 'MANUAL_LIMIT') color = '#dc3545';
	else if (evType === 'AUTO_RELEASE' || evType === 'MANUAL_RELEASE' || evType === 'WHITELIST_RELEASE') color = '#28a745';

	return E('span', {
		'class': 'label',
		'style': 'background:' + color + ';color:#fff;padding:2px 6px;border-radius:3px;'
	}, label);
}

return view.extend({
	_limit: PAGE_SIZE,
	_offset: 0,
	_total: 0,
	_filterType: '',
	_filterIp: '',
	_tbodyEl: null,
	_pageInfoEl: null,
	_prevBtnEl: null,
	_nextBtnEl: null,
	_typeSelectEl: null,
	_ipInputEl: null,

	load: function() {
		return callGetLogs(this._limit, this._offset, this._filterType, this._filterIp).catch(function() {
			return { total: 0, limit: PAGE_SIZE, offset: 0, logs: [] };
		});
	},

	fetchLogs: function() {
		var self = this;
		return callGetLogs(this._limit, this._offset, this._filterType, this._filterIp).then(function(data) {
			self.updateTable(data || {});
		}).catch(function(err) {
			ui.addNotification(null, E('p', _('Failed to load logs: %s').format(err && err.message ? err.message : err)), 'error');
		});
	},

	confirmClearLogs: function() {
		var self = this;
		ui.showModal(_('Confirm Clear Logs'), [
			E('p', {}, _('Are you sure you want to clear all historical rate-limit event logs? This action cannot be undone.')),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'cbi-button',
					'click': function() {
						ui.hideModal();
					}
				}, _('Cancel')),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-negative',
					'id': 'confirm-clear-logs-btn',
					'click': function() {
						callClearLogs().then(function() {
							ui.hideModal();
							self._offset = 0;
							ui.addNotification(null, E('p', _('History logs cleared.')), 'info');
							return self.fetchLogs();
						}).catch(function(err) {
							ui.hideModal();
							ui.addNotification(null, E('p', _('Failed to clear logs: %s').format(err && err.message ? err.message : err)), 'error');
						});
					}
				}, _('Clear Logs'))
			])
		]);
	},

	updateTable: function(data) {
		var logs = Array.isArray(data.logs) ? data.logs : [];
		var total = Number(data.total) || 0;
		var offset = Number(data.offset);
		if (!isNaN(offset) && offset >= 0)
			this._offset = offset;
		this._total = total;

		if (this._tbodyEl) {
			while (this._tbodyEl.firstChild)
				this._tbodyEl.removeChild(this._tbodyEl.firstChild);

			if (logs.length === 0) {
				this._tbodyEl.appendChild(E('tr', { 'class': 'tr placeholder' }, [
					E('td', { 'class': 'td', 'colspan': '6', 'style': 'text-align:center;' }, _('No matching event logs found.'))
				]));
			} else {
				for (var i = 0; i < logs.length; i++) {
					var entry = logs[i] || {};
					var hostText = entry.hostname ? entry.hostname : '-';
					var macText = entry.mac ? entry.mac : '-';
					var reasonText = entry.comment || entry.reason || '-';

					this._tbodyEl.appendChild(E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td' }, formatTimestamp(entry.wall || entry.timestamp)),
						E('td', { 'class': 'td' }, entry.ip || '-'),
						E('td', { 'class': 'td' }, [
							E('div', { 'style': 'font-weight:500;' }, hostText),
							E('div', { 'style': 'font-size:11px;color:#666;' }, macText)
						]),
						E('td', { 'class': 'td' }, [ renderEventBadge(entry.type) ]),
						E('td', { 'class': 'td' }, formatEventDetails(entry)),
						E('td', { 'class': 'td' }, reasonText)
					]));
				}
			}
		}

		var totalPages = Math.max(1, Math.ceil(total / this._limit));
		var currentPage = Math.floor(this._offset / this._limit) + 1;
		var startItem = total === 0 ? 0 : (this._offset + 1);
		var endItem = Math.min(total, this._offset + logs.length);

		if (this._pageInfoEl) {
			this._pageInfoEl.textContent = _('Showing %d–%d of %d (Page %d / %d)').format(
				startItem, endItem, total, currentPage, totalPages
			);
		}

		if (this._prevBtnEl)
			this._prevBtnEl.disabled = (this._offset <= 0);
		if (this._nextBtnEl)
			this._nextBtnEl.disabled = (this._offset + this._limit >= total);
	},

	render: function(initialData) {
		var self = this;

		this._typeSelectEl = E('select', { 'class': 'cbi-input-select', 'id': 'logs-filter-type' }, [
			E('option', { 'value': '' }, _('All Events')),
			E('option', { 'value': 'AUTO_LIMIT' }, _('Auto Limit (AUTO_LIMIT)')),
			E('option', { 'value': 'AUTO_RELEASE' }, _('Auto Release (AUTO_RELEASE)')),
			E('option', { 'value': 'MANUAL_LIMIT' }, _('Manual Limit (MANUAL_LIMIT)')),
			E('option', { 'value': 'MANUAL_RELEASE' }, _('Manual Release (MANUAL_RELEASE)')),
			E('option', { 'value': 'WHITELIST_RELEASE' }, _('Whitelist Release (WHITELIST_RELEASE)'))
		]);

		this._ipInputEl = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'id': 'logs-filter-ip',
			'placeholder': _('Filter by IP (e.g. 192.168.1.)')
		});

		var applyFilter = function() {
			self._filterType = String(self._typeSelectEl.value || '').trim();
			self._filterIp = String(self._ipInputEl.value || '').trim();
			self._offset = 0;
			return self.fetchLogs();
		};

		this._typeSelectEl.addEventListener('change', applyFilter);
		this._ipInputEl.addEventListener('keydown', function(ev) {
			if (ev && ev.key === 'Enter')
				applyFilter();
		});

		var filterBar = E('div', {
			'style': 'display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between;margin-bottom:12px;'
		}, [
			E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:8px;align-items:center;' }, [
				this._typeSelectEl,
				this._ipInputEl,
				E('button', {
					'class': 'cbi-button cbi-button-apply',
					'id': 'btn-logs-filter',
					'click': applyFilter
				}, _('Filter')),
				E('button', {
					'class': 'cbi-button',
					'id': 'btn-logs-reset',
					'click': function() {
						self._typeSelectEl.value = '';
						self._ipInputEl.value = '';
						self._filterType = '';
						self._filterIp = '';
						self._offset = 0;
						return self.fetchLogs();
					}
				}, _('Reset'))
			]),
			E('button', {
				'class': 'cbi-button cbi-button-negative',
				'id': 'btn-logs-clear',
				'click': function() {
					self.confirmClearLogs();
				}
			}, _('Clear Logs'))
		]);

		this._tbodyEl = E('tbody', { 'id': 'ipratelimit-logs-tbody' });

		var table = E('table', { 'class': 'table cbi-section-table', 'id': 'ipratelimit-logs-table' }, [
			E('thead', {}, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, _('Time')),
					E('th', { 'class': 'th' }, _('IP Address')),
					E('th', { 'class': 'th' }, _('Hostname / MAC')),
					E('th', { 'class': 'th' }, _('Event Type')),
					E('th', { 'class': 'th' }, _('Rate & Duration')),
					E('th', { 'class': 'th' }, _('Comment'))
				])
			]),
			this._tbodyEl
		]);

		this._pageInfoEl = E('span', { 'id': 'logs-page-info', 'style': 'color:#666;' });
		this._prevBtnEl = E('button', {
			'class': 'cbi-button',
			'id': 'btn-logs-prev',
			'click': function() {
				if (self._offset > 0) {
					self._offset = Math.max(0, self._offset - self._limit);
					return self.fetchLogs();
				}
			}
		}, _('Previous'));
		this._nextBtnEl = E('button', {
			'class': 'cbi-button',
			'id': 'btn-logs-next',
			'click': function() {
				if (self._offset + self._limit < self._total) {
					self._offset += self._limit;
					return self.fetchLogs();
				}
			}
		}, _('Next'));

		var paginationBar = E('div', {
			'style': 'display:flex;justify-content:space-between;align-items:center;margin-top:12px;'
		}, [
			this._pageInfoEl,
			E('div', { 'style': 'display:flex;gap:8px;' }, [
				this._prevBtnEl,
				this._nextBtnEl
			])
		]);

		this.updateTable(initialData || { total: 0, limit: this._limit, offset: 0, logs: [] });

		return E('div', { 'class': 'cbi-map', 'id': 'ipratelimit-logs-view' }, [
			E('h2', {}, _('IP Rate Limit - History Logs')),
			E('div', { 'class': 'cbi-map-descr' }, _('Browse, filter, and manage historical automatic and manual rate-limiting events.')),
			E('div', { 'class': 'cbi-section' }, [
				filterBar,
				table,
				paginationBar
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
