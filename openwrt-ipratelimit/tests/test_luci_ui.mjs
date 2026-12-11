import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VIEW_DIR = path.resolve(
	__dirname,
	'../luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit'
);

// --- Minimal DOM & LuCI E() / _() / L Mock ---

class MockElement {
	constructor(tag, attrs = {}, children = []) {
		this.tagName = String(tag).toUpperCase();
		this.attrs = {};
		this.children = [];
		this.listeners = {};
		this.style = {};
		this.value = '';
		this.checked = false;
		this.disabled = false;
		this._text = '';

		if (attrs && typeof attrs === 'object') {
			for (const [k, v] of Object.entries(attrs)) {
				if (v === null || v === undefined)
					continue;
				if (k === 'click' || k === 'change' || k === 'keydown') {
					this.addEventListener(k, v);
				} else if (k === 'value') {
					this.value = String(v);
				} else if (k === 'checked') {
					this.checked = Boolean(v);
				} else if (k === 'disabled') {
					this.disabled = Boolean(v);
				} else {
					this.attrs[k] = v;
				}
			}
		}

		this.appendChildren(children);
	}

	get id() {
		return this.attrs.id || '';
	}

	get className() {
		return this.attrs.class || '';
	}

	get firstChild() {
		return this.children.length > 0 ? this.children[0] : null;
	}

	get textContent() {
		if (this.children.length === 0)
			return this._text;
		return this._text + this.children.map((c) => (typeof c === 'string' ? c : c.textContent)).join('');
	}

	set textContent(val) {
		this.children = [];
		this._text = String(val ?? '');
	}

	appendChildren(children) {
		if (children === null || children === undefined)
			return;
		const list = Array.isArray(children) ? children : [children];
		for (const item of list) {
			if (item === null || item === undefined)
				continue;
			if (typeof item === 'string' || typeof item === 'number') {
				this.children.push(new MockTextNode(String(item)));
			} else if (item instanceof MockElement || item instanceof MockTextNode) {
				this.children.push(item);
			}
		}
	}

	appendChild(child) {
		if (child !== null && child !== undefined)
			this.children.push(child);
		return child;
	}

	removeChild(child) {
		const idx = this.children.indexOf(child);
		if (idx >= 0)
			this.children.splice(idx, 1);
		return child;
	}

	addEventListener(type, fn) {
		if (typeof fn !== 'function')
			return;
		if (!this.listeners[type])
			this.listeners[type] = [];
		this.listeners[type].push(fn);
	}

	async trigger(type, eventObj = {}) {
		const fns = this.listeners[type] || [];
		let lastResult;
		for (const fn of fns)
			lastResult = await fn(eventObj);
		return lastResult;
	}

	findAll(predicate, acc = []) {
		if (predicate(this))
			acc.push(this);
		for (const c of this.children) {
			if (c instanceof MockElement)
				c.findAll(predicate, acc);
		}
		return acc;
	}

	findById(id) {
		const found = this.findAll((el) => el.id === id);
		return found.length > 0 ? found[0] : null;
	}
}

class MockTextNode {
	constructor(text) {
		this._text = String(text);
	}

	get textContent() {
		return this._text;
	}
}

function E(tag, attrs, children) {
	if (typeof attrs === 'string' || typeof attrs === 'number' || Array.isArray(attrs) || attrs instanceof MockElement) {
		return new MockElement(tag, {}, attrs);
	}
	return new MockElement(tag, attrs || {}, children);
}

function _(str) {
	const s = String(str);
	return {
		toString: () => s,
		valueOf: () => s,
		format: (...args) => {
			let i = 0;
			return s.replace(/%[sd]/g, () => String(args[i++] ?? ''));
		}
	};
}

// Enhance String.prototype.format? No, avoid polluting globals; instead,
// LuCI patches String.prototype.format, so let's mirror LuCI's String.prototype.format in the VM sandbox.

