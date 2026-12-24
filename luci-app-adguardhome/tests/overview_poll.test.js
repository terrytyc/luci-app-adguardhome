'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { deferred } = require('./lib/helpers');

const overviewPath = path.join(__dirname,
	'../htdocs/luci-static/resources/view/adguardhome/overview.js');
const source = fs.readFileSync(overviewPath, 'utf8');
const localDir = '/etc/AdGuardHome';
const ramDir = '/tmp/luci-app-adguardhome-memory/work';
const localStatus = {
	running: true, memory_requested: false, memory_active: false,
	persistent_work_dir: localDir, active_work_dir: localDir,
};
const memoryStatus = {
	running: true, memory_requested: true, memory_active: true,
	persistent_work_dir: localDir, active_work_dir: ramDir,
};

function loadOverview(immediatePoll = false) {
	const calls = [];
	const updates = [];
	const errors = [];
	const urlBuilds = [];
	const polls = new Set();
	const elements = [];
	const document = Object.assign(new EventTarget(), { hidden: false, activeElement: null });
	let active = true;
	let writable = true;
	let overviewResult = {
		status: localStatus,
		config: { dns_port: 53335, web: { scheme: 'http', host: null, port: 3000 } },
	};
	const handlers = {
		get_overview: () => overviewResult,
		get_version: () => ({ version: 'v0.107.76', plugin_version: '3.0.0-r5' }),
		get_settings: () => ({
			enabled: true,
			work_dir: '/etc/AdGuardHome',
			verbose: false,
			redirect: 'dnsmasq-upstream',
			run_from_memory: false,
			memory_writeback_interval: 60,
			revision: 'a'.repeat(64),
		}),
	};
	const scope = {
		setDraft(dirty) { this.dirty = dirty; },
		attach(node, cleanup) { this.dispose = cleanup; return node; },
	};
	const operation = {
		stylesheet: () => '/luci-static/resources/adguardhome/style.css?v=mock',
		createPageScope: () => scope,
		isPageActive: () => active,
		isPageInactiveError: error => error?.pageInactive === true,
		pageInactiveError: () => Object.assign(new Error('inactive page'), { pageInactive: true }),
		async requestActive(requestFn) {
			if (!active)
				throw this.pageInactiveError();
			const result = await requestFn();
			if (!active)
				throw this.pageInactiveError();
			return result;
		},
		abandonInactiveLoad: error => { throw error; },
	};
	class JSONMap {
		constructor(data) {
			this.config = 'json';
			this.root = { inert: false };
			this.initialData = data;
			this.sections = [];
		}
		section() {
			const options = [];
			const section = { options, option: (_type, name) => {
				const option = { name, value() {}, depends(...args) { this.dependency = args; } };
				options.push(option);
				return option;
			} };
			this.sections.push(section);
			return section;
		}
		async render() {
			return Promise.all(this.sections.map(section => section.render?.() ??
				section.options.map(option => option.renderWidget?.() ?? {})));
		}
		load() { assert.fail('status polling must not reload unsaved form values'); }
		reset() { assert.fail('status polling must not reset unsaved form values'); }
	}
	const context = {
		operation,
		form: { JSONMap },
		poll: {
			add(callback, interval) {
				assert.equal(interval, 10);
				polls.add(callback);
				if (immediatePoll)
					callback();
			},
			remove(callback) { polls.delete(callback); },
		},
		rpc: {
			declare(specification) {
				if (specification.method === 'get_overview')
					assert.equal(specification.reject, true, 'RPC failures must not become an empty successful overview');
				return async (...args) => {
					calls.push(specification.method);
					assert.ok(handlers[specification.method], 'unexpected RPC ' + specification.method);
					return handlers[specification.method](...args);
				};
			},
		},
		dom: { callClassMethod: (node, method, arg) => node[method](arg), content(node, value) {
			const containsFocus = child => child === document.activeElement ||
				(Array.isArray(child?.child) ? child.child.some(containsFocus)
					: child?.child != null && containsFocus(child.child));
			if (document.activeElement != null && containsFocus(node.child))
				document.activeElement = null;
			node.child = value;
			updates.push({ node, value });
		} },
		ui: { createHandlerFn: (owner, method) => event => {
			// LuCI ui.createHandlerFn always re-enables currentTarget after completion.
			const target = event.currentTarget;
			target.disabled = true;
			Promise.resolve(owner[method](event)).finally(() => { target.disabled = false; });
		} },
		view: { extend: definition => definition },
		E(tag, attrs, child) {
			const node = { tag, attrs, child };
			elements.push(node);
			return node;
		},
		_: value => value,
		L: { hasViewPermission: () => writable, resource: value => '/luci-static/resources/' + value },
		URL: class extends URL {
			constructor(value) { super(value); urlBuilds.push(value); }
		},
		console: { error: (...args) => errors.push(args) },
		window: { location: { href: 'https://router.example:8443/cgi-bin/luci/' } },
		document,
	};
	vm.createContext(context);
	vm.runInContext("String.prototype.format = function(value) { return this.replace('%s', value); };", context);
	const view = vm.runInContext('(function() {\n' + source + '\n})()', context,
		{ filename: overviewPath });
	return {
		view, operation, calls, updates, errors, urlBuilds, polls, handlers, document, elements,
		setActive: value => { active = value; },
		setWritable: value => { writable = value; },
		setOverview: value => { overviewResult = value; },
	};
}

async function testSettingsAvailability() {
	const legacy = loadOverview();
	const original = legacy.handlers.get_settings;
	const path = '/usr/share/legacy-agh';
	legacy.handlers.get_settings = () => ({ ...original(), work_dir: path });
	await legacy.view.render(await legacy.view.load());
	const options = legacy.view.settingsMap.sections[1].options;
	const enable = options.find(o => o.name === 'enabled');
	const directory = options.find(o => o.name === 'work_dir');
	let enabled = '1', checked;
	enable.formvalue = () => enabled;
	directory.triggerValidation = section => { checked = directory.validate(section, path); };
	assert.notEqual(directory.validate('config', path), true);
	enabled = '0';
	enable.onchange(null, 'config');
	assert.equal(checked, true, 'disabling must revalidate the unchanged legacy directory');
	assert.notEqual(directory.validate('config', '/usr/share/replacement'), true);
	enabled = '1';
	enable.onchange(null, 'config');
	assert.notEqual(checked, true);

	for (const invalid of [ () => ({ error: 'Missing settings' }), () => { throw new Error('Unavailable'); },
		...[ null, 0, '0', '1', [] ].map(passwall_sync => () => ({ ...original(), passwall_sync })),
		...[ null, '', false, [] ].map(memory_writeback_interval => () => ({ ...original(), memory_writeback_interval })) ]) {
		const state = loadOverview();
		state.handlers.get_settings = invalid;
		await state.view.render(await state.view.load());
		await state.view.handleSaveApply();
		await state.view.openCredentialsDialog();
		assert.equal(state.view.settingsMap, null);
		assert.equal(state.view.committedSettings, null);
		assert.ok(state.elements.some(el => el.child === 'Retry'));
		assert.ok(state.elements.some(el => el.child === 'Running'));
		assert.deepEqual([ ...new Set(state.calls) ], [ 'get_settings', 'get_overview', 'get_version' ]);
		state.setOverview({ status: { running: true, pending_uci: true } });
		await state.view.statusPollCallback();
		assert.equal(state.elements.find(el => el.child?.startsWith?.('Pending UCI changes')).hidden, false);
	}
}

