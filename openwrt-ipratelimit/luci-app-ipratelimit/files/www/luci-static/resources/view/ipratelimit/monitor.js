'use strict';
'require view';
'require poll';
'require rpc';
'require ui';

var callStatus = rpc.declare({
	object: 'ipratelimit',
	method: 'status',
	expect: { '': {} }
});

var callSetManual = rpc.declare({
	object: 'ipratelimit',
	method: 'set_manual',
	params: [ 'ip', 'up_kbps', 'down_kbps', 'duration_sec', 'comment' ]
});

var callRelease = rpc.declare({
	object: 'ipratelimit',
	method: 'release',
	params: [ 'ip' ]
});

function isValidIPv4(ip) {
	return /^((25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(25[0-5]|2[0-4]\d|[01]?\d\d?)$/.test(ip);
}

function formatRate(kbps) {
	var val = Number(kbps) || 0;
	if (val <= 0)
		return '0 Kbps';

	var kbytes = (val / 8).toFixed(1);
	if (val >= 1024)
		return (val / 1024).toFixed(2) + ' Mbps (' + kbytes + ' KB/s)';
	return Math.round(val) + ' Kbps (' + kbytes + ' KB/s)';
}

function formatMmSs(sec) {
	var total = Math.max(0, Math.floor(Number(sec) || 0));
	var m = Math.floor(total / 60);
	var s = total % 60;
	return String(m).padStart(2, '0') + ':' + String(s).padStart(2, '0');
}

function formatCountdown(sec) {
	var total = Math.max(0, Math.floor(Number(sec) || 0));
	var d = Math.floor(total / 86400);
	var h = Math.floor((total % 86400) / 3600);
	var m = Math.floor((total % 3600) / 60);
	var s = total % 60;
	var hms = String(h).padStart(2, '0') + ':' + String(m).padStart(2, '0') + ':' + String(s).padStart(2, '0');
	return d > 0 ? (d + 'd ' + hms) : hms;
}

function formatLimitRule(dev) {
	var up = Number(dev.up_limit_kbps) || 0;
	var down = Number(dev.down_limit_kbps) || 0;
	var upStr = up > 0 ? (up + ' Kbps') : _('Unlimited');
	var downStr = down > 0 ? (down + ' Kbps') : _('Unlimited');
	return '↑ ' + upStr + ' / ↓ ' + downStr;
}

function extractStatusFields(data) {
	var d = data || {};
	var devices = Array.isArray(d.devices) ? d.devices
		: (d.snapshot && Array.isArray(d.snapshot.devices) ? d.snapshot.devices : []);
	var counts = d.counts || (d.snapshot && d.snapshot.counts) || null;
	var swOffload = !!(d.sw_offload || (d.flow_offloading && d.flow_offloading.sw_offload));
	var hwOffload = !!(d.hw_offload || (d.flow_offloading && d.flow_offloading.hw_offload));
	var running = (d.running !== undefined) ? !!d.running
		: (d.enabled !== undefined ? !!d.enabled : true);

	var limitedCount = 0;
	var observingCount = 0;
	if (counts) {
		limitedCount = (Number(counts.auto_limited) || 0) + (Number(counts.manual_limited) || 0);
		observingCount = Number(counts.observing) || 0;
	} else {
		for (var i = 0; i < devices.length; i++) {
			if (devices[i].status === 'AutoLimited' || devices[i].status === 'ManualLimited')
				limitedCount++;
			else if (devices[i].status === 'Observing')
				observingCount++;
		}
	}

	return {
		running: running,
		totalCount: counts ? (Number(counts.total) || devices.length) : devices.length,
		limitedCount: limitedCount,
		observingCount: observingCount,
		swOffload: swOffload,
		hwOffload: hwOffload,
		devices: devices
	};
}

function renderStatusBadge(dev) {
	if (dev.exempt) {
		return E('span', {
			'class': 'label',
			'style': 'background:#6c757d;color:#fff;padding:2px 6px;border-radius:3px;'
		}, _('Whitelist'));
	}

	if (dev.status === 'Observing') {
		var obsSec = Math.max(Number(dev.observe_up_sec) || 0, Number(dev.observe_down_sec) || 0);
		return E('span', {
			'class': 'label notice',
			'style': 'background:#17a2b8;color:#fff;padding:2px 6px;border-radius:3px;'
		}, _('Observing') + ' ' + formatMmSs(obsSec));
	}

	if (dev.status === 'AutoLimited') {
		return E('span', {
			'class': 'label warning',
			'style': 'background:#fd7e14;color:#fff;padding:2px 6px;border-radius:3px;'
		}, _('Auto Limited'));
	}

	if (dev.status === 'ManualLimited') {
		return E('span', {
			'class': 'label important',
			'style': 'background:#dc3545;color:#fff;padding:2px 6px;border-radius:3px;'
		}, _('Manual Limited'));
	}

	return E('span', {
		'class': 'label success',
		'style': 'background:#28a745;color:#fff;padding:2px 6px;border-radius:3px;'
	}, _('Normal'));
}

return view.extend({
	_bannerEl: null,
	_summaryEl: null,
	_tbodyEl: null,
	_pollFn: null,

	load: function() {
		return callStatus().catch(function() {
			return {};
		});
	},

	refreshStatus: function() {
		var self = this;
		return callStatus().then(function(data) {
			self.updateView(data);
		}).catch(function(err) {
			ui.addNotification(null, E('p', _('Failed to refresh status: %s').format(err && err.message ? err.message : err)), 'error');
		});
	},

	handleRelease: function(ip) {
		var self = this;
		return callRelease(ip).then(function() {
			ui.addNotification(null, E('p', _('Rate limit released for %s.').format(ip)), 'info');
			return self.refreshStatus();
		}).catch(function(err) {
			ui.addNotification(null, E('p', _('Failed to release limit for %s: %s').format(ip, err && err.message ? err.message : err)), 'error');
		});
	},

	openManualModal: function(dev) {
		var self = this;
		var isModify = !!(dev && dev.ip);
		var isLimited = !!(dev && (dev.status === 'AutoLimited' || dev.status === 'ManualLimited'));
		var initPermanent = isLimited && (!dev.limit_expire_mono || Number(dev.limit_expire_mono) <= 0) && (!dev.remaining_sec || Number(dev.remaining_sec) <= 0);
		var initMinutes = (isLimited && Number(dev.remaining_sec) > 0)
			? Math.max(1, Math.ceil(Number(dev.remaining_sec) / 60))
			: 60;

		var ipInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'id': 'manual-ip',
			'placeholder': '192.168.1.100',
			'value': isModify ? dev.ip : '',
			'readonly': isModify ? 'readonly' : null
		});

		var upInput = E('input', {
			'type': 'number',
			'class': 'cbi-input-text',
			'id': 'manual-up-kbps',
			'min': '0',
			'value': isLimited ? String(Number(dev.up_limit_kbps) || 0) : '1024'
		});

		var downInput = E('input', {
			'type': 'number',
			'class': 'cbi-input-text',
			'id': 'manual-down-kbps',
			'min': '0',
			'value': isLimited ? String(Number(dev.down_limit_kbps) || 0) : '2048'
		});

		var permCheckbox = E('input', {
			'type': 'checkbox',
			'id': 'manual-permanent',
			'checked': initPermanent ? 'checked' : null
		});

		var durInput = E('input', {
			'type': 'number',
			'class': 'cbi-input-text',
			'id': 'manual-duration-min',
			'min': '1',
			'value': String(initMinutes),
			'disabled': initPermanent ? 'disabled' : null
		});

		var commentInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'id': 'manual-comment',
			'placeholder': _('Optional reason'),
			'value': (dev && dev.comment) ? dev.comment : ''
		});

		var errorEl = E('div', {
			'class': 'alert-message error',
			'style': 'display:none;margin-bottom:10px;'
		});

		permCheckbox.addEventListener('change', function() {
			durInput.disabled = !!permCheckbox.checked;
		});

		var title = isLimited
			? _('Modify Rate Limit (%s)').format(dev.ip)
			: (isModify ? _('Manual Rate Limit (%s)').format(dev.ip) : _('Add Manual Rate Limit'));

		ui.showModal(title, [
			errorEl,
			E('div', { 'class': 'cbi-map' }, [
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('IPv4 Address')),
					E('div', { 'class': 'cbi-value-field' }, [ ipInput ])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Upload Limit (Kbps)')),
					E('div', { 'class': 'cbi-value-field' }, [
						upInput,
						E('div', { 'class': 'cbi-value-description' }, _('0 = unlimited upload'))
					])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Download Limit (Kbps)')),
					E('div', { 'class': 'cbi-value-field' }, [
						downInput,
						E('div', { 'class': 'cbi-value-description' }, _('0 = unlimited download'))
					])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Permanent Limit')),
					E('div', { 'class': 'cbi-value-field' }, [
						E('label', {}, [ permCheckbox, ' ', _('Until manually released') ])
					])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Duration (Minutes)')),
					E('div', { 'class': 'cbi-value-field' }, [ durInput ])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Comment')),
					E('div', { 'class': 'cbi-value-field' }, [ commentInput ])
				])
			]),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'cbi-button',
					'click': function() {
						ui.hideModal();
					}
				}, _('Cancel')),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'id': 'manual-submit-btn',
					'click': function() {
						var ip = String(ipInput.value || '').trim();
						var upKbps = Math.max(0, parseInt(upInput.value, 10) || 0);
						var downKbps = Math.max(0, parseInt(downInput.value, 10) || 0);
						var permanent = !!permCheckbox.checked;
						var durMin = parseInt(durInput.value, 10) || 0;
						var durationSec = permanent ? 0 : (durMin * 60);
						var comment = String(commentInput.value || '').trim();

						if (!isValidIPv4(ip)) {
							errorEl.textContent = _('Please enter a valid IPv4 address.');
							errorEl.style.display = 'block';
							return;
						}
						if (upKbps <= 0 && downKbps <= 0) {
							errorEl.textContent = _('At least one of upload or download limit must be greater than 0.');
							errorEl.style.display = 'block';
							return;
						}
						if (!permanent && durationSec <= 0) {
							errorEl.textContent = _('Duration must be greater than 0 minutes or select Permanent.');
							errorEl.style.display = 'block';
							return;
						}

						callSetManual(ip, upKbps, downKbps, durationSec, comment).then(function() {
							ui.hideModal();
							ui.addNotification(null, E('p', _('Manual rate limit applied to %s.').format(ip)), 'info');
							return self.refreshStatus();
						}).catch(function(err) {
							errorEl.textContent = _('Failed to apply manual limit: %s').format(err && err.message ? err.message : err);
							errorEl.style.display = 'block';
						});
					}
				}, _('Apply'))
			])
		]);
	},

	updateView: function(data) {
		var self = this;
		var info = extractStatusFields(data);

		if (this._bannerEl) {
			while (this._bannerEl.firstChild)
				this._bannerEl.removeChild(this._bannerEl.firstChild);

			if (info.swOffload || info.hwOffload) {
				var modes = [];
				if (info.swOffload) modes.push('Software Flow Offloading');
				if (info.hwOffload) modes.push('Hardware Flow Offloading');

				this._bannerEl.appendChild(E('div', {
					'class': 'alert-message warning',
					'id': 'flow-offload-warning'
				}, [
					E('strong', {}, _('Flow Offloading Warning: ')),
					_('%s is enabled in firewall settings. Offloaded connections may bypass nftables accounting and tc queues; enable conntrack flushing in Settings or disable Hardware Flow Offloading for full accuracy.').format(modes.join(' & '))
				]));
			}
		}

		if (this._summaryEl) {
			while (this._summaryEl.firstChild)
				this._summaryEl.removeChild(this._summaryEl.firstChild);

			var cards = [
				{
					label: _('Service Status'),
					value: info.running ? _('Running') : _('Stopped'),
					color: info.running ? '#28a745' : '#dc3545'
				},
				{
					label: _('Monitored Terminals'),
					value: String(info.totalCount),
					color: '#007bff'
				},
				{
					label: _('Observing Terminals'),
					value: String(info.observingCount),
					color: '#17a2b8'
				},
				{
					label: _('Limited IPs'),
					value: String(info.limitedCount),
					color: info.limitedCount > 0 ? '#dc3545' : '#6c757d'
				}
			];

			for (var c = 0; c < cards.length; c++) {
				this._summaryEl.appendChild(E('div', {
					'class': 'cbi-section',
					'style': 'flex:1;min-width:160px;padding:12px 16px;margin:0;border-left:4px solid ' + cards[c].color + ';'
				}, [
					E('div', { 'style': 'font-size:12px;color:#666;' }, cards[c].label),
					E('div', { 'style': 'font-size:20px;font-weight:bold;margin-top:4px;color:' + cards[c].color + ';' }, cards[c].value)
				]));
			}
		}

		if (this._tbodyEl) {
			while (this._tbodyEl.firstChild)
				this._tbodyEl.removeChild(this._tbodyEl.firstChild);

			if (info.devices.length === 0) {
				this._tbodyEl.appendChild(E('tr', { 'class': 'tr placeholder' }, [
					E('td', { 'class': 'td', 'colspan': '8', 'style': 'text-align:center;' }, _('No active terminals detected.'))
				]));
				return;
			}

			for (var i = 0; i < info.devices.length; i++) {
				(function(dev) {
					var isLimited = (dev.status === 'AutoLimited' || dev.status === 'ManualLimited');
					var hostText = dev.hostname ? dev.hostname : '-';
					var macText = dev.mac ? dev.mac : '-';
					var hostMacCell = E('td', { 'class': 'td' }, [
						E('div', { 'style': 'font-weight:500;' }, hostText),
						E('div', { 'style': 'font-size:11px;color:#666;' }, macText)
					]);

					var remText = '-';
					if (isLimited) {
						if (dev.limit_mode === 'manual' && (!dev.limit_expire_mono || Number(dev.limit_expire_mono) <= 0) && (!dev.remaining_sec || Number(dev.remaining_sec) <= 0))
							remText = _('Permanent');
						else
							remText = formatCountdown(dev.remaining_sec);
					}

					var actionButtons = [];
					if (isLimited) {
						actionButtons.push(E('button', {
							'class': 'cbi-button cbi-button-edit',
							'data-action': 'modify',
							'data-ip': dev.ip,
							'click': function() {
								self.openManualModal(dev);
							}
						}, _('Modify')));
						actionButtons.push(' ');
						actionButtons.push(E('button', {
							'class': 'cbi-button cbi-button-remove',
							'data-action': 'release',
							'data-ip': dev.ip,
							'click': function() {
								self.handleRelease(dev.ip);
							}
						}, _('Release')));
					} else if (!dev.exempt) {
						actionButtons.push(E('button', {
							'class': 'cbi-button cbi-button-apply',
							'data-action': 'manual',
							'data-ip': dev.ip,
							'click': function() {
								self.openManualModal(dev);
							}
						}, _('Manual Limit')));
					} else {
						actionButtons.push(E('span', { 'style': 'color:#888;' }, _('Exempt')));
					}

					self._tbodyEl.appendChild(E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td' }, dev.ip || '-'),
						hostMacCell,
						E('td', { 'class': 'td' }, formatRate(dev.up_kbps)),
						E('td', { 'class': 'td' }, formatRate(dev.down_kbps)),
						E('td', { 'class': 'td' }, [ renderStatusBadge(dev) ]),
						E('td', { 'class': 'td' }, isLimited ? formatLimitRule(dev) : '-'),
						E('td', { 'class': 'td' }, remText),
						E('td', { 'class': 'td' }, actionButtons)
					]));
				})(info.devices[i]);
			}
		}
	},

	render: function(initialData) {
		var self = this;

		this._bannerEl = E('div', { 'id': 'ipratelimit-offload-banner' });
		this._summaryEl = E('div', {
			'id': 'ipratelimit-summary',
			'style': 'display:flex;flex-wrap:wrap;gap:12px;margin-bottom:16px;'
		});
		this._tbodyEl = E('tbody', { 'id': 'ipratelimit-devices-tbody' });

		var table = E('table', { 'class': 'table cbi-section-table', 'id': 'ipratelimit-devices-table' }, [
			E('thead', {}, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, _('IP Address')),
					E('th', { 'class': 'th' }, _('Hostname / MAC')),
					E('th', { 'class': 'th' }, _('Upload Rate')),
					E('th', { 'class': 'th' }, _('Download Rate')),
					E('th', { 'class': 'th' }, _('Status')),
					E('th', { 'class': 'th' }, _('Limit Rule')),
					E('th', { 'class': 'th' }, _('Remaining Time')),
					E('th', { 'class': 'th' }, _('Actions'))
				])
			]),
			this._tbodyEl
		]);

		var toolbar = E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;margin-bottom:12px;' }, [
			E('span', { 'style': 'color:#666;' }, _('Auto-refreshing every 2 seconds')),
			E('button', {
				'class': 'cbi-button cbi-button-add',
				'id': 'btn-add-manual',
				'click': function() {
					self.openManualModal(null);
				}
			}, _('Add Manual Limit'))
		]);

		this.updateView(initialData || {});

		if (!this._pollFn) {
			this._pollFn = L.bind(this.refreshStatus, this);
			poll.add(this._pollFn, 2);
		}

		return E('div', { 'class': 'cbi-map', 'id': 'ipratelimit-monitor-view' }, [
			E('h2', {}, _('IP Rate Limit - Monitor & Control')),
			E('div', { 'class': 'cbi-map-descr' }, _('Monitor real-time per-IP WAN traffic rates and manage automatic or manual rate limits.')),
			this._bannerEl,
			this._summaryEl,
			E('div', { 'class': 'cbi-section' }, [
				toolbar,
				table
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