function createLuciEnvironment() {
	const rpcDeclarations = [];
	const rpcCalls = [];
	const pollEntries = [];
	const notifications = [];
	const modals = [];
	const uciActions = [];
	const formMaps = [];

	const rpcHandlers = {
		ipratelimit: {
			status: async () => ({}),
			set_manual: async () => ({ ok: true }),
			release: async () => ({ ok: true }),
			get_logs: async () => ({ total: 0, limit: 20, offset: 0, logs: [] }),
			clear_logs: async () => ({ ok: true }),
			reload: async () => ({ ok: true })
		}
	};

	const L = {
		bind(fn, ctx) {
			return fn.bind(ctx);
		}
	};

	const rpc = {
		declare(desc) {
			rpcDeclarations.push(desc);
			const obj = desc.object;
			const method = desc.method;
			const paramNames = Array.isArray(desc.params) ? desc.params : [];

			return async function(...args) {
				const namedParams = {};
				paramNames.forEach((name, idx) => {
					namedParams[name] = args[idx];
				});
				rpcCalls.push({
					object: obj,
					method: method,
					args: args,
					params: namedParams
				});
				const handler = rpcHandlers[obj] && rpcHandlers[obj][method];
				if (!handler)
					throw new Error(`Unmocked RPC ${obj}.${method}`);
				return await handler(...args);
			};
		}
	};

	const poll = {
		add(fn, interval) {
			pollEntries.push({ fn, interval });
		}
	};

	const ui = {
		showModal(title, children) {
			const modalRoot = E('div', { class: 'modal' }, [
				E('h4', {}, title),
				...(Array.isArray(children) ? children : [children])
			]);
			modals.push({ title, root: modalRoot, open: true });
			return modalRoot;
		},
		hideModal() {
			if (modals.length > 0)
				modals[modals.length - 1].open = false;
		},
		addNotification(title, content, type) {
			notifications.push({ title, content, type });
		}
	};

	const uci = {
		async load(pkg) {
			uciActions.push({ op: 'load', pkg });
			return pkg;
		},
		async apply() {
			uciActions.push({ op: 'apply' });
			return true;
		}
	};

	class MockOption {
		constructor(typeName, name, title, description) {
			this.typeName = typeName;
			this.name = name;
			this.title = title;
			this.description = description;
		}
	}

	class MockSection {
		constructor(sectionClass, sectionType, title, description) {
			this.sectionClass = sectionClass;
			this.sectionType = sectionType;
			this.title = title;
			this.description = description;
			this.tabs = [];
			this.options = [];
		}

		tab(name, title) {
			this.tabs.push({ name, title });
		}

		taboption(tabName, typeClass, optionName, title, description) {
			const opt = new MockOption(typeClass.typeName, optionName, title, description);
			opt.tab = tabName;
			this.options.push(opt);
			return opt;
		}

		option(typeClass, optionName, title, description) {
			const opt = new MockOption(typeClass.typeName, optionName, title, description);
			this.options.push(opt);
			return opt;
		}
	}

	class MockMap {
		constructor(config, title, description) {
			this.config = config;
			this.title = title;
			this.description = description;
			this.sections = [];
			this.saved = false;
			formMaps.push(this);
		}

		section(sectionClass, ...args) {
			let sec;
			if (sectionClass === form.NamedSection) {
				sec = new MockSection('NamedSection', args[1] || args[0], args[2], args[3]);
				sec.sectionName = args[0];
			} else {
				sec = new MockSection('TableSection', args[0], args[1], args[2]);
			}
			this.sections.push(sec);
			return sec;
		}

		async save() {
			this.saved = true;
			return true;
		}

		async render() {
			return E('div', { class: 'cbi-map', id: `cbi-${this.config}` }, [
				E('h2', {}, this.title)
			]);
		}
	}

	const form = {
		Map: MockMap,
		NamedSection: { typeName: 'NamedSection' },
		TableSection: { typeName: 'TableSection' },
		Flag: { typeName: 'Flag' },
		Value: { typeName: 'Value' }
	};

	const view = {
		extend(proto) {
			const instance = Object.create(proto);
			instance.super = function(methodName, args) {
				if (methodName === 'handleSaveApply') {
					return (this.map ? this.map.save() : Promise.resolve()).then(() => uci.apply());
				}
				return undefined;
			};
			return instance;
		}
	};

	const modules = { view, poll, rpc, form, ui, uci };

	function loadView(fileName) {
		const fullPath = path.join(VIEW_DIR, fileName);
		const source = fs.readFileSync(fullPath, 'utf8');

		const reqMatches = [...source.matchAll(/^\s*'require\s+([a-zA-Z0-9_.]+)';\s*$/gm)];
		const argNames = ['L', 'E'];
		const argValues = [L, E];

		for (const m of reqMatches) {
			const modName = m[1];
			if (!modules[modName])
				throw new Error(`Unknown LuCI module required by ${fileName}: ${modName}`);
			argNames.push(modName);
			argValues.push(modules[modName]);
		}

		const cleaned = source.replace(/^\s*'require\s+[a-zA-Z0-9_.]+';\s*$/gm, '');
		const sandbox = {
			console
		};

		// Provide LuCI's String.prototype.format and _() inside isolated VM context
		vm.createContext(sandbox);
		vm.runInContext(`
			String.prototype.format = function() {
				var args = arguments;
				var idx = 0;
				return this.replace(/%[sd]/g, function() {
					var v = args[idx++];
					return v !== undefined && v !== null ? String(v) : '';
				});
			};
			function _(s) { return String(s); }
		`, sandbox);

		const wrapped = `(function(${argNames.join(', ')}) {\n${cleaned}\n})`;
		const factory = vm.runInContext(wrapped, sandbox, { filename: fullPath });
		return factory(...argValues);
	}

	return {
		L,
		rpcHandlers,
		rpcDeclarations,
		rpcCalls,
		pollEntries,
		notifications,
		modals,
		uciActions,
		formMaps,
		loadView
	};
}