async function testSettingsDraft() {
	const state = loadOverview();
	const root = await state.view.render(await state.view.load());
	const map = state.view.settingsMap;
	const fields = { ...map.initialData.config, ...map.initialData.luci };
	map.lookupOption = (name, section) => {
		assert.equal(section, 'config');
		return [ { getUIElement: () => ({ getValue: () => fields[name] }) } ];
	};
	const count = state.calls.length;
	root.attrs.change();
	assert.equal(state.view.pageScope.dirty, false);
	fields.memory_writeback_interval = '123';
	root.attrs.input();
	assert.equal(state.view.pageScope.dirty, true);
	assert.equal(state.view.settingsDraft.hidden, false);
	fields.verbose = '1';
	fields.memory_writeback_interval = '60';
	root.attrs.change();
	assert.equal(state.view.pageScope.dirty, true, 'reverting one control does not clear another draft');
	fields.verbose = '0';
	root.attrs.change();
	assert.equal(state.view.pageScope.dirty, false);
	assert.equal(state.view.settingsDraft.hidden, true);
	fields.passwall_sync = '0';
	root.attrs.change();
	assert.equal(state.view.pageScope.dirty, true);
	assert.equal(state.calls.length, count, 'detect drafts locally without validating, parsing or reloading');
	await state.view.statusPollCallback();
	assert.equal(state.view.pageScope.dirty, true, 'status refreshes keep protecting settings');
}

async function testMonitorWarning() {
	const state = loadOverview();
	const status = { ...memoryStatus, monitor_unavailable: true, querylog_paused: true, pending_uci: true };
	state.setOverview({ status });
	await state.view.render(await state.view.load());
	const monitor = state.elements.find(el => el.child?.startsWith?.('Service monitoring is impaired.'));
	const pending = state.elements.find(el => el.child?.startsWith?.('Pending UCI changes'));
	const service = state.elements.find(el => el.tag === 'span' && el.child?.tag === 'span');
	assert.equal(monitor.hidden, false);
	assert.equal(pending.hidden, false);
	assert.match(service.child.child, /^Running, query log protection paused/);

	const poll = state.view.statusPollCallback;
	state.setOverview({ status: { ...status, querylog_paused: false } });
	await poll();
	assert.equal(service.child.child, 'Running', 'a monitor failure must not imply that the core stopped');
	assert.equal(monitor.hidden, false);
	state.setOverview({ status: { ...status, monitor_unavailable: false } });
	await poll();
	assert.equal(monitor.hidden, true);
	assert.equal(pending.hidden, false);
	assert.match(service.child.child, /^Running, query log protection paused/);

	const old = deferred();
	state.handlers.get_overview = cached => cached ? old.promise : { status };
	const beforeRecovery = poll();
	await poll(true);
	assert.equal(monitor.hidden, false);
	old.resolve({ status: memoryStatus });
	await beforeRecovery;
	assert.equal(monitor.hidden, false, 'an older healthy poll must not dismiss a fresh warning');
	state.handlers.get_overview = () => ({ status: memoryStatus });
	await poll();
	assert.equal(monitor.hidden, true, 'a healthy reply omits the monitor flag');
	assert.equal(pending.hidden, true);
	assert.equal(service.child.child, 'Running');
}