async function testMonitorView() {
	console.log('--- Testing monitor.js ---');
	const env = createLuciEnvironment();

	let currentStatus = {
		running: true,
		sw_offload: true,
		hw_offload: false,
		counts: {
			total: 4,
			normal: 1,
			observing: 1,
			auto_limited: 1,
			manual_limited: 1
		},
		devices: [
			{
				ip: '192.168.1.10',
				mac: 'AA:BB:CC:DD:EE:01',
				hostname: 'nas',
				status: 'Normal',
				up_kbps: 256,
				down_kbps: 2048,
				exempt: true
			},
			{
				ip: '192.168.1.20',
				mac: 'AA:BB:CC:DD:EE:02',
				hostname: 'laptop',
				status: 'Observing',
				up_kbps: 15000,
				down_kbps: 500,
				observe_up_sec: 125,
				observe_down_sec: 0,
				exempt: false
			},
			{
				ip: '192.168.1.30',
				mac: 'AA:BB:CC:DD:EE:03',
				hostname: 'downloader',
				status: 'AutoLimited',
				up_kbps: 100,
				down_kbps: 2040,
				limit_mode: 'auto',
				up_limit_kbps: 0,
				down_limit_kbps: 2048,
				limit_expire_mono: 90000,
				remaining_sec: 3661,
				exempt: false
			},
			{
				ip: '192.168.1.40',
				mac: 'AA:BB:CC:DD:EE:04',
				hostname: 'tv',
				status: 'ManualLimited',
				up_kbps: 50,
				down_kbps: 512,
				limit_mode: 'manual',
				up_limit_kbps: 512,
				down_limit_kbps: 1024,
				limit_expire_mono: 0,
				remaining_sec: 0,
				comment: 'Manual TV cap',
				exempt: false
			}
		]
	};

	env.rpcHandlers.ipratelimit.status = async () => currentStatus;

	const monitor = env.loadView('monitor.js');
	const initialData = await monitor.load();
	assert.equal(env.rpcCalls.length, 1);
	assert.equal(env.rpcCalls[0].object, 'ipratelimit');
	assert.equal(env.rpcCalls[0].method, 'status');

	const dom = monitor.render(initialData);
	assert.ok(dom, 'monitor.render() must return a DOM tree');

	// Verify Flow Offloading warning banner is shown
	const offloadWarn = dom.findById('flow-offload-warning');
	assert.ok(offloadWarn, 'Flow Offloading warning banner should render when sw_offload is true');

	// Verify poll.add registered with 2s interval
	assert.equal(env.pollEntries.length, 1);
	assert.equal(env.pollEntries[0].interval, 2);

	// Verify table rows rendered (4 devices)
	const tbody = dom.findById('ipratelimit-devices-tbody');
	assert.equal(tbody.children.length, 4);
	assert.ok(tbody.textContent.includes('02:05'), 'Observing mm:ss should render');
	assert.ok(tbody.textContent.includes('01:01:01'), 'Remaining countdown should render');
	assert.ok(tbody.textContent.includes('Permanent'), 'Manual permanent limit should render Permanent');

	// Poll again with flow offload disabled -> banner disappears
	currentStatus = {
		...currentStatus,
		sw_offload: false,
		hw_offload: false
	};
	await env.pollEntries[0].fn();
	assert.equal(dom.findById('flow-offload-warning'), null, 'Warning banner should disappear when offload is false');
	assert.equal(env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'status').length, 2);

	// Test "Add Manual Limit" modal & submit -> calls ipratelimit.set_manual(ip, up_kbps, down_kbps, duration_sec, comment)
	const addBtn = dom.findById('btn-add-manual');
	assert.ok(addBtn);
	await addBtn.trigger('click');
	assert.equal(env.modals.length, 1);
	assert.equal(env.modals[0].open, true);

	const modalRoot = env.modals[0].root;
	modalRoot.findById('manual-ip').value = '192.168.1.150';
	modalRoot.findById('manual-up-kbps').value = '512';
	modalRoot.findById('manual-down-kbps').value = '1024';
	modalRoot.findById('manual-permanent').checked = false;
	modalRoot.findById('manual-duration-min').value = '30';
	modalRoot.findById('manual-comment').value = 'P2P limit';

	await modalRoot.findById('manual-submit-btn').trigger('click');
	// Allow promise microtasks to flush
	await new Promise((r) => setTimeout(r, 0));

	const manualCalls = env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'set_manual');
	assert.equal(manualCalls.length, 1);
	assert.deepEqual(manualCalls[0].params, {
		ip: '192.168.1.150',
		up_kbps: 512,
		down_kbps: 1024,
		duration_sec: 1800,
		comment: 'P2P limit'
	});
	assert.equal(env.modals[0].open, false);

	// Test permanent checkbox sets duration_sec = 0
	await addBtn.trigger('click');
	const modal2 = env.modals[1].root;
	modal2.findById('manual-ip').value = '192.168.1.151';
	modal2.findById('manual-up-kbps').value = '0';
	modal2.findById('manual-down-kbps').value = '2048';
	modal2.findById('manual-permanent').checked = true;
	modal2.findById('manual-comment').value = 'Permanent guest cap';
	await modal2.findById('manual-submit-btn').trigger('click');
	await new Promise((r) => setTimeout(r, 0));

	const manualCalls2 = env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'set_manual');
	assert.equal(manualCalls2.length, 2);
	assert.deepEqual(manualCalls2[1].params, {
		ip: '192.168.1.151',
		up_kbps: 0,
		down_kbps: 2048,
		duration_sec: 0,
		comment: 'Permanent guest cap'
	});

	// Test Release button on AutoLimited device 192.168.1.30
	const releaseBtn = tbody.findAll((el) => el.attrs['data-action'] === 'release' && el.attrs['data-ip'] === '192.168.1.30')[0];
	assert.ok(releaseBtn, 'Release button should exist for AutoLimited IP');
	await releaseBtn.trigger('click');
	await new Promise((r) => setTimeout(r, 0));

	const releaseCalls = env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'release');
	assert.equal(releaseCalls.length, 1);
	assert.deepEqual(releaseCalls[0].params, { ip: '192.168.1.30' });

	console.log('monitor.js passed all checks.');
}

async function testSettingsView() {
	console.log('--- Testing settings.js ---');
	const env = createLuciEnvironment();

	const settings = env.loadView('settings.js');
	await settings.load();
	assert.deepEqual(env.uciActions[0], { op: 'load', pkg: 'ipratelimit' });

	const dom = await settings.render();
	assert.ok(dom, 'settings.render() must return a DOM tree');
	assert.equal(env.formMaps.length, 1);

	const map = env.formMaps[0];
	assert.equal(map.config, 'ipratelimit');
	assert.equal(map.sections.length, 2);

	const globalSec = map.sections[0];
	assert.equal(globalSec.sectionType, 'global');
	const globalOptNames = globalSec.options.map((o) => o.name);
	for (const expectedOpt of [
		'enabled', 'lan_ifname', 'wan_ifname', 'sample_interval',
		'up_threshold', 'down_threshold', 'detect_duration', 'grace_seconds',
		'auto_limit_up', 'auto_limit_down', 'penalty_duration',
		'limit_both_dirs', 'clear_conntrack'
	]) {
		assert.ok(globalOptNames.includes(expectedOpt), `Missing global option: ${expectedOpt}`);
	}

	const wlSec = map.sections[1];
	assert.equal(wlSec.sectionClass, 'TableSection');
	assert.equal(wlSec.sectionType, 'whitelist');
	const targetOpt = wlSec.options.find((o) => o.name === 'target');
	assert.ok(targetOpt && typeof targetOpt.validate === 'function');
	assert.equal(targetOpt.validate('cfg1', '192.168.1.10'), true);
	assert.equal(targetOpt.validate('cfg1', '192.168.1.0/24'), true);
	assert.equal(targetOpt.validate('cfg1', 'AA:BB:CC:DD:EE:FF'), true);
	assert.notEqual(targetOpt.validate('cfg1', 'invalid-target'), true);

	// Test Save & Apply triggers ipratelimit.reload
	await settings.handleSaveApply({}, '0');
	assert.equal(map.saved, true);
	assert.ok(env.uciActions.some((a) => a.op === 'apply'), 'uci.apply() should be called');
	const reloadCalls = env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'reload');
	assert.equal(reloadCalls.length, 1);
	assert.equal(reloadCalls[0].args.length, 0);

	console.log('settings.js passed all checks.');
}