async function testCredentialPolling() {
	for (const result of [ { state: 'done', ok: true }, { state: 'done', ok: false },
		{ state: 'done', ok: false, indeterminate: true } ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		state.calls.length = 0;
		const started = deferred();
		const job = deferred();
		const failures = [];
		Object.assign(state.operation, {
			start: () => ({}), success() {}, failure: message => failures.push(message),
			waitForJob() { started.resolve(); return job.promise; },
		});
		state.handlers.set_credentials = () => ({ accepted: true, token: 'b'.repeat(32) });
		const change = state.view.changeCredentials({ username: 'admin', sha256: 'a'.repeat(64) },
			{ value: 'operator' }, { value: '' }, { value: '' }, { style: {} });
		await started.promise;
		assert.equal(state.view.credentialsPreparing, true, 'credential worker waiting must retain the existing action guard');
		await state.view.statusPollCallback();
		await state.view.statusPollCallback();
		assert.deepEqual(state.calls, [ 'set_credentials' ], 'two ticks during a credential job must issue no overview RPC');
		job.resolve(result);
		await change;
		assert.equal(state.view.credentialsPreparing, false, 'completion must release the action guard');
		assert.deepEqual(state.calls, [ 'set_credentials', 'get_overview' ],
			'success and failure must refresh measured status exactly once after releasing the guard');
		assert.equal(failures.length, result.ok ? 0 : 1);
		assert.equal(state.view.credentialsUncertain === true, result.indeterminate === true);
	}
}

function managementContainer(state) {
	return state.elements.find(node => node.tag === 'span' &&
		node.attrs?.class === 'adguardhome-management');
}

async function testUnavailableStatus() {
	for (const initial of [ 'running', 'stopped', 'request-failure', 'invalid-response' ]) {
		const state = loadOverview();
		const failedRequest = () => { throw new Error('temporary RPC failure'); };
		if (initial === 'request-failure')
			state.handlers.get_overview = failedRequest;
		else if (initial === 'invalid-response')
			state.setOverview({});
		else
			state.setOverview({
				status: { ...memoryStatus, running: initial === 'running', memory_active: initial === 'running' },
				config: { dns_port: 53335, web: { scheme: 'http', host: null, port: 3000 } },
			});
		await state.view.render(await state.view.load());
		const [ service, storage ] = state.elements.filter(node =>
			node.tag === 'span' && node.child?.tag === 'span');
		const management = managementContainer(state);
		if (initial === 'request-failure' || initial === 'invalid-response') {
			assert.equal(service.child.child, 'Unavailable', 'the initial render must not invent a stopped state');
			assert.equal(storage.child.child, 'Unavailable');
		}
		const committed = state.view.committedSettings;
		const draft = state.view.settingsMap.initialData;
		draft.config.work_dir = '/etc/AdGuardHome-draft';
		state.handlers.get_overview = failedRequest;
		await state.view.statusPollCallback();
		assert.equal(service.child.child, 'Unavailable', `${initial}: a failed query is not a stopped core`);
		assert.equal(storage.child.child, 'Unavailable', `${initial}: a failed query cannot report persistent storage`);
		assert.equal(management.child.attrs.disabled, 'disabled');
		assert.equal(management.child.child, 'Open Web Interface');
		state.updates.length = 0;
		await state.view.statusPollCallback();
		assert.equal(state.updates.length, 0, 'repeated failures must not redraw an unchanged unknown state');
		state.handlers.get_overview = () => ({
			status: memoryStatus,
			config: { dns_port: 5354, web: { scheme: 'https', host: 'adg.example', port: 10443 } },
		});
		await state.view.statusPollCallback();
		assert.equal(service.child.child, 'Running');
		assert.equal(storage.child.child, 'Memory');
		assert.equal(management.child.attrs.href, 'https://adg.example:10443/');
		assert.equal(management.child.child, 'Open Web Interface');
		assert.equal(state.polls.size, 1, 'the existing timer must recover without another polling mechanism');
		assert.equal(state.view.committedSettings, committed);
		assert.equal(draft.config.work_dir, '/etc/AdGuardHome-draft', 'status failure/recovery must preserve unsaved settings');
		state.handlers.get_overview = () => ({ status: { running: true, querylog_paused: true } });
		await state.view.statusPollCallback();
		assert.match(service.child.child, /query log protection paused/);
		state.handlers.get_overview = () => ({ status: { running: true } });
		await state.view.statusPollCallback();
		assert.equal(service.child.child, 'Running');
	}
}

async function testManagementURLValidation() {
	const state = loadOverview();
	await state.view.render(await state.view.load());
	const management = managementContainer(state);
	for (const web of [
		{ scheme: 'javascript', host: null, port: 3000 },
		{ scheme: 'http', host: null, port: 0 },
		{ scheme: 'http', host: null, port: 65536 },
		{ scheme: 'http', host: null, port: true },
		{ scheme: 'http', host: null, port: '0x50' },
		{ scheme: 'https', host: [ 'adg.example' ], port: 443 },
		{ scheme: 'http', host: 'another.example', port: 3000 },
		{ scheme: 'https', host: null, port: 443 },
		...[ 'bad/host', 'a..b', '127.1', '0177.1', '0x7f000001' ].map(host => ({ scheme: 'https', host, port: 443 })),
	]) {
		state.setOverview({ status: { running: true }, config: { web } });
		await state.view.statusPollCallback();
		assert.equal(management.child.attrs.disabled, 'disabled', JSON.stringify(web));
	}
	state.setOverview({ status: { running: true }, config: { web: { scheme: 'https', host: 'ADG.EXAMPLE.', port: '443' } } });
	await state.view.statusPollCallback();
	assert.equal(management.child.attrs.href, 'https://adg.example./',
		'normalized endpoints must retain URL assignment checks and valid default ports');
}

async function testDnsAndWritebackAvailability() {
	const state = loadOverview();
	await state.view.render(await state.view.load());
	const button = state.view.memoryWritebackButton;
	assert.equal(button.child, 'Write back now');
	assert.equal(button.disabled, true, 'persistent storage cannot be manually written back');
	const options = state.view.settingsMap.sections[1].options;
	const sync = options.find(o => o.name === 'passwall_sync');
	assert.deepEqual(Array.from(sync.dependency), [ 'json.config.redirect', 'dnsmasq-upstream' ]);
	assert.equal(sync.ucisection, 'luci');
	assert.equal(sync.retain, true);
	assert.equal(sync.rmempty, false);
	assert.equal(sync.default, '1');
	assert.equal(state.view.settingsMap.initialData.luci.passwall_sync, '1', 'legacy settings default to automatic sync');
	const option = options.find(option => option.name === '_memory_writeback');
	assert.deepEqual(Array.from(option.dependency), [ 'json.config.run_from_memory', '1' ]);
	assert.equal(options.indexOf(option), options.findIndex(option => option.name === 'memory_writeback_interval') + 1);
	const grid = state.elements.find(node => node.tag === 'dl');
	const dns = grid.child.find(row => row.child[0].child === 'DNS integration').child[1].child;
	for (const [value, text] of [ [ 'ready', 'Ready' ], [ 'pending', 'Not ready' ],
		[ 'none', 'Not required' ], [ 'unknown', 'Unavailable' ], [ 'invalid', 'Unavailable' ] ]) {
		state.setOverview({ status: { ...memoryStatus, dns_integration: value } });
		await state.view.statusPollCallback();
		assert.equal(dns.child.child, text);
		assert.equal(button.disabled, false);
	}
	state.setOverview({ status: { running: false, dns_integration: 'disabled' } });
	await state.view.statusPollCallback();
	assert.equal(dns.child.child, 'Disabled, DNS not managed');
	state.setOverview({ status: { running: false, dns_integration: 'disabled', passwall_pending: true } });
	await state.view.statusPollCallback();
	assert.match(dns.child.child, /refresh pending/);
	for (const status of [ { ...memoryStatus, running: false }, localStatus, { ...memoryStatus, memory_requested: false },
		{ ...memoryStatus, active_work_dir: null }, { ...memoryStatus, active_work_dir: localDir }, {} ]) {
		state.setOverview({ status });
		await state.view.statusPollCallback();
		assert.equal(button.disabled, true, 'write-back needs a running core and a verified, configured RAM generation');
	}
	state.setOverview({ status: memoryStatus });
	await state.view.statusPollCallback();
	state.setWritable(false);
	state.view.updateMemoryWritebackButton();
	assert.equal(button.disabled, true, 'read-only sessions cannot request write-back');
	state.setWritable(true);
	state.view.settingsSubmission = Promise.resolve();
	state.view.updateMemoryWritebackButton();
	assert.equal(button.disabled, true, 'settings Apply temporarily disables write-back');
	state.view.settingsSubmission = null;
	state.view.memoryWritebackBusy = true;
	state.calls.length = 0;
	await state.view.statusPollCallback();
	assert.deepEqual(state.calls, [], 'write-back pauses the existing status poll without adding a timer');
}

async function testWritebackClickUncertainty() {
	const state = loadOverview();
	state.setOverview({ status: memoryStatus });
	await state.view.render(await state.view.load());
	Object.assign(state.operation, { start() {}, failure() {} });
	state.handlers.memory_writeback = () => { throw new Error('response lost'); };
	state.handlers.get_overview = () => new Promise(() => {});
	const button = state.view.memoryWritebackButton;
	button.attrs.click({ currentTarget: button });
	await new Promise(setImmediate);
	assert.equal(state.view.memoryWritebackUncertain, true);
	assert.equal(button.disabled, true,
		'the rendered click handler must preserve unknown-outcome disabling, without waiting for the next overview reply');
	await button.attrs.click({ currentTarget: button });
	assert.equal(state.calls.filter(method => method === 'memory_writeback').length, 1);

	const versionState = loadOverview();
	const text = '<img src=x onerror=alert(1)> & text';
	versionState.handlers.get_version = () => ({ version: text, plugin_version: text });
	const root = await versionState.view.render(await versionState.view.load());
	assert.deepEqual(Array.from(root.child[2].child), [ `Plugin version: ${text} · Core version: ${text} `, versionState.view.settingsDraft ],
		'version strings must remain literal text instead of LuCI HTML children');
}

async function testApplyRefresh() {
	async function settlesWithoutRefresh(promise) {
		let timeout;
		try {
			return await Promise.race([ promise, new Promise((_resolve, reject) => {
				timeout = setTimeout(() => reject(new Error('Apply waited for the extra status refresh')), 500);
			}) ]);
		} finally {
			clearTimeout(timeout);
		}
	}
	for (const kind of [ 'success', 'rejected', 'rpc-failure', 'rejected-refresh-failure', 'callback-failure', 'inactive', 'hidden' ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		state.calls.length = 0;
		const callback = state.view.statusPollCallback;
		const submission = deferred();
		const refreshReply = deferred();
		const result = { applied: true };
		const failure = new Error('original settings failure');
		let submits = 0;
		let refreshes = 0;
		let refreshCompletion;
		let refreshCallback = callback;
		state.view.submitSettings = () => { submits++; return submission.promise; };
		state.handlers.get_overview = () => {
			refreshes++;
			assert.equal(state.view.settingsSubmission, null, 'release the submission before refreshing status');
			return refreshReply.promise;
		};
		if (kind === 'callback-failure') {
			refreshCallback = async () => {
				refreshes++;
				assert.equal(state.view.settingsSubmission, null);
				throw new Error('status rendering failed');
			};
		}
		state.view.statusPollCallback = force => {
			assert.equal(force, true, 'post-apply refresh must bypass the poll cache');
			refreshCompletion = refreshCallback(force);
			return refreshCompletion;
		};

		const applying = state.view.handleSaveApply();
		assert.equal(state.view.settingsMap.root.inert, true, 'keyboard focus must not escape into fields during Apply');
		assert.equal(state.view.handleSaveApply(), submission.promise,
			'clicking Apply twice must reuse the same submission');
		await callback();
		assert.deepEqual(state.calls, [], 'routine status polling must pause during the settings transaction');
		assert.equal(state.polls.size, 1, 'pausing for Apply must not unregister the normal timer');
		if (kind === 'inactive')
			state.setActive(false);
		if (kind === 'hidden')
			state.document.hidden = true;
		if (kind.startsWith('rejected'))
			submission.reject(failure);
		else
			submission.resolve(result);
		if (kind.startsWith('rejected'))
			await assert.rejects(settlesWithoutRefresh(applying), error => error === failure,
				'the refresh must preserve the original rejected settings result without delaying it');
		else
			assert.equal(await settlesWithoutRefresh(applying), result,
				'a pending status refresh must not delay or replace the settings result');
		if (kind !== 'inactive' && kind !== 'hidden') {
			assert.equal(state.view.settingsSubmission, null);
			state.view.settingsMap.initialData.config.work_dir = '/mnt/storage/AdGuardHome-new-draft';
			if (kind === 'rpc-failure' || kind === 'rejected-refresh-failure')
				refreshReply.reject(new Error('status RPC failed after Apply'));
			else
				refreshReply.resolve({
					status: memoryStatus,
					config: { dns_port: 5354, web: { scheme: 'https', host: 'adg.example', port: 10443 } },
				});
		}
		if (refreshCompletion)
			await refreshCompletion.catch(() => {});
		assert.equal(submits, 1, 'post-apply refresh must never start a second settings transaction');
		assert.equal(state.view.settingsSubmission, null);
		assert.equal(state.view.settingsMap.root.inert, false, 'release the form on success, rejection and navigation');
		assert.equal(refreshes, kind === 'inactive' || kind === 'hidden' ? 0 : 1,
			'each visible, active completion must refresh status exactly once');
		if (refreshes) {
			assert.equal(state.view.settingsMap.initialData.config.work_dir,
				'/mnt/storage/AdGuardHome-new-draft', 'the status refresh must preserve a newly edited draft');
		}
		assert.ok(state.calls.every(method => method === 'get_overview'),
			'the extra refresh must not reload or write the full settings form');
		assert.equal(state.errors.length,
			[ 'rpc-failure', 'rejected-refresh-failure', 'callback-failure' ].includes(kind) ? 1 : 0);
		if (kind === 'hidden') {
			state.document.hidden = false;
			refreshReply.resolve({ status: { running: true }, config: { dns_port: 5354 } });
			await callback();
			assert.equal(refreshes, 1, 'the retained regular timer must refresh after returning to the visible page');
		}
	}

	for (const arrival of [ 'during-apply', 'after-refresh' ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		const callback = state.view.statusPollCallback;
		const oldReply = deferred();
		const submission = deferred();
		let refreshCompletion;
		state.handlers.get_overview = () => oldReply.promise;
		const oldPoll = callback();
		state.view.submitSettings = () => submission.promise;
		const applying = state.view.handleSaveApply();
		if (arrival === 'during-apply') {
			oldReply.resolve({ status: { running: false }, config: { dns_port: 53 } });
			await oldPoll;
			assert.equal(state.updates.length, 0, 'a pre-Apply status reply must not render during the transaction');
		}
		state.view.statusPollCallback = force => {
			assert.equal(force, true);
			refreshCompletion = callback(force);
			return refreshCompletion;
		};
		state.handlers.get_overview = () => ({
			status: memoryStatus,
			config: { dns_port: 5354 },
		});
		submission.resolve();
		await applying;
		await refreshCompletion;
		assert.ok(state.updates.some(update => update.value === '5354'),
			'the immediate completion refresh must display the final live state');
		if (arrival === 'after-refresh') {
			assert.equal(state.view.settingsSubmission, null);
			const currentUpdates = state.updates.length;
			oldReply.resolve({ status: { running: false }, config: { dns_port: 53 } });
			await oldPoll;
			assert.equal(state.updates.length, currentUpdates,
				'a pre-Apply request arriving after the final refresh must not overwrite the new state');
		}
	}
}

async function testOverlappingStatusRequests() {
	const state = loadOverview();
	await state.view.render(await state.view.load());
	const poll = state.view.statusPollCallback;
	const old = deferred(), fresh = deferred(), requests = [];
	state.handlers.get_overview = cached => {
		requests.push(cached);
		return cached ? old.promise : fresh.promise;
	};
	const first = poll();
	const duplicate = poll();
	assert.deepEqual(requests, [ true ], 'timer ticks must not stack');
	await duplicate;
	const refresh = poll(true);
	old.resolve({ status: { running: false } });
	await first;
	const late = poll();
	assert.deepEqual(requests, [ true, false ], 'a late poll cannot release the newer refresh guard');
	await late;
	assert.equal(state.updates.length, 0);
	fresh.resolve({ status: { running: true }, config: { dns_port: 53336 } });
	await refresh;
	assert.ok(state.updates.some(update => update.value === '53336'));
	await poll();
	assert.deepEqual(requests, [ true, false, true ]);
}

async function testBackgroundCompletion() {
	const state = loadOverview();
	await state.view.render(await state.view.load());
	const requests = [], stale = deferred(), fresh = deferred();
	state.handlers.get_overview = cache => {
		requests.push(cache);
		return cache ? stale.promise : fresh.promise;
	};
	const poll = state.view.statusPollCallback();
	state.document.hidden = true;
	state.view.submitSettings = async () => {};
	await state.view.handleSaveApply();
	stale.resolve({ status: { running: false }, config: { dns_port: 53 } });
	await poll;
	assert.deepEqual(state.updates, [], 'a pre-write status response must not render after a backgrounded Apply');
	assert.deepEqual(requests, [ true ], 'background completion must not start a new poll');
	state.document.hidden = false;
	state.document.dispatchEvent(new Event('visibilitychange'));
	await state.view.statusPollCallback();
	assert.deepEqual(requests, [ true, false ], 'returning to the page issues one uncached refresh');
	fresh.resolve({ status: memoryStatus, config: { dns_port: 5354 } });
	await new Promise(resolve => setImmediate(resolve));
	assert.equal(state.view.memoryWritebackAvailable, true);
	state.document.dispatchEvent(new Event('visibilitychange'));
	assert.deepEqual(requests, [ true, false ], 'routine foreground events must not trigger unnecessary polls');
}

async function testForceOnce() {
	for (const outcome of [ 'success', 'invalid', 'rejected', 'left', 'detached' ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		const target = { isConnected: true, mode: '1', setValue(value) { this.mode = value; } };
		const submission = deferred(), modes = [];
		state.view.submitSettings = force => {
			modes.push(force);
			return submission.promise;
		};
		const applying = state.view.handleSaveApply({ currentTarget: target }, target.mode);
		const duplicate = state.view.handleSaveApply({ currentTarget: target }, target.mode);
		assert.deepEqual(modes, [ true ]);
		assert.equal(target.mode, '1', 'retain the busy selection during this transaction');
		if (outcome === 'left') state.setActive(false);
		if (outcome === 'detached') target.isConnected = false;
		submission.resolve(outcome === 'invalid' ? false : outcome === 'success' ? true : undefined);
		await Promise.all([ applying, duplicate ]);
		if (outcome === 'left' || outcome === 'detached') {
			assert.equal(target.mode, '1', 'do not modify obsolete footer controls');
			continue;
		}
		assert.equal(target.mode, '0', 'force restart applies to a single attempt');
		await state.view.handleSaveApply({ currentTarget: target }, target.mode);
		assert.deepEqual(modes, [ true, false ], 'a second plain click must use ordinary apply');
	}
}

async function testSettingsResetLock() {
	const state = loadOverview();
	await state.view.render(await state.view.load());
	const map = state.view.settingsMap;
	const reading = deferred(), resetting = deferred(), applying = deferred();
	const saved = state.handlers.get_settings();
	const updated = { ...saved, memory_writeback_interval: 120, revision: 'c'.repeat(64) };
	state.handlers.get_settings = () => reading.promise;
	state.calls.length = 0;
	let loads = 0, submits = 0;
	Object.assign(map, {
		data: { set() {} },
		async load() { loads++; },
		reset() { return resetting.promise; },
	});
	state.view.submitSettings = () => { submits++; return applying.promise; };
	state.view.setSettingsDraft(true);
	const reset = state.view.handleReset();
	assert.equal(map.root.inert, true, 'Reset also replaces the fields');
	const blocked = state.view.handleSaveApply();
	await state.view.handleReset();
	assert.equal(submits, 0, 'do not submit the JSON model while it is being redrawn');
	assert.deepEqual(state.calls, [ 'get_settings' ], 'a slow Reset must not overlap another read or write');
	assert.equal(loads, 0, 'keep the draft intact until the response is validated');
	assert.equal(state.view.pageScope.dirty, true);
	reading.resolve(updated);
	await new Promise(resolve => setImmediate(resolve));
	assert.equal(map.root.inert, true);
	assert.equal(state.view.committedSettings.revision, saved.revision);
	await state.view.handleReset();
	assert.equal(loads, 1, 'ignore repeated Reset during a redraw');
	resetting.resolve();
	await Promise.all([ reset, blocked ]);
	assert.equal(map.root.inert, false);
	assert.equal(state.view.committedSettings.revision, updated.revision);
	assert.equal(state.view.committedSettings.memoryWritebackInterval, 120);
	assert.equal(state.view.pageScope.dirty, false, 'Reset clears the warning after the form redraws');
	const apply = state.view.handleSaveApply(null, '1');
	assert.equal(map.root.inert, true, 'Force Apply must lock the form through the redraw');
	await state.view.handleReset();
	assert.equal(submits, 1);
	assert.equal(loads, 1, 'Reset must not overwrite candidate fields during Apply');
	applying.resolve();
	await apply;
	assert.equal(map.root.inert, false);
	const failures = [];
	state.operation.failure = message => failures.push(message);
	state.handlers.get_settings = () => saved;
	map.reset = async () => { throw new Error('redraw failed'); };
	state.view.setSettingsDraft(true);
	await state.view.handleReset();
	assert.equal(state.view.pageScope.dirty, true, 'do not clear the warning on failed Reset');
	assert.equal(state.view.settingsSubmission, null, 'a failed Reset must release the form');
	assert.match(failures[0], /Unable to reset the settings form: redraw failed/);
	assert.equal(state.view.committedSettings.revision, updated.revision);
	state.handlers.get_settings = () => { throw new Error('offline'); };
	await state.view.handleReset();
	assert.match(failures[1], /Unable to reset the settings form: offline/);
	assert.equal(map.root.inert, false);
	assert.equal(state.view.committedSettings.revision, updated.revision);
	assert.equal(loads, 2);
	state.setActive(false);
	await state.view.handleReset();
	await state.view.handleSaveApply();
	assert.equal(submits, 1);
	assert.equal(loads, 2);
}

async function testResetNavigation() {
	for (const phase of [ 'read', 'load', 'redraw' ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		const pending = deferred(), map = state.view.settingsMap;
		const original = state.view.committedSettings;
		const next = { ...state.handlers.get_settings(), enabled: false, revision: 'd'.repeat(64) };
		let redraws = 0, failures = 0, writes = 0;
		state.operation.failure = () => failures++;
		state.handlers.get_settings = () => phase === 'read' ? pending.promise : next;
		map.data = { set() { writes++; } };
		map.load = async () => { if (phase === 'load') await pending.promise; };
		map.reset = async () => { redraws++; await pending.promise; };
		const resetting = state.view.handleReset();
		await new Promise(resolve => setImmediate(resolve));
		state.setActive(false);
		pending.resolve(next);
		await resetting;
		assert.equal(state.view.committedSettings, original);
		assert.equal(writes > 0, phase !== 'read');
		assert.equal(redraws, phase === 'redraw' ? 1 : 0);
		assert.equal(failures, 0);
		assert.equal(map.root.inert, false);
	}
}

async function testSettingsResultReuse() {
	for (const changed of [ false, true ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		const map = state.view.settingsMap;
		const data = map.initialData;
		if (changed) {
			Object.assign(data.config, { enabled: '0', work_dir: '/mnt/storage/agh', verbose: '1' });
			Object.assign(data.luci, { redirect: 'none', passwall_sync: '0', run_from_memory: '1', memory_writeback_interval: '0' });
		}
		const committedData = JSON.parse(JSON.stringify(data));
		let cachedValues, renderedValues = JSON.parse(JSON.stringify(data));
		Object.assign(map, {
			data: {
				get: (_config, section, option) => data[section][option],
				set: (_config, section, option, value) => { data[section][option] = value; },
			},
			checkDepends() {},
			async parse() {
				for (const section of [ 'config', 'luci' ])
					Object.assign(data[section], renderedValues[section]);
			},
			async load() { cachedValues = JSON.parse(JSON.stringify(data)); },
			async reset() { renderedValues = JSON.parse(JSON.stringify(cachedValues)); },
		});
		const revision = (changed ? 'b' : 'a').repeat(64);
		const submittedRevisions = [];
		state.handlers.set_settings = (...args) => {
			submittedRevisions.push(args[6]);
			assert.equal(args[8], !changed, 'the stored sync preference must survive a hidden control and Reset');
			assert.equal(args[7], false, 'direct settings submissions must default to ordinary Apply');
			assert.deepEqual(args.slice(0, 6), [ data.config.enabled === '1', data.config.work_dir,
				data.config.verbose === '1', data.luci.redirect, data.luci.run_from_memory === '1',
				Number(data.luci.memory_writeback_interval) ]);
			return { accepted: true, token: 'c'.repeat(32) };
		};
		state.handlers.get_settings_update = () => ({ state: 'done', ok: true, revision });
		state.handlers.get_settings = () => assert.fail('successful Apply must reuse its verified candidate');
		Object.assign(state.operation, {
			start: () => ({}), success() {}, failure: message => assert.fail(message),
			waitForJob(status, token, _scope, _messages, _error, delays) {
				assert.equal(delays.reduce((sum, delay) => sum + delay, 0), 6400);
				assert.ok(delays.length <= 11 && delays.every(ms => ms >= 200));
				return status(token);
			},
		});
		state.calls.length = 0;
		state.view.setSettingsDraft(changed);
		await state.view.submitSettings();
		assert.equal(state.view.pageScope.dirty, false, 'successful Apply clears the draft warning');
		assert.deepEqual(renderedValues, committedData);
		state.handlers.get_settings = () => ({
			enabled: committedData.config.enabled === '1', work_dir: committedData.config.work_dir,
			verbose: committedData.config.verbose === '1', redirect: committedData.luci.redirect,
			passwall_sync: committedData.luci.passwall_sync === '1',
			run_from_memory: committedData.luci.run_from_memory === '1',
			memory_writeback_interval: Number(committedData.luci.memory_writeback_interval), revision,
		});
		data.config.work_dir = '/etc/unsaved-draft';
		data.luci.memory_writeback_interval = '123';
		data.luci.passwall_sync = changed ? '1' : '0';
		await state.view.handleReset();
		assert.deepEqual(JSON.parse(JSON.stringify(data)), committedData);
		assert.deepEqual(renderedValues, committedData, 'Reset must reload the newly committed form baseline');
		await state.view.submitSettings();
		assert.deepEqual(submittedRevisions, [ 'a'.repeat(64), revision ]);
		assert.deepEqual(state.calls, [ 'set_settings', 'get_settings_update', 'get_settings', 'set_settings', 'get_settings_update' ]);
	}
}

async function testRejectedSettingsRetry() {
	for (const failure of [ 'validation', 'interval', 'busy' ]) {
		const state = loadOverview();
		await state.view.render(await state.view.load());
		const map = state.view.settingsMap;
		const data = map.initialData;
		const baseline = JSON.parse(JSON.stringify(data));
		const widgets = JSON.parse(JSON.stringify(data));
		let attempt = 0;
		Object.assign(map, {
			data: {
				get: (_config, section, option) => data[section][option],
				set: (_config, section, option, value) => { data[section][option] = value; },
			},
			checkDepends() {},
			async parse() {
				attempt++;
				// LuCI Value/ListValue compare with the last load(), not the
				// partially written JSONMap left behind by a failed parse.
				for (const section of [ 'config', 'luci' ])
					for (const [ option, value ] of Object.entries(widgets[section]))
						if (value !== baseline[section][option])
							data[section][option] = value;
				if (attempt === 1 && failure === 'validation')
					throw new Error('invalid second field');
				if (attempt === 1 && failure === 'interval')
					data.luci.memory_writeback_interval = '-1';
			},
		});
		const submitted = [];
		state.handlers.set_settings = (...args) => {
			submitted.push(args);
			return { error: 'already in progress' };
		};
		const failures = [];
		Object.assign(state.operation, { start() {}, failure(message) { failures.push(message); } });
		widgets.config.work_dir = '/mnt/wrong';
		widgets.luci.redirect = 'redirect';
		state.view.setSettingsDraft(true);
		state.calls.length = 0;
		await state.view.handleSaveApply(null, failure === 'interval' ? '1' : '0');
		assert.equal(submitted.length, failure === 'busy' ? 1 : 0);
		assert.deepEqual(state.calls, failure === 'busy' ? [ 'set_settings', 'get_overview' ] : [],
			'only a submission sent to the router needs a status refresh');
		assert.equal(state.view.settingsSubmission, null);
		assert.equal(map.root.inert, false);
		assert.match(failures[0], failure === 'validation' ? /invalid second field/ :
			failure === 'interval' ? /interval is invalid/ : /already in progress/);
		assert.equal(widgets.config.work_dir, '/mnt/wrong', 'a rejected draft must remain editable');
		assert.equal(state.view.pageScope.dirty, true, 'a rejected draft must stay protected');
		widgets.config.work_dir = baseline.config.work_dir;
		widgets.luci.redirect = baseline.luci.redirect;
		widgets.config.verbose = '1';
		await state.view.submitSettings();
		assert.deepEqual(submitted.at(-1).slice(0, 6),
			[ true, baseline.config.work_dir, true, baseline.luci.redirect, false, 60 ],
			`${failure}: revert visible fields and retry without resubmitting hidden values`);
	}
}

async function main() {
	const fresh = loadOverview(true);
	await fresh.view.render(await fresh.view.load());
	assert.equal(fresh.calls.filter(call => call === 'get_overview').length, 1,
		'starting an idle LuCI poll queue must reuse the initial overview');
	fresh.calls.length = 0;
	await fresh.view.statusPollCallback();
	assert.deepEqual(fresh.calls, [ 'get_overview' ], 'the first scheduled tick must still poll');

	const state = loadOverview();
	const initial = await state.view.load();
	assert.deepEqual(state.calls.sort(), [ 'get_overview', 'get_settings', 'get_version' ]);
	assert.equal(initial[1].status.running, true);
	assert.equal(initial[1].config.dnsPort, 53335);
	const root = await state.view.render(initial);
	assert.equal(root.attrs.class, 'adguardhome-view');
	assert.equal(root.child[0].tag, 'link');
	assert.equal(root.child[0].attrs.href, '/luci-static/resources/adguardhome/style.css?v=mock');
	const statusGrid = state.elements.find(node => node.tag === 'dl' &&
		node.attrs.class === 'adguardhome-status-grid');
	assert.equal(statusGrid.child.length, 7, 'the overview must include both directories');
	assert.deepEqual(Array.from(statusGrid.child, row => row.child[0].child),
		[ 'Service status', 'Storage mode', 'Persistent directory', 'Active working directory', 'Listening port', 'DNS integration', '' ]);
	const persistent = statusGrid.child[2].child[1].child;
	const active = statusGrid.child[3].child[1].child;
	assert.equal(persistent.child[0], localDir);
	assert.equal(active.child[0], localDir);
	assert.equal(root.child[3], state.view.settingsFeedback);
	assert.equal(root.child[3].attrs.role, 'status');
	assert.equal(root.child[2].attrs.class, 'adguardhome-version adguardhome-help',
		'the core version must follow the rendered form instead of occupying the overview card');
	assert.deepEqual(Array.from(root.child[2].child), [ 'Plugin version: 3.0.0-r5 · Core version: v0.107.76 ', state.view.settingsDraft ],
		'version output must use LuCI text children, not scalar HTML content');
	assert.equal(state.urlBuilds.length, 1, 'rendering must reuse the already validated management URL');
	assert.equal(state.polls.size, 1);
	const callback = state.view.statusPollCallback;
	const committed = state.view.committedSettings;
	const draft = state.view.settingsMap.initialData;
	draft.config.work_dir = '/mnt/storage/AdGuardHome-draft';
	const management = managementContainer(state);
	assert.ok(management);
	const initialLink = management.child;
	assert.equal(initialLink.attrs.href, 'http://router.example:3000/');
	assert.equal(initialLink.child, 'Open Web Interface',
		'the overview must display only the management action, not its target URL');
	assert.match(initialLink.attrs.class, /adguardhome-action-button/);
	assert.equal(initialLink.attrs.rel, 'noopener noreferrer');
	assert.equal(initialLink.attrs.referrerpolicy, 'no-referrer');
	state.document.activeElement = initialLink;
	state.calls.length = 0;
	await callback();
	assert.deepEqual(state.calls, [ 'get_overview' ], 'unchanged displays must still query fresh RPC state');
	assert.equal(state.updates.length, 0, 'the initial display must seed the per-field comparison');
	assert.equal(management.child, initialLink);
	assert.equal(state.document.activeElement, initialLink, 'unchanged management links must retain keyboard focus');

	state.calls.length = 0;
	state.document.hidden = true;
	await callback();
	assert.deepEqual(state.calls, [], 'hidden overview pages must skip routine RPC polling');
	assert.equal(state.updates.length, 0);
	assert.equal(state.polls.size, 1, 'visibility changes must retain the next scheduled poll');
	state.document.hidden = false;
	state.setOverview({
		status: memoryStatus,
		config: { dns_port: '5353', web: { scheme: 'https', host: 'adg.example', port: 10443 } },
	});
	await callback();
	assert.deepEqual(state.calls, [ 'get_overview' ],
		'each overview poll must issue only one combined status/config RPC');
	assert.equal(state.updates.length, 3, 'the unchanged running status must retain its node');
	assert.equal(state.updates[0].value.child, 'Memory');
	assert.equal(active.textContent, ramDir);
	assert.equal(persistent.child[0], localDir);
	assert.equal(state.updates[1].value, '5353', 'DNS display must use the current YAML value');
	assert.equal(state.updates[2].value.attrs.href, 'https://adg.example:10443/');
	assert.equal(state.updates[2].value.child, 'Open Web Interface');
	assert.equal(state.view.committedSettings, committed,
		'polling must not replace the authoritative settings revision snapshot');
	assert.equal(state.view.settingsMap.initialData, draft);
	assert.equal(draft.config.work_dir, '/mnt/storage/AdGuardHome-draft',
		'polling must leave unsaved work directory edits intact');
	const activeLink = management.child;
	state.document.activeElement = activeLink;
	state.updates.length = 0;
	state.calls.length = 0;
	state.setOverview({
		status: { ...memoryStatus, memory_requested: false },
		config: { dns_port: 5353, web: { scheme: 'https', host: 'adg.example', port: 10443 } },
	});
	await callback();
	assert.deepEqual(state.calls, [ 'get_overview' ], 'display comparison must not cache RPC responses');
	assert.equal(state.updates.length, 0, 'raw flag/type changes with identical display values must not redraw');
	assert.equal(management.child, activeLink);
	assert.equal(state.document.activeElement, activeLink);
	state.setOverview({
		status: { ...memoryStatus, memory_requested: false },
		config: { dns_port: 5354, web: { scheme: 'https', host: 'adg.example', port: 10443 } },
	});
	await callback();
	assert.equal(state.updates.length, 1, 'changing only DNS must update only the DNS container');
	assert.equal(state.updates[0].value, '5354');
	assert.equal(management.child, activeLink);
	assert.equal(state.document.activeElement, activeLink, 'unrelated status changes must preserve link focus');
	for (const web of [
		{ scheme: 'https', host: 'new-adg.example', port: 10443 },
		{ scheme: 'https', host: 'new-adg.example', port: 10444 },
		{ scheme: 'http', host: null, port: 10444 },
	]) {
		state.updates.length = 0;
		state.setOverview({
			status: { ...memoryStatus, memory_requested: false },
			config: { dns_port: 5354, web },
		});
		await callback();
		assert.equal(state.updates.length, 1, 'each changed management URL must update only its own container');
		assert.equal(state.updates[0].node, management);
		assert.equal(management.child.attrs.href,
			`${web.scheme}://${web.host ?? 'router.example'}:${web.port}/`);
		assert.equal(management.child.child, 'Open Web Interface',
			'the target URL must remain available only through the management action');
	}
	for (const [status, text, updateCount] of [
		[{ ...localStatus, memory_requested: true }, 'Local storage (memory fallback)', 1],
		[{ ...localStatus, running: false, memory_requested: true }, 'Memory (next start)', 3],
		[{ ...localStatus, running: false }, 'Local storage', 1],
	]) {
		state.updates.length = 0;
		state.setOverview({
			status,
			config: { dns_port: 5354, web: { scheme: 'http', host: null, port: 10444 } },
		});
		await callback();
		assert.equal(state.updates.length, updateCount, 'only changed display fields may update');
		assert.equal(active.textContent, status.running ? localDir : 'Not running');
		assert.ok(state.updates.some(update => update.value.child === text),
			'every memory fallback/pending/persistent transition must remain visible');
	}

	state.updates.length = 0;
	state.setOverview({
		status: { running: 'true', memory_requested: 1, memory_active: null },
		config: { dns_port: 65536, web: { scheme: 'https', host: 'bad/host', port: 443 } },
	});
	await callback();
	assert.equal(state.updates.length, 3, 'an invalid running flag must produce unknown status and storage state');
	assert.equal(state.updates[2].value, 'Unavailable');
	assert.equal(management.child.tag, 'button');
	state.updates.length = 0;
	state.setOverview({
		status: { running: false, memory_requested: false, memory_active: false },
		config: { dns_port: null, web: { scheme: 'https', host: 'adg.example', port: 10443 } },
	});
	await callback();
	assert.equal(state.updates.length, 2, 'a confirmed stopped response must replace the unknown-state messages');
	state.updates.length = 0;
	await callback();
	assert.equal(state.updates.length, 0, 'endpoint changes while stopped must not rebuild the disabled button');
	assert.equal(management.child.attrs.disabled, 'disabled');
	state.setOverview({ status: { running: true }, config: {} });
	await callback();
	assert.equal(state.updates.filter(update => update.node === management).length, 0,
		'an unavailable endpoint must retain the same compact disabled action');
	assert.equal(management.child.attrs.disabled, 'disabled');
	state.updates.length = 0;
	state.setOverview({ status: { running: false }, config: {} });
	await callback();
	assert.equal(state.updates.filter(update => update.node === management).length, 0,
		'stopping with no endpoint must retain the same compact disabled action');
	assert.equal(management.child.attrs.disabled, 'disabled');
	state.updates.length = 0;

	state.handlers.get_overview = () => { throw new Error('temporary RPC failure'); };
	await callback();
	assert.equal(state.errors.length, 1, 'real RPC failures must remain diagnosable');
	assert.equal(state.updates.length, 2, 'a failed status query must not continue to claim that the core is stopped');
	assert.equal(state.polls.size, 1, 'a transient failure must not permanently stop status polling');

	let resolveReply;
	state.handlers.get_overview = () => new Promise(resolve => { resolveReply = resolve; });
	const beforeInactive = state.updates.length;
	const pending = callback();
	state.setActive(false);
	let dismissed = 0;
	state.view.dismissCredentialsDialog = () => { dismissed++; };
	state.view.pageScope.dispose();
	assert.equal(dismissed, 1, 'leaving settings must retire the account dialog');
	assert.equal(state.polls.size, 0, 'leaving the page must remove the poll before the outstanding request resolves');
	assert.equal(state.view.statusPollCallback, null);
	resolveReply({ status: { running: true }, config: { dns_port: 53 } });
	await pending;
	assert.equal(state.updates.length, beforeInactive,
		'a late overview response must not update an obsolete page');
	assert.equal(state.polls.size, 0);
	assert.equal(state.view.statusPollCallback, null);
	assert.equal(state.errors.length, 1, 'discarded page responses must not be reported as XHR errors');
	const beforeInactiveCalls = state.calls.length;
	state.document.hidden = true;
	await callback();
	assert.equal(state.calls.length, beforeInactiveCalls,
		'an inactive view must not start another overview request');

	assert.doesNotMatch(source, /method:\s*'get_status'|method:\s*'get_config_info'/,
		'the overview must no longer declare redundant status/config RPCs');
	assert.doesNotMatch(source, /require adguardhome\.bcrypt/,
		'loading the overview must not load the bcrypt dependency before it is needed');
	await testApplyRefresh();
	await testMonitorWarning();
	await testBackgroundCompletion();
	await testForceOnce();
	await testSettingsResetLock();
	await testResetNavigation();
	await testOverlappingStatusRequests();
	await testUnavailableStatus();
	await testManagementURLValidation();
	await testDnsAndWritebackAvailability();
	await testWritebackClickUncertainty();
	await testSettingsAvailability();
	await testSettingsDraft();
	await testCredentialPolling();
	await testSettingsResultReuse();
	await testRejectedSettingsRetry();
	console.log('combined overview polling, live YAML values and unsaved-form protection tests passed');
}

main().catch(error => {
	console.error(error);
	process.exitCode = 1;
});