async function testLogsView() {
	console.log('--- Testing logs.js ---');
	const env = createLuciEnvironment();

	env.rpcHandlers.ipratelimit.get_logs = async (limit, offset, type, ip) => {
		return {
			total: 35,
			limit,
			offset,
			logs: [
				{
					type: type || 'AUTO_LIMIT',
					ip: ip || '192.168.1.50',
					mac: 'AA:BB:CC:11:22:33',
					hostname: 'workstation',
					mode: 'auto',
					up_kbps: 1024,
					down_kbps: 2048,
					duration_sec: 86400,
					reason: 'AUTO_LIMIT',
					wall: 1765425000
				}
			]
		};
	};

	const logsView = env.loadView('logs.js');
	const initialData = await logsView.load();
	assert.equal(env.rpcCalls.length, 1);
	assert.equal(env.rpcCalls[0].object, 'ipratelimit');
	assert.equal(env.rpcCalls[0].method, 'get_logs');
	assert.deepEqual(env.rpcCalls[0].params, {
		limit: 20,
		offset: 0,
		type: '',
		ip: ''
	});

	const dom = logsView.render(initialData);
	assert.ok(dom, 'logs.render() must return a DOM tree');
	const tbody = dom.findById('ipratelimit-logs-tbody');
	assert.equal(tbody.children.length, 1);
	assert.ok(tbody.textContent.includes('192.168.1.50'));

	// Filter by event type and IP
	dom.findById('logs-filter-type').value = 'MANUAL_LIMIT';
	dom.findById('logs-filter-ip').value = '192.168.1.88';
	await dom.findById('btn-logs-filter').trigger('click');

	assert.equal(env.rpcCalls.length, 2);
	assert.deepEqual(env.rpcCalls[1].params, {
		limit: 20,
		offset: 0,
		type: 'MANUAL_LIMIT',
		ip: '192.168.1.88'
	});

	// Next page
	await dom.findById('btn-logs-next').trigger('click');
	assert.equal(env.rpcCalls.length, 3);
	assert.deepEqual(env.rpcCalls[2].params, {
		limit: 20,
		offset: 20,
		type: 'MANUAL_LIMIT',
		ip: '192.168.1.88'
	});

	// Clear logs with confirmation modal
	await dom.findById('btn-logs-clear').trigger('click');
	assert.equal(env.modals.length, 1);
	assert.equal(env.modals[0].open, true);

	await env.modals[0].root.findById('confirm-clear-logs-btn').trigger('click');
	await new Promise((r) => setTimeout(r, 0));

	const clearCalls = env.rpcCalls.filter((c) => c.object === 'ipratelimit' && c.method === 'clear_logs');
	assert.equal(clearCalls.length, 1);
	assert.equal(clearCalls[0].args.length, 0);
	assert.equal(env.modals[0].open, false);

	console.log('logs.js passed all checks.');
}

async function verifyRpcContract() {
	console.log('--- Verifying ubus RPC contract against doc/proposal.md § 5.3 ---');
	const env = createLuciEnvironment();
	env.loadView('monitor.js');
	env.loadView('settings.js');
	env.loadView('logs.js');

	const expected = {
		status: [],
		set_manual: ['ip', 'up_kbps', 'down_kbps', 'duration_sec', 'comment'],
		release: ['ip'],
		get_logs: ['limit', 'offset', 'type', 'ip'],
		clear_logs: [],
		reload: []
	};

	assert.equal(env.rpcDeclarations.length, 6);
	for (const decl of env.rpcDeclarations) {
		assert.equal(decl.object, 'ipratelimit');
		assert.ok(Object.hasOwn(expected, decl.method), `Unexpected method: ${decl.method}`);
		assert.deepEqual(Array.from(decl.params || []), expected[decl.method], `Param mismatch for ${decl.method}`);
	}
	console.log('All 6 ubus RPC declarations match doc/proposal.md § 5.3.');
}

async function main() {
	await verifyRpcContract();
	await testMonitorView();
	await testSettingsView();
	await testLogsView();
	console.log('\nALL LUCI UI TESTS PASSED!');
}

main().catch((err) => {
	console.error(err);
	process.exit(1);
});
