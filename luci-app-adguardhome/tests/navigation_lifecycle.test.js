'use strict';

const assert = require('node:assert/strict');
const { getEventListeners } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { translated } = require('./lib/helpers');

const packageRoot = path.resolve(__dirname, '..');
const operationPath = path.join(
	packageRoot,
	'htdocs/luci-static/resources/adguardhome/operation.js'
);

function createLuCIClass() {
	function LuCIClass() {}
	LuCIClass.extend = function(definition) {
		function DerivedClass() {}
		DerivedClass.prototype = Object.create(this.prototype);
		Object.assign(DerivedClass.prototype, definition);
		DerivedClass.extend = this.extend;
		return DerivedClass;
	};
	return LuCIClass;
}

function loadOperation() {
	const source = fs.readFileSync(operationPath, 'utf8');
	const listeners = new Map();
	const onceListeners = new Map();
	const rendered = [];
	const timerDelays = [];
	let reloads = 0;
	let hidden = 0;

	const fakeDocument = {
		documentElement: {
			contains(node) { return node.isConnected === true; },
		},
		addEventListener(type, callback, options) {
			if (!listeners.has(type))
				listeners.set(type, []);
			listeners.get(type).push(callback);
			if (options != null && typeof options === 'object' && options.once === true) {
				if (!onceListeners.has(type))
					onceListeners.set(type, new Set());
				onceListeners.get(type).add(callback);
			}
		},
		removeEventListener(type, callback) {
			if (!listeners.has(type))
				return;
			listeners.set(type, listeners.get(type).filter(entry => entry !== callback));
			onceListeners.get(type)?.delete(callback);
		},
	};
	const fakeWindow = {
		addEventListener: fakeDocument.addEventListener.bind(fakeDocument),
		removeEventListener: fakeDocument.removeEventListener.bind(fakeDocument),
		setTimeout(callback, delay) { timerDelays.push(delay); return setTimeout(callback, 0); },
		clearTimeout(id) { clearTimeout(id); },
		location: {
			origin: 'https://router.example',
			reload() { reloads++; },
		},
	};
	const fakeUi = {
		showModal(_title, child) {
			rendered.push(Array.isArray(child) ? child[0] : child);
			return { firstElementChild: { remove() {} } };
		},
		hideModal() { hidden++; },
	};
	const LuCIClass = createLuCIClass();
	const sandbox = {
		E: (tag, attrs, child) => ({ tag, attrs, child, text: String(child), isConnected: true,
			closest() { return null; }, remove() { this.isConnected = false; } }),
		L: { env: { apply_display: 2, apply_holdoff: 1, apply_rollback: 90 }, resource: value => value },
		_: translated,
		window: fakeWindow,
		document: fakeDocument,
		setTimeout,
		clearTimeout,
	};
	vm.createContext(sandbox);
	const ModuleClass = vm.runInContext(
		'(function(window, document, L, baseclass, ui) {\n' + source +
			'\n}).call(globalThis, window, document, L, LuCIClass, fakeUi)',
		Object.assign(sandbox, { LuCIClass, fakeUi }),
		{ filename: operationPath }
	);

	return {
		operation: Object.assign(new ModuleClass(), { listeners }),
		window: fakeWindow,
		listeners,
		rendered,
		timerDelays,
		document: fakeDocument,
		dispatch(type, event = {}) {
			for (const listener of [ ...(listeners.get(type) ?? []) ]) {
				if (onceListeners.get(type)?.has(listener))
					fakeDocument.removeEventListener(type, listener);
				listener(event);
			}
		},
		reloads: () => reloads,
		hidden: () => hidden,
	};
}

function loadView(name, operation, ui, rpcHandlers = {}) {
	const viewPath = path.join(
		packageRoot,
		`htdocs/luci-static/resources/view/adguardhome/${name}.js`
	);
	const source = fs.readFileSync(viewPath, 'utf8');
	const animationFrames = new Map();
	const translatedMessages = [];
	const windowEvents = new EventTarget();
	let nextAnimationFrame = 1;
	const rpc = {
		declare: specification => async (...args) => {
			const handler = rpcHandlers[specification.method];
			const parameters = (specification.params ?? []).map((_name, index) => args[index]);
			return typeof handler === 'function' ? handler(...parameters) : {};
		},
	};
	const view = { extend: definition => definition };
	const sandbox = {
		E: (tag, attrs = {}, children = []) => {
			const childList = Array.isArray(children) ? children : [ children ];
			const text = childList.map(child => String(child?.textContent ?? child ?? '')).join('');
			const classes = new Set();
			return { tag, attrs, children: childList, textContent: text, value: text,
				classList: { toggle(name, enabled) { enabled ? classes.add(name) : classes.delete(name); },
					contains: name => classes.has(name) },
				innerHTML: '', style: { setProperty(name, value) { this[name] = value; } },
				scrollLeft: 0, scrollTop: 0, selectionStart: 0,
				hidden: attrs.hidden === true, readOnly: attrs.readonly != null, disabled: attrs.disabled != null };
		},
		L: { env: {}, hasViewPermission: () => true, resource: value => value },
		URL,
		TextEncoder,
		_: value => { translatedMessages.push(value); return translated(value); },
		console,
		window: {
			location: { href: 'https://router.example/cgi-bin/luci/admin/services/adguardhome' },
			addEventListener: windowEvents.addEventListener.bind(windowEvents),
			removeEventListener: windowEvents.removeEventListener.bind(windowEvents),
			setTimeout(callback) { return setTimeout(callback, 0); },
			requestAnimationFrame(callback) {
				const id = nextAnimationFrame++;
				animationFrames.set(id, callback);
				return id;
			},
			cancelAnimationFrame(id) { animationFrames.delete(id); },
		},
	};
	vm.createContext(sandbox);
	const loadedView = vm.runInContext(
		'(function(bcrypt, operation, dom, form, poll, rpc, uci, ui, view, window, L, E, _, URL, console) {\n' +
			source +
			'\n}).call(globalThis, {}, operation, {}, {}, {}, rpc, {}, ui, view, window, L, E, _, URL, console)',
		Object.assign(sandbox, { operation, rpc, ui, view }),
		{ filename: viewPath },
	);
	loadedView.beforeUnloadListenerCount = () => getEventListeners(windowEvents, 'beforeunload').length +
		(operation.listeners.get('beforeunload')?.length ?? 0);
	loadedView.translatedMessages = translatedMessages;
	loadedView.pageHideListenerCount = () => getEventListeners(windowEvents, 'pagehide').length;
	loadedView.resizeListenerCount = () => getEventListeners(windowEvents, 'resize').length;
	loadedView.dispatchWindowEvent = event => {
		// Node 18 Event has a getter only, unlike browser BeforeUnloadEvent.
		if (event.type === 'beforeunload') {
			Object.defineProperty(event, 'returnValue', { writable: true, value: '' });
			for (const listener of operation.listeners.get('beforeunload') || [])
				listener(event);
		}
		return windowEvents.dispatchEvent(event);
	};
	loadedView.browserWindow = sandbox.window;
	loadedView.pendingAnimationFrames = () => animationFrames.size;
	loadedView.flushAnimationFrames = () => {
		for (const [ id, callback ] of [ ...animationFrames ]) {
			animationFrames.delete(id);
			callback();
		}
	};
	return loadedView;
}

async function runSettingsSubmissionScenario(kind, mode) {
	const oldRevision = 'a'.repeat(64);
	const terminalRevision = 'b'.repeat(64);
	const values = new Map([
		[ 'config.enabled', '0' ],
		[ 'config.work_dir', '/mnt/storage/AdGuardHome' ],
		[ 'config.verbose', '1' ],
		[ 'luci.redirect', 'redirect' ],
		[ 'luci.passwall_sync', '0' ],
		[ 'luci.run_from_memory', '1' ],
		[ 'luci.memory_writeback_interval', '77' ],
	]);
	const failures = [];
	let successes = 0;
	let setCalls = 0;
	let statusCalls = 0;
	let loadCalls = 0;
	let resetCalls = 0;
	let refreshCalls = 0;
	let setArguments = null;
	let context = null;
	let active = true;
	const optionCache = new Map(values);
	const visibleValues = new Map(optionCache);

	const state = loadOperation();
	const operation = Object.assign(state.operation, {
		isPageActive: () => active,
		pageInactiveError: () => Object.assign(new Error('inactive'), { pageInactive: true }),
		isPageInactiveError: error => error?.pageInactive === true,
		start: () => ({}),
		failure: message => failures.push(String(message)),
		success: () => { successes++; },
		requestActive: request => request(),
	});
	const rpcHandlers = {
		set_settings: async (...args) => {
			setCalls++;
			setArguments = args;
			if (kind === 'request-transport')
				throw new Error('XHR request failed');
			if (kind === 'missing-acceptance')
				return {};
			if (kind === 'bad-token')
				return { accepted: true, token: 'invalid' };
			return { accepted: true, token: 'd'.repeat(32) };
		},
		get_settings_update: async () => {
			statusCalls++;
			if (kind === 'status-transport')
				throw new Error('status XHR failed');
			if (kind === 'missing-outcome')
				return { state: 'done', revision: terminalRevision };
			if (kind === 'indeterminate')
				return {
					state: 'done',
					ok: false,
					indeterminate: true,
					error: 'coordinator outcome unknown',
				};
			return { state: 'done', ok: true, revision: terminalRevision };
		},
		get_settings: async () => assert.fail('the completed settings job already verified its candidate'),
	};
	const view = loadView('overview', operation, {}, rpcHandlers);
	const map = {
		readonly: false,
		checkDepends() {},
		async parse() {
			for (const [ key, value ] of visibleValues)
				values.set(key, value);
		},
		async load() {
			loadCalls++;
			if (kind === 'reload-failure')
				throw new Error('form option reload failed');
			if (kind === 'leave-reload')
				active = false;
			optionCache.clear();
			for (const [ key, value ] of values)
				optionCache.set(key, value);
		},
		async reset() {
			resetCalls++;
			if (kind === 'reset-failure' && resetCalls === 1)
				throw new Error('form reset failed');
			visibleValues.clear();
			for (const [ key, value ] of optionCache)
				visibleValues.set(key, value);
			if (kind === 'success') {
				assert.equal(context.committedSettings?.revision, oldRevision,
					'the authoritative revision must not be adopted before the visible form resets');
				assert.equal(context.committedSettings.memoryWritebackInterval, 60);
			}
		},
		data: {
			get(_config, section, option) {
				return values.get(`${section}.${option}`);
			},
			set(_config, section, option, value) {
				values.set(`${section}.${option}`, value);
			},
		},
	};
	context = Object.assign(Object.create(view), {
		pageScope: {},
		settingsMap: map,
		committedSettings: {
			revision: oldRevision, memoryWritebackInterval: 60, enabled: true,
			workDir: '/etc/AdGuardHome', verbose: false, redirect: 'none', runFromMemory: false,
		},
		async statusPollCallback() {
			refreshCalls++;
			assert.equal(context.settingsSubmission, null);
			assert.equal(successes + failures.length, 1,
				'the original settings outcome must be reported before the extra status refresh');
			if (kind === 'success') {
				assert.equal(context.committedSettings.revision, terminalRevision);
				assert.equal(loadCalls, 1);
				assert.equal(resetCalls, 1);
			}
		},
	});

	await view.handleSaveApply.call(context, null, mode);
	assert.equal(refreshCalls, active ? 1 : 0, 'only an active view may refresh after Apply');
	return {
		context,
		failures,
		map,
		loadCalls,
		resetCalls,
		setCalls,
		setArguments,
		statusCalls,
		timerDelays: state.timerDelays,
		successes,
		values,
		visibleValues,
		view,
	};
}

async function testYamlTemplateReset() {
	for (const accepted of [ true, false ]) {
		const state = loadOperation();
		const scope = state.operation.createPageScope();
		const oldHash = 'a'.repeat(64), draft = '# unsaved draft\n', template = 'dns:\n  port: 53335\n';
		const calls = [];
		const view = loadView('yaml', state.operation, {}, {
			async reset_yaml(hash) {
				calls.push([ 'template', hash ]);
				return accepted ? { content: template } : { error: 'YAML changed since the page was loaded' };
			},
			async set_yaml(content, hash) {
				calls.push([ 'save', content, hash ]);
				return { error: 'YAML changed since the page was loaded' };
			},
		});
		Object.assign(view, {
			pageScope: scope, yamlHash: oldHash, yamlEditor: { value: draft, style: {} },
			yamlLineNumbers: { style: {} }, yamlHighlight: { children: [], style: {} },
			yamlEditorFrame: { style: { setProperty() {} }, classList: { toggle() {} } }, highlightNotice: {},
			loadedYaml: '# active YAML\n', editorNotice: {}, draftStatus: {},
			pathValue: {}, reloadButton: {}, saveButton: {}, resetButton: {},
		});
		await view.resetYaml(true);
		assert.deepEqual(calls, [[ 'template', oldHash ]], 'loading the template must not save, apply or poll a job');
		assert.equal(view.yamlEditor.value, accepted ? template : draft);
		assert.equal(view.yamlHash, oldHash, 'a template response without SHA must retain the active file revision');
		assert.equal(view.yamlEditor.readOnly, false);
		if (accepted)
			assert.equal(view.draftStatus.hidden, false, 'loaded template must be marked unsaved');
		if (accepted) {
			view.yamlEditor.value += '# edited before save\n';
			await view.saveYaml();
			assert.deepEqual(calls[1], [ 'save', view.yamlEditor.value, oldHash ],
				'saving an edited template must still compare against the originally loaded active YAML');
			assert.equal(view.yamlEditor.value, template + '# edited before save\n', 'a CAS rejection must retain the edited template');
		}
		assert.match(state.rendered.at(-1).text, /YAML changed since the page was loaded/);
		state.operation._clearTimer();
	}
}

async function testYamlSubmissions() {
	const terminalFailures = {
		'rolled-back': { state: 'done', ok: false, error: 'The YAML update failed. The previous configuration and runtime were restored; check the plugin log.' },
		'recovery-failed': { state: 'done', ok: false, indeterminate: true, error: 'The YAML update failed and recovery did not complete. Check the plugin log and reload the current YAML before editing it again.' },
		'unverified': { state: 'done', ok: false, indeterminate: true, error: 'The YAML update result could not be confirmed. Check the plugin log and reload the current YAML before editing it again.' },
		'interrupted': { state: 'done', ok: false, indeterminate: true, error: 'The YAML update was interrupted; reload the current YAML before editing it again' },
	};
	for (const kind of [ 'success', 'unchanged', 'cas-rejected', 'response-lost', 'bad-token', 'reload-failure', 'missing-content', 'bad-revision', 'leave-request', 'leave-status', 'leave-reload', ...Object.keys(terminalFailures) ]) {
		const state = loadOperation();
		const scope = state.operation.createPageScope();
		const oldHash = 'a'.repeat(64), newHash = 'b'.repeat(64), token = 'c'.repeat(32);
		const path = '/etc/AdGuardHome/AdGuardHome.yaml', contentHash = 'd'.repeat(64);
		const draft = 'dns:\r\n  port: 5354\r\n';
		const committed = 'dns:\n  port: 5354\n';
		let accepted = false, setCalls = 0, reads = 0;
		const polls = [];
		const view = loadView('yaml', state.operation, {}, {
			async set_yaml(content, hash) {
				setCalls++;
				assert.equal(content, committed, 'normalize editor newlines before submission');
				assert.equal(hash, oldHash, 'submit the loaded file revision, not the candidate hash');
				if (kind === 'cas-rejected')
					return { error: 'YAML changed after page load' };
				accepted = true;
				if (kind === 'leave-request')
					state.dispatch('pagehide');
				if (kind === 'response-lost')
					throw new Error('accepted request response was lost');
				return { accepted: true, token: kind === 'bad-token' ? 'invalid' : token };
			},
			async get_yaml_update(...args) {
				const [ receivedToken ] = args;
				assert.equal(receivedToken, token);
				polls.push(args);
				if (kind === 'leave-status')
					state.dispatch('pagehide');
				return terminalFailures[kind] ?? { state: 'done', ok: true, sha256: contentHash };
			},
			async get_yaml() {
				reads++;
				if (kind === 'reload-failure')
					throw new Error('post-save read failed');
				if (kind === 'missing-content')
					return { sha256: newHash, content_sha256: contentHash, path };
				if (kind === 'bad-revision')
					return { content: committed, sha256: 'invalid', content_sha256: contentHash, path };
				if (kind === 'leave-reload')
					state.dispatch('pagehide');
				return { content: committed, sha256: newHash, content_sha256: contentHash, path };
			},
		});
		Object.assign(view, {
			pageScope: scope, yamlHash: oldHash, yamlPath: path, yamlEditor: { value: draft, style: {} },
			yamlFeedback: { isConnected: true },
			yamlLineNumbers: { style: {} }, yamlHighlight: { children: [], style: {} },
			yamlEditorFrame: { style: { setProperty() {} }, classList: { toggle() {} } }, highlightNotice: {},
			loadedYaml: kind === 'unchanged' ? committed : '# active YAML\n', editorNotice: {}, draftStatus: {},
			pathValue: {}, reloadButton: {}, saveButton: {}, resetButton: {},
		});
		await view.saveYaml();
		assert.equal(setCalls, 1, `${kind}: never replay a mutation automatically`);
		assert.equal(accepted, kind !== 'cas-rejected');
		if (terminalFailures[kind])
			assert.ok(view.translatedMessages.includes(terminalFailures[kind].error), 'fixed RPC failure messages must enter LuCI translation');
		if (kind === 'success' || kind === 'unchanged') {
			assert.equal(view.yamlEditor.value, committed);
			assert.equal(state.timerDelays[0], kind === 'unchanged' ? 650 : 1000);
			assert.equal(view.yamlHash, newHash);
			assert.equal(view.pathValue.textContent, '/etc/AdGuardHome/AdGuardHome.yaml');
			assert.equal(reads, 1, 'reload the authoritative YAML after a confirmed save');
			assert.deepEqual(polls, [ [ token ] ], 'read the completed job once without consuming it');
			assert.equal(view.saveButton.disabled, false);
			assert.equal(view.yamlEditor.readOnly, false);
			assert.equal(view.yamlFeedback.textContent, 'Configuration changes applied.');
			assert.equal(state.rendered.length, 1);
			assert.equal(state.hidden(), 1);
		} else if ([ 'reload-failure', 'leave-reload', 'missing-content', 'bad-revision' ].includes(kind)) {
			assert.equal(view.yamlEditor.value, draft, 'failed post-save reload preserves the draft');
			assert.equal(view.yamlHash, '');
			assert.equal(reads, 1);
			assert.deepEqual(polls, [ [ token ] ]);
			if (kind === 'leave-reload') {
				assert.equal(state.rendered.length, 1, 'post-save reload must not report on an obsolete page');
			} else {
				assert.equal(view.yamlEditor.readOnly, true);
				assert.equal(view.saveButton.disabled, true);
				assert.equal(view.reloadButton.disabled, false);
				assert.equal(view.editorNotice.hidden, false);
				assert.match(view.editorNotice.textContent, /(?:post-save read failed|configuration is unavailable).*Use Reload from disk/);
				assert.match(state.rendered.at(-1).text, /was saved and applied, but the editor could not reload it/);
				assert.equal(state.operation._timer, null, 'a post-save reload error must await manual dismissal');
			}
		} else {
			assert.equal(view.yamlEditor.value, draft, `${kind}: preserve the editor draft`);
			assert.equal(reads, 0, `${kind}: do not overwrite the draft with an unconfirmed reload`);
			assert.deepEqual(polls, kind === 'leave-status' || terminalFailures[kind] ? [ [ token ] ] : []);
			if (kind.startsWith('leave-')) {
				assert.equal(state.rendered.length, 1, 'late replies must not display results on another page');
				assert.equal(view.yamlHash, oldHash, 'an obsolete continuation must not mutate editor state');
			} else if (kind === 'cas-rejected' || kind === 'rolled-back') {
				assert.match(state.rendered.at(-1).text, kind === 'cas-rejected' ? /YAML changed after page load/ : /previous configuration and runtime were restored/);
				assert.equal(view.yamlHash, oldHash);
				assert.equal(view.yamlEditor.readOnly, false);
				assert.equal(view.saveButton.disabled, false);
			} else {
				if (terminalFailures[kind])
					assert.ok(state.rendered.at(-1).text.includes(terminalFailures[kind].error));
				else
					assert.match(state.rendered.at(-1).text, /outcome is unknown.*Reload the page/);
				assert.equal(view.yamlHash, '', `${kind}: invalidate the uncertain revision`);
				assert.equal(view.yamlEditor.readOnly, true);
				assert.equal(view.saveButton.disabled, true);
				assert.equal(view.resetButton.disabled, true);
				assert.equal(view.reloadButton.disabled, false, 'allow explicit recovery from disk');
				assert.equal(view.editorNotice.hidden, false);
				assert.match(view.editorNotice.textContent, /Use Reload from disk/);
				await view.saveYaml();
				assert.equal(setCalls, 1, 'require a reload before another uncertain submission');
				await view.handleReload(true);
				assert.equal(view.yamlHash, newHash, 'an explicit reload adopts the authoritative file revision');
				assert.equal(view.yamlEditor.value, committed);
				assert.equal(view.saveButton.disabled, false);
			}
		}
		state.operation._clearTimer();
	}
}

async function testYamlPolling() {
	for (const [ changed, hidden, expected ] of [
		[ false, false, [ 650, 2000, 4000, 6000, 8000 ] ],
		[ true, false, [ 1000, 3000, 4000, 6000, 8000 ] ],
		[ true, true, [ 0, 2000, 4000, 6000, 8000 ] ],
	]) {
		const state = loadOperation();
		state.document.hidden = hidden;
		const timestamps = [];
		const view = loadView('yaml', state.operation, {}, {
			get_yaml_update() {
				timestamps.push(state.timerDelays.reduce((sum, delay) => sum + delay, 0));
				return timestamps.length === expected.length ? { state: 'done', ok: true } : { state: 'running' };
			},
		});
		await view.waitForYamlUpdate('c'.repeat(32), state.operation.createPageScope(), changed);
		assert.deepEqual(timestamps, expected, 'early reads must not add requests to a long YAML job');
	}
}

async function testYamlPayloadLimits() {
	const state = loadOperation();
	let writes = 0;
	const revision = 'a'.repeat(64);
	const view = loadView('yaml', state.operation, { createHandlerFn: () => () => {} }, {
		get_yaml: () => ({ content: 'dns:\n', sha256: revision, path: '/etc/AdGuardHome/AdGuardHome.yaml' }),
		set_yaml: () => { writes++; return { error: 'end of test' }; },
	});
	view.render(await view.load());
	assert.equal(view.yamlEditor.textContent, '', 'the initial file must not remain in the defaultValue text node');
	const limit = 512 * 1024;
	const multibyte = '配'.repeat(Math.floor(limit / 3)) + 'ab';
	assert.equal(Buffer.byteLength(multibyte), limit);
	for (const content of [ '', 'dns:\0', 'x'.repeat(limit + 1), multibyte + '\n', '😀'.repeat(limit / 4 + 1) ]) {
		view.yamlEditor.value = content;
		await view.saveYaml();
		assert.equal(writes, 0, 'invalid or over-limit YAML must not be sent to rpcd');
		assert.match(state.rendered.at(-1).text, /512 KiB/);
		assert.equal(view.yamlHash, revision);
		assert.equal(view.yamlEditor.value, content);
		assert.equal(view.yamlEditor.readOnly, false);
	}
	for (const content of [ multibyte, 'x'.repeat(limit), '😀'.repeat(limit / 4) ]) {
		view.yamlEditor.value = content;
		await view.saveYaml();
	}
	assert.equal(writes, 3, 'the exact UTF-8 byte limit is inclusive');
}

async function testYamlReadback() {
	const path = '/mnt/A/AdGuardHome.yaml', other = '/mnt/B/AdGuardHome.yaml';
	const original = 'dns:\n  port: 53335\n', draft = 'dns:\n  port: 53336\n';
	const migrated = draft + 'schema_version: 34\n';
	const oldRevision = 'a'.repeat(64), nextRevision = 'b'.repeat(64), finalHash = 'c'.repeat(64);
	for (const kind of [ 'migrated', 'changed-path', 'changed-content', 'missing-digest' ]) {
		const state = loadOperation();
		const modals = [], calls = [];
		const current = {
			path: kind === 'changed-path' ? other : path,
			content: kind === 'changed-content' ? '# someone else\n' : migrated,
			sha256: nextRevision,
			content_sha256: kind === 'changed-content' ? 'd'.repeat(64) : finalHash,
		};
		if (kind === 'missing-digest')
			delete current.content_sha256;
		const view = loadView('yaml', state.operation, {
			createHandlerFn: () => () => {},
			showModal: (title, children) => modals.push({ title: String(title), children }),
			hideModal() {},
		}, {
			get_yaml() {
				calls.push('read');
				return calls.length === 1 ? { content: original, path, sha256: oldRevision } : current;
			},
			set_yaml(content, revision) {
				calls.push([ 'save', content, revision ]);
				return { accepted: true, token: 'f'.repeat(32) };
			},
			get_yaml_update: () => ({ state: 'done', ok: true, sha256: finalHash }),
		});
		const root = view.render(await view.load());
		assert.ok(root.children.includes(view.yamlFeedback));
		assert.equal(view.yamlFeedback.attrs.role, 'status');
		view.yamlFeedback.isConnected = true;
		const editor = view.yamlEditor;
		Object.assign(editor, { value: draft, selectionStart: 2, selectionEnd: 6, scrollLeft: 7, scrollTop: 24 });
		view.refreshYamlEditor();
		assert.equal(view.beforeUnloadListenerCount(), 1);
		assert.equal(state.listeners.get('click').length, 1);
		await view.saveYaml();
		assert.deepEqual(calls, [ 'read', [ 'save', draft, oldRevision ], 'read' ]);
		if (kind === 'migrated') {
			assert.equal(editor.value, migrated, 'the job hash identifies the final file, even if the core migrated it');
			assert.equal(view.yamlFeedback.textContent, 'Configuration changes applied.');
			assert.equal(state.rendered.length, 1, 'a successful readback must never open a second modal');
			assert.equal(state.hidden(), 1, 'navigation must work before the success notice expires');
			assert.equal(state.listeners.get('click').length, 0);
			assert.equal(view.beforeUnloadListenerCount(), 0);
		} else {
			assert.equal(view.yamlEditor, editor);
			assert.equal(editor.value, draft, kind);
			assert.deepEqual([ editor.selectionStart, editor.selectionEnd, editor.scrollLeft, editor.scrollTop ], [ 2, 6, 7, 24 ]);
			assert.equal(view.pathValue.textContent, path);
			assert.equal(view.loadedYaml, original);
			assert.equal(view.yamlHash, '');
			assert.ok(editor.readOnly && view.saveButton.disabled && view.resetButton.disabled);
			assert.equal(view.reloadButton.disabled, false);
			assert.equal(view.beforeUnloadListenerCount(), 1);
			assert.equal(view.editorNotice.hidden, false);
			assert.match(view.editorNotice.textContent, /YAML was saved.*draft has been kept.*Use Reload from disk/);
			assert.equal(state.rendered.at(-1).text, view.editorNotice.textContent);
			assert.equal(state.operation._timer, null);
			await view.saveYaml();
			await view.handleReload();
			assert.equal(modals.at(-1).title, 'Discard unsaved changes?');
			modals.at(-1).children[1].children[0].attrs.click();
			assert.equal(editor.value, draft);
			assert.equal(calls.length, 3, 'no retry or implicit reload after a conflicting readback');
			await view.handleReload();
			await modals.at(-1).children[1].children.at(-1).attrs.click();
			assert.equal(calls.length, 4);
			assert.equal(editor.value, current.content);
		}
		assert.equal(view.yamlPath, current.path);
		assert.equal(view.pathValue.textContent, current.path);
		assert.equal(view.yamlHash, nextRevision, 'the next save must use the path-bound revision');
		assert.equal(editor.readOnly, false);
		assert.equal(view.editorNotice.hidden, true);
		assert.equal(view.beforeUnloadListenerCount(), 0);
		state.operation._clearTimer();
	}
}

async function testMemoryWriteback() {
	for (const kind of [ 'success', 'reused', 'rejected', 'failed', 'bad-token', 'request-lost', 'missing-acceptance', 'missing-outcome',
		'status-lost', 'indeterminate', 'inactive-request', 'inactive-status' ]) {
		const state = loadOperation();
		const scope = state.operation.createPageScope();
		const revision = 'a'.repeat(64), token = 'b'.repeat(32);
		const calls = [];
		let releaseRequest, refreshes = 0, settingsSubmits = 0;
		const requestBarrier = new Promise(resolve => { releaseRequest = resolve; });
		const view = loadView('overview', state.operation, {}, {
			async memory_writeback(...args) {
				calls.push([ 'writeback', ...args ]);
				await requestBarrier;
				if (kind === 'request-lost') throw new Error('request timed out');
				if (kind === 'inactive-request') state.dispatch('pagehide');
				if (kind === 'rejected') return { error: 'settings revision changed' };
				if (kind === 'missing-acceptance') return {};
				return { accepted: true, token: kind === 'bad-token' ? '' : token, reused: kind === 'reused' };
			},
			async get_memory_writeback(...args) {
				const [ receivedToken ] = args;
				assert.equal(receivedToken, token);
				calls.push([ 'status', ...args ]);
				if (kind === 'status-lost') throw new Error('status unavailable');
				if (kind === 'missing-outcome') return { state: 'done' };
				if (kind === 'inactive-status') state.dispatch('pagehide');
				return { state: 'done', ok: ![ 'failed', 'indeterminate' ].includes(kind),
					indeterminate: kind === 'indeterminate', error: 'write-back failed' };
			},
		});
		const draft = { workDir: '/mnt/unsaved-workdir', interval: 99 };
		const committed = { revision };
		Object.assign(view, {
			pageScope: scope, memoryWritebackAvailable: true, memoryWritebackButton: {},
			settingsFeedback: { isConnected: true },
			committedSettings: committed,
			settingsMap: { draft, reset() { assert.fail('write-back must not reset form drafts'); },
				parse() { assert.fail('write-back must not parse unsaved settings'); } },
			submitSettings() { settingsSubmits++; return Promise.resolve(); },
			async statusPollCallback() {
				assert.equal(view.memoryWritebackBusy, false);
				refreshes++;
			},
		});
		const writeback = view.handleMemoryWriteback();
		assert.equal(view.memoryWritebackButton.disabled, true);
		assert.equal(state.rendered.at(-1).text, 'Writing memory data back…');
		await view.handleMemoryWriteback();
		await view.handleSaveApply();
		assert.deepEqual(calls, [ [ 'writeback', revision ] ],
			'repeated clicks must not submit again, and only the committed revision may be sent');
		assert.equal(settingsSubmits, 0, 'Apply must not overlap a running write-back');
		releaseRequest();
		await writeback;
		assert.equal(view.committedSettings, committed);
		assert.equal(view.settingsMap.draft, draft);
		assert.deepEqual(draft, { workDir: '/mnt/unsaved-workdir', interval: 99 });
		if (kind.startsWith('inactive')) {
			assert.equal(refreshes, 0);
			assert.equal(state.rendered.length, 1, 'obsolete jobs must not show results or refresh the new view');
		} else {
			assert.equal(refreshes, 1, 'completion must refresh only the overview once');
			const uncertain = [ 'bad-token', 'request-lost', 'status-lost', 'indeterminate', 'missing-acceptance', 'missing-outcome' ].includes(kind);
			assert.equal(view.memoryWritebackButton.disabled, uncertain);
			if (kind === 'success' || kind === 'reused') {
				assert.equal(view.settingsFeedback.textContent, 'Memory data written back.');
				assert.equal(state.timerDelays[0], 650, 'let a short write-back finish before polling');
				assert.equal(state.rendered.length, 1);
				assert.equal(state.hidden(), 1);
				assert.deepEqual(calls, [ [ 'writeback', revision ], [ 'status', token ] ]);
			} else {
				assert.match(state.rendered.at(-1).text, /Unable to write back memory data:/);
			}
			if (uncertain) {
				assert.match(state.rendered.at(-1).text, /Reload this page before trying again/);
				const beforeRetry = calls.length;
				await view.handleMemoryWriteback();
				await view.handleSaveApply();
				assert.equal(calls.length, beforeRetry, 'unknown outcomes must not allow a second write-back');
				assert.equal(settingsSubmits, 0, 'unknown jobs may still be running and must not overlap Apply');
			}
		}
		state.operation._clearTimer();
	}
}

function assertYamlLineNumbers(view, count) {
	const { yamlLineNumbers: gutter, yamlEditorFrame: frame, yamlViewport: viewport, yamlEditor: editor } = view;
	assert.equal(frame.children.length, 2);
	assert.equal(frame.children[0], gutter);
	assert.equal(frame.children[1], viewport);
	assert.equal(viewport.children.length, 2);
	assert.equal(viewport.children[0], view.yamlHighlight);
	assert.equal(viewport.children[1], editor);
	assert.equal(editor.tag, 'textarea');
	assert.equal(editor.attrs.wrap, 'off', 'visual wrapping would break line numbering');
	assert.equal(gutter.attrs['aria-hidden'], 'true');
	assert.equal(gutter.hidden, false);
	const width = frame.style['--adguardhome-yaml-gutter'];
	assert.ok(width && width !== '0px', 'reserve space for visible line numbers');
	assert.equal(view.yamlLineCount, count);
	const numbers = gutter.textContent.split('\n');
	const first = Number(numbers[0]);
	assert.equal(first, view.yamlFirstLine);
	assert.ok(first >= 1 && first + numbers.length - 1 <= count);
	if (count <= 5000)
		assert.equal(numbers.length, count);
	else
		assert.ok(numbers.length > 0 && numbers.length < count, 'limit the rendered line numbers for large drafts');
	for (let index = 0; index < numbers.length; index++)
		assert.equal(numbers[index], String(first + index), 'the gutter must contain consecutive line numbers only');
	return { first, last: first + numbers.length - 1, width };
}

async function testYamlEditing() {
	const state = loadOperation();
	const modals = [], notifications = [], calls = [];
	const active = 'dns:\n  port: 53335\n';
	const template = '# template\n' + active;
	let failRead = false;
	const ui = {
		createHandlerFn: (context, method) => (...args) => typeof method === 'function'
			? method.apply(context, args) : context[method](...args),
		showModal: (title, children) => modals.push({ title: String(title), children }),
		hideModal() {},
		addNotification: (...args) => notifications.push(args),
	};
	const view = loadView('yaml', state.operation, ui, {
		async get_yaml() {
			calls.push('read');
			if (failRead) throw new Error('disk read failed');
			return { content: active.replace(/\n/g, '\r\n'), sha256: 'a'.repeat(64), path: '/etc/AdGuardHome/AdGuardHome.yaml' };
		},
		async reset_yaml() { calls.push('template'); return { content: template }; },
		async set_yaml() { calls.push('save'); return { error: 'invalid YAML' }; },
	});
	const root = view.render(await view.load());
	assert.equal(root.attrs.class, 'adguardhome-view');
	assert.match(root.children[0].attrs.href, /^adguardhome\/style\.css\?v=[a-f0-9]{12}$/);
	assert.equal(view.yamlEditor.attrs.class, 'adguardhome-editor',
		'the YAML overlay must not inherit theme textarea backgrounds');
	assert.equal(view.yamlEditor.attrs.autocapitalize, 'none');
	assert.equal(view.yamlEditor.attrs.autocorrect, 'off');
	assertYamlLineNumbers(view, 3);
	assert.equal(view.yamlHighlight.attrs['aria-hidden'], 'true');
	assert.equal(view.yamlLineNumbers.textContent, '1\n2\n3');
	assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-key[^>]*>dns</);
	assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-number[^>]*>53335</);
	assert.equal(view.hasDraft(), false);
	assert.equal(view.beforeUnloadListenerCount(), 0, 'clean YAML must not register a leave warning');
	assert.equal(view.saveButton.disabled, false, 'unchanged YAML can still be applied');
	await view.handleReload();
	assert.equal(modals.length, 0, 'clean reload needs no confirmation');
	assert.deepEqual(calls, [ 'read', 'read' ]);
	let lineNumberWrites = 0;
	let lineNumberText = view.yamlLineNumbers.textContent;
	Object.defineProperty(view.yamlLineNumbers, 'textContent', {
		get: () => lineNumberText,
		set: value => { lineNumberWrites++; lineNumberText = value; },
	});
	view.yamlEditor.value = 'unsafe: <img src=x onerror=alert(1)>\nflag: false # note\n';
	view.yamlEditor.selectionStart = view.yamlEditor.value.indexOf('flag');
	view.yamlEditor.attrs.input();
	view.yamlEditor.attrs.input();
	view.yamlEditor.attrs.keyup();
	assert.equal(view.beforeUnloadListenerCount(), 1, 'the first edit must protect the draft before the next animation frame');
	const leaveWithDraft = new Event('beforeunload', { cancelable: true });
	view.dispatchWindowEvent(leaveWithDraft);
	assert.equal(leaveWithDraft.defaultPrevented, true, 'refreshing or leaving must request the native draft warning');
	assert.equal(view.pendingAnimationFrames(), 1,
		'multiple input events in one frame must schedule only one YAML redraw');
	assert.equal(view.activeYamlLine, 0,
		'keyup must leave the pending input redraw to calculate the new active line once');
	view.flushAnimationFrames();
	assert.equal(lineNumberWrites, 0,
		'editing without changing the line count must not rebuild line numbers');
	assert.equal(view.activeYamlLine, 1, 'the coalesced redraw must retain the cursor line');
	assert.doesNotMatch(view.yamlHighlight.innerHTML, /<img/i,
		'YAML highlighting must not turn editor text into HTML');
	assert.match(view.yamlHighlight.innerHTML, /&lt;img src=x onerror=alert\(1\)&gt;/);
	assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-literal[^>]*>false</);
	assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-comment[^>]*># note</);
	assert.equal((view.yamlHighlight.innerHTML.match(/adguardhome-yaml-line active/g) ?? []).length, 1);
	view.yamlEditor.scrollLeft = 13;
	view.yamlEditor.scrollTop = 27;
	view.yamlEditor.attrs.scroll();
	assert.equal(view.yamlLineNumbers.style.transform, 'translateY(-27px)');
	assert.equal(view.yamlHighlight.style.transform, 'translate(-13px, -27px)');
	view.yamlEditor.scrollLeft = 41;
	view.yamlEditor.attrs.scroll();
	assert.equal(view.yamlLineNumbers.style.transform, 'translateY(-27px)',
		'horizontal scrolling must not move the gutter');
	assert.equal(view.yamlHighlight.style.transform, 'translate(-41px, -27px)');
	const whitespace = ' \t'.repeat(8192);
	const highlightCases = [
		[ whitespace, whitespace ],
		[ whitespace + 'value', whitespace + '<span class="adguardhome-yaml-scalar">value</span>' ],
		[ whitespace + '# note', whitespace + '<span class="adguardhome-yaml-comment"># note</span>' ],
		[ whitespace + 'url  : https://example.test',
			whitespace + '<span class="adguardhome-yaml-key">url</span>  : ' +
			'<span class="adguardhome-yaml-scalar">https://example.test</span>' ],
		[ '- key' + whitespace + ': true',
			'- <span class="adguardhome-yaml-key">key</span>' + whitespace +
			': <span class="adguardhome-yaml-literal">true</span>' ],
	];
	for (const separator of [ '\u2028', '\u2029' ]) {
		for (const [ prefix, highlightedPrefix ] of [
			[ '', '' ],
			[ 'key: ', '<span class="adguardhome-yaml-key">key</span>: ' ],
			[ '- ', '- ' ],
			[ ' '.repeat(1024) + 'key: ', ' '.repeat(1024) + '<span class="adguardhome-yaml-key">key</span>: ' ],
			[ ' '.repeat(1024) + '- ', ' '.repeat(1024) + '- ' ],
		])
			highlightCases.push([
				`${prefix}before${separator}after &<>`,
				`${highlightedPrefix}before${separator}after &amp;&lt;&gt;`,
			]);
		highlightCases.push([
			`"before${separator}after"`,
			`<span class="adguardhome-yaml-scalar">&quot;before${separator}after&quot;</span>`,
		]);
	}
	for (const [ line, highlighted ] of highlightCases) {
		const content = `${line}\nflag: false\n`;
		view.yamlEditor.value = content;
		view.yamlEditor.selectionStart = line.length + 1;
		view.yamlEditor.attrs.input();
		view.flushAnimationFrames();
		assert.equal(view.yamlEditor.value, content, 'highlighting must preserve the editor text');
		assert.equal(view.yamlLineNumbers.textContent, '1\n2\n3');
		assert.equal(view.activeYamlLine, 1, 'only newlines change the cursor line');
		assert.equal(view.yamlHighlight.innerHTML,
			`<span class="adguardhome-yaml-line">${highlighted}</span>` +
			'<span class="adguardhome-yaml-line active"><span class="adguardhome-yaml-key">flag</span>: ' +
			'<span class="adguardhome-yaml-literal">false</span></span>' +
			'<span class="adguardhome-yaml-line">&#8203;</span>');
	}
	view.yamlEditor.value = '# draft\n';
	view.yamlEditor.selectionStart = 0;
	view.yamlEditor.attrs.input();
	view.flushAnimationFrames();
	assert.equal(lineNumberWrites, 1, 'changing the line count must rebuild line numbers once');
	assert.equal(view.draftStatus.hidden, false);
	for (const [ content, count ] of [
		[ '# ' + 'x'.repeat(128 * 1024), 1 ],
		[ 'x'.repeat(32769), 1 ],
		[ '\n'.repeat(5000), 5001 ],
		[ '\n'.repeat(128 * 1024), 128 * 1024 + 1 ],
		[ '\n'.repeat(512 * 1024), 512 * 1024 + 1 ],
	]) {
		view.yamlEditor.value = content;
		view.yamlEditor.selectionStart = content.length;
		view.yamlEditor.scrollTop = 210;
		view.yamlEditor.scrollLeft = 27;
		view.yamlEditor.attrs.input();
		view.flushAnimationFrames();
		assert.equal(view.yamlPlainText, true, 'large content and large line counts must both use native text');
		assert.equal(view.yamlEditorFrame.classList.contains('adguardhome-yaml-plain'), true);
		assert.equal(view.highlightNotice.hidden, false);
		assert.equal(view.yamlHighlight.innerHTML, '', 'large files must not construct the syntax DOM');
		assert.equal(view.yamlEditor.value, content);
		assert.equal(view.yamlEditor.selectionStart, content.length, 'changing presentation must preserve the cursor');
		assert.equal(view.yamlEditor.scrollLeft, 27);
		assert.equal(view.yamlEditor.scrollTop, 210);
		assert.equal(view.yamlLineNumbers.style.transform, 'translateY(-210px)');
		assert.equal(view.yamlEditor.readOnly, false);
		assert.equal(view.saveButton.disabled, false, 'plain presentation must retain save and validation');
		assert.equal(view.hasDraft(), true);
		assert.equal(view.beforeUnloadListenerCount(), 1);
		const { first, last } = assertYamlLineNumbers(view, count);
		assert.equal(first, 1);
		assert.ok(last <= 128, 'a detached editor must render a bounded initial gutter');
		view.yamlEditor.selectionStart = 0;
		view.updateActiveYamlLine();
		assert.equal(view.activeYamlLine, 0, 'plain mode must not access nonexistent highlight children');
	}
	view.yamlEditor.value = '# draft\n';
	view.refreshYamlEditor();
	assert.equal(view.yamlPlainText, false, 'shrinking a draft restores syntax highlighting');
	assert.equal(view.yamlEditorFrame.classList.contains('adguardhome-yaml-plain'), false);
	assert.equal(view.highlightNotice.hidden, true);
	assert.equal(view.yamlLineNumbers.textContent, '1\n2',
		'shrinking a draft must replace the virtual range with all remaining line numbers');
	assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-comment/);
	await view.handleReload();
	assert.equal(modals.at(-1).title, 'Discard unsaved changes?');
	assert.equal(calls.length, 2, 'showing confirmation must not read or overwrite a draft');
	modals.at(-1).children[1].children[0].attrs.click();
	assert.equal(view.yamlEditor.value, '# draft\n', 'Cancel preserves draft text');
	await modals.at(-1).children[1].children.at(-1).attrs.click();
	assert.equal(calls.length, 2, 'a cancelled confirmation cannot discard the draft');
	await view.handleReload();
	await modals.at(-1).children[1].children.at(-1).attrs.click();
	assert.equal(view.yamlEditor.value, active);
	assertYamlLineNumbers(view, 3);
	assert.equal(view.draftStatus.hidden, true);
	assert.equal(view.beforeUnloadListenerCount(), 0, 'successful reload removes the leave warning');
	assert.equal(view.editorNotice.hidden, true);
	const modalCount = modals.length;
	await view.resetButton.attrs.click();
	assert.equal(modals.length, modalCount, 'loading a template is an ordinary editor action');
	assert.doesNotMatch(view.resetButton.attrs.class, /negative/);
	assert.equal(view.yamlEditor.value, template);
	assertYamlLineNumbers(view, 4);
	assert.equal(view.draftStatus.hidden, false);
	assert.equal(view.beforeUnloadListenerCount(), 1, 'loading a template creates a protected draft');
	assert.equal(calls.filter(call => call === 'save').length, 0, 'template loading must not apply');
	view.yamlEditor.value += '# keep my draft\n';
	view.yamlEditor.attrs.input();
	const templateCalls = calls.filter(call => call === 'template').length;
	await view.resetButton.attrs.click();
	assert.equal(modals.at(-1).title, 'Discard unsaved changes?');
	assert.equal(calls.filter(call => call === 'template').length, templateCalls,
		'a dirty template load must wait for confirmation before issuing its RPC');
	modals.at(-1).children[1].children[0].attrs.click();
	assert.equal(view.yamlEditor.value, template + '# keep my draft\n', 'Cancel preserves the template draft');
	assert.equal(view.beforeUnloadListenerCount(), 1);
	await view.resetButton.attrs.click();
	await modals.at(-1).children[1].children.at(-1).attrs.click();
	assert.equal(view.yamlEditor.value, template);
	assert.equal(calls.filter(call => call === 'template').length, templateCalls + 1);
	failRead = true;
	await view.handleReload(true);
	assert.equal(view.yamlEditor.value, template, 'read failure preserves the editor draft');
	assert.equal(view.yamlEditor.readOnly, true);
	assert.equal(view.editorNotice.hidden, false);
	assert.match(view.editorNotice.textContent, /disk read failed.*Use Reload from disk/);
	assert.equal(view.reloadButton.disabled, false);
	assert.equal(view.saveButton.disabled, true);
	assert.equal(view.beforeUnloadListenerCount(), 1, 'a failed reload must keep protecting the retained draft');
	failRead = false;
	await view.handleReload(true);
	assert.equal(view.editorNotice.hidden, true);
	assert.equal(view.yamlEditor.readOnly, false);
	assert.equal(view.draftStatus.hidden, true);
	view.yamlEditor.value = '# temporary draft\n';
	view.yamlEditor.attrs.input();
	assert.equal(view.beforeUnloadListenerCount(), 1);
	view.yamlEditor.value = active;
	view.yamlEditor.attrs.input();
	assert.equal(view.beforeUnloadListenerCount(), 0, 'undoing all edits removes the leave warning immediately');
	view.flushAnimationFrames();
	assertYamlLineNumbers(view, 3);
	const leaveClean = new Event('beforeunload', { cancelable: true });
	view.dispatchWindowEvent(leaveClean);
	assert.equal(leaveClean.defaultPrevented, false);
	failRead = true;
	view.render(await view.load());
	assert.equal(view.editorNotice.hidden, false, 'initial read errors need a persistent inline reason');
	assert.match(view.editorNotice.textContent, /disk read failed.*Use Reload from disk/);
	assert.equal(view.yamlEditor.readOnly, true);

	view.yamlEditor.value = '# obsolete input\n';
	view.yamlEditor.attrs.input();
	assert.equal(view.pendingAnimationFrames(), 1);
	const obsoleteHighlight = view.yamlHighlight.innerHTML;
	const obsoleteNumbers = view.yamlLineNumbers.textContent;
	state.dispatch('pagehide');
	const leaveInactive = new Event('beforeunload', { cancelable: true });
	view.dispatchWindowEvent(leaveInactive);
	assert.equal(leaveInactive.defaultPrevented, false, 'an obsolete YAML page must not warn for another view');
	view.dispatchWindowEvent(new Event('pagehide'));
	assert.equal(view.beforeUnloadListenerCount(), 0, 'leaving the page removes its draft listener');
	view.flushAnimationFrames();
	assert.equal(view.yamlHighlight.innerHTML, obsoleteHighlight,
		'a queued editor redraw must not update an inactive page');
	assert.equal(view.yamlLineNumbers.textContent, obsoleteNumbers,
		'a queued editor redraw must not renumber an inactive page');

	failRead = false;
	let observers = 0;
	view.browserWindow.ResizeObserver = class {
		observe() { observers++; }
		disconnect() { observers--; }
	};
	for (let i = 0; i < 32; i++) {
		state.operation.createPageScope();
		assert.equal(view.beforeUnloadListenerCount(), 0, 'switching to another view must release the old draft');
		assert.equal(view.pageHideListenerCount(), 0);
		assert.equal(view.resizeListenerCount(), 0);
		assert.equal(view.pendingAnimationFrames(), 0);
		assert.equal(observers, 0);
		const leaveOldView = new Event('beforeunload', { cancelable: true });
		view.dispatchWindowEvent(leaveOldView);
		assert.equal(leaveOldView.defaultPrevented, false,
			'a previous YAML draft must not warn after switching to another view');
		view.render(await view.load());
		assert.equal(view.resizeListenerCount(), 1);
		assert.equal(observers, 1);
		assert.equal(view.beforeUnloadListenerCount(), 0,
			'a freshly loaded YAML view must have no old draft listener');
		view.yamlEditor.value += '# draft\n';
		view.yamlEditor.attrs.input();
		assert.equal(view.pendingAnimationFrames(), 1);
		assert.equal(view.beforeUnloadListenerCount(), 1);
		const leaveDraft = new Event('beforeunload', { cancelable: true });
		view.dispatchWindowEvent(leaveDraft);
		assert.equal(leaveDraft.defaultPrevented, true,
			'the current YAML draft must retain its leave warning');
	}
	state.dispatch('pagehide');
	view.dispatchWindowEvent(new Event('pagehide'));
	assert.equal(observers, 0);
	assert.equal(view.pageHideListenerCount(), 0);
	assert.equal(view.beforeUnloadListenerCount(), 0,
		'leaving YAML must remove its current draft warning');
}

async function testYamlConfirmations() {
	for (const action of [ 'handleReload', 'resetYaml', 'handleSaveClick' ]) {
		const state = loadOperation(), calls = [];
		let confirm, cancel, accept, hidden = 0, retired = 0;
		const view = loadView('yaml', state.operation, {
			createHandlerFn: (owner, method) => (...args) => typeof method === 'function'
				? method.apply(owner, args) : owner[method](...args),
			showModal(_title, children) {
				const buttons = children[1];
				buttons.remove = () => { retired++; };
				cancel = buttons.children[0].attrs.click;
				accept = buttons.children.at(-1);
				confirm = accept.attrs.click;
			},
			hideModal() { hidden++; },
		}, {
			get_yaml() { calls.push('read'); return { content: '# disk', sha256: 'a'.repeat(64) }; },
			reset_yaml() { calls.push('template'); return { content: '# template' }; },
			set_yaml() { calls.push('save'); return { error: 'rejected' }; },
		});
		view.render(await view.load());
		view.yamlEditor.value = '# first';
		view.yamlEditor.attrs.input();
		await view[action]();
		const old = confirm, oldEditor = view.yamlEditor;
		view.render(await view.load());
		view.yamlEditor.value = '# second';
		view.yamlEditor.attrs.input();
		await view[action]();
		const later = confirm, dismissed = hidden;
		oldEditor.attrs.input();
		await old();
		assert.equal(hidden, dismissed, action + ': an obsolete click must not close the current modal');
		view.yamlEditor.value = '# latest';
		view.yamlEditor.attrs.input();
		await later();
		assert.deepEqual(calls, [ 'read', 'read' ], action + ': stale confirmations cannot issue RPCs');
		assert.equal(view.yamlEditor.value, '# latest');
		assert.equal(view.beforeUnloadListenerCount(), 1);
		await view[action]();
		cancel();
		await confirm();
		await view[action]();
		view.yamlEditor.value = '# changed without input';
		await confirm();
		await view[action]();
		const lastHidden = hidden;
		accept.closest = selector => selector === '#modal_overlay' ? {} : null;
		await confirm();
		assert.equal(hidden, lastHidden, 'a hidden dialog must not be closed a second time');
		await view[action]();
		accept.isConnected = false;
		await confirm();
		assert.equal(hidden, lastHidden, 'a replacement modal must stay open');
		assert.equal(retired, 6, 'only our own buttons should be retired, exactly once');
		assert.equal(view.yamlEditor.value, '# changed without input');
		assert.deepEqual(calls, [ 'read', 'read' ], action + ': invalid prompts cannot issue RPCs');
		if (action === 'handleSaveClick') {
			view.yamlEditor.value = view.loadedYaml;
			view.yamlEditor.attrs.input();
			assert.equal(view.beforeUnloadListenerCount(), 0);
			await view.handleSaveClick();
			view.yamlEditor.value = '# silently changed after a clean save prompt';
			await confirm();
			assert.equal(view.beforeUnloadListenerCount(), 1);
			assert.equal(view.draftStatus.hidden, false);
			assert.deepEqual(calls, [ 'read', 'read' ]);
		}
		await view[action]();
		const current = confirm;
		await current();
		await current();
		assert.deepEqual(calls, [ 'read', 'read', {
			handleReload: 'read', resetYaml: 'template', handleSaveClick: 'save',
		}[action] ], action + ': a fresh confirmation must run only once');
		state.dispatch('pagehide');
	}
}

async function testYamlModes() {
	const state = loadOperation();
	const view = loadView('yaml', state.operation, { createHandlerFn: () => () => {} }, {
		get_yaml: () => ({ content: 'key: value\n', sha256: 'a'.repeat(64) }),
	});
	const browser = view.browserWindow;
	let root;
	for (const [ innerWidth, maxTouchPoints ] of [ [ 390, 5 ], [ 1024, 5 ], [ 390, 0 ], [ 1440, 0 ] ]) {
		Object.assign(browser, { innerWidth, navigator: { maxTouchPoints } });
		root = view.render(await view.load());
		assert.equal(view.yamlPlainText, false, 'both touch and desktop editors start with syntax highlighting');
		assert.equal(view.highlightNotice.hidden, true);
		assert.match(view.yamlHighlight.innerHTML, /adguardhome-yaml-key[^>]*>key</);
		assertYamlLineNumbers(view, 2);
	}

	const editor = view.yamlEditor;
	const lines = Array.from({ length: 5000 }, (_, i) => 'key' + i + ': true');
	editor.value = lines.join('\n');
	view.refreshYamlEditor();
	assertYamlLineNumbers(view, 5000);
	const layer = view.yamlHighlight;
	const changed = [];
	const active = new Set([ 0 ]);
	layer.children = lines.map((_, index) => ({
		set innerHTML(value) { changed.push([ index, value ]); },
		classList: { add: () => active.add(index), remove: () => active.delete(index) },
	}));
	Object.defineProperty(layer, 'innerHTML', {
		set(value) { assert.equal(value, '', 'editing one row must not recreate the entire layer'); },
	});
	lines[37] = '示例: <img>';
	editor.value = lines.join('\n');
	editor.selectionStart = editor.value.indexOf('示例');
	editor.attrs.input();
	view.flushAnimationFrames();
	assert.equal(changed.length, 1);
	assert.equal(changed[0][0], 37);
	assert.match(changed[0][1], /&lt;img&gt;/);
	assert.deepEqual([ ...active ], [ 37 ]);

	editor.selectionEnd = editor.value.indexOf('key40:');
	editor.selectionDirection = 'forward';
	editor.attrs.selectionchange();
	assert.deepEqual([ ...active ], [ 40 ], 'selection changes highlight the moving end');
	editor.selectionDirection = 'backward';
	editor.attrs.select();
	assert.deepEqual([ ...active ], [ 37 ]);
	editor.selectionDirection = 'forward';
	editor.attrs.input();
	view.flushAnimationFrames();
	assert.deepEqual([ ...active ], [ 40 ], 'input refresh uses the same selection direction');

	const original = editor.value;
	editor.value += '\nextra: true';
	editor.selectionEnd = editor.value.length;
	editor.attrs.selectionchange();
	assert.equal(view.activeYamlLine, 40, 'early selectionchange must not record a missing mirror row');
	assert.deepEqual([ ...active ], [ 40 ]);
	editor.value = original;

	Object.assign(editor, {
		isConnected: true, scrollLeft: 27, scrollTop: 120,
		selectionEnd: editor.selectionStart + 2, selectionDirection: 'backward',
		getBoundingClientRect: () => ({ left: 64, top: 14 }),
		before(input) { Object.assign(input, { scrollWidth: 350, remove() {} }); },
	});
	layer.append = row => Object.assign(row, { offsetWidth: 351, remove() {} });
	layer.getBoundingClientRect = () => ({ left: 64 - 27, top: 14 - 120 });
	let padding = 12;
	browser.getComputedStyle = element => ({
		borderLeftWidth: '0px', borderTopWidth: '0px', paddingTop: '12px',
		paddingLeft: element === layer ? padding + 'px' : '12px',
	});
	editor.attrs.focus();
	view.flushAnimationFrames();
	assert.equal(view.yamlPlainText, false, 'focus while the stylesheet is pending must not lock in a fallback');
	root.children[0].attrs.load();
	view.flushAnimationFrames();
	assert.equal(view.yamlPlainText, false, 'scrolling alone must not cause a fallback');
	padding += 1;
	view.dispatchWindowEvent(new Event('orientationchange'));
	view.flushAnimationFrames();
	assert.equal(view.yamlPlainText, false, 'tolerate one CSS pixel of rounding');
	padding += 1;
	view.dispatchWindowEvent(new Event('resize'));
	view.flushAnimationFrames();
	assert.equal(view.yamlPlainText, true);
	assertYamlLineNumbers(view, 5000);
	assert.equal(view.yamlLineNumbers.style.transform, 'translateY(-120px)');
	assert.equal(editor, view.yamlEditor);
	assert.equal(editor.value, lines.join('\n'));
	assert.equal(editor.value.slice(editor.selectionStart, editor.selectionEnd), '示例');
	assert.equal(editor.selectionDirection, 'backward');
	assert.equal(editor.scrollLeft, 27);
	assert.equal(editor.scrollTop, 120);
	assert.equal(view.hasDraft(), true);
}

async function testYamlHighlightResume() {
	const state = loadOperation();
	const view = loadView('yaml', state.operation, { createHandlerFn: () => () => {} }, {
		get_yaml: () => ({ content: 'dns:\n', sha256: 'a'.repeat(64) }),
	});
	const timers = new Map();
	let nextTimer = 1;
	Object.assign(view.browserWindow, {
		setTimeout(callback, delay) {
			assert.ok(delay > 0);
			timers.set(nextTimer, callback);
			return nextTimer++;
		},
		clearTimeout(id) { timers.delete(id); },
	});
	view.render(await view.load());
	const editor = view.yamlEditor;
	const input = value => {
		editor.value = value;
		editor.attrs.input();
		view.flushAnimationFrames();
	};
	for (const [ text, extra ] of [
		[ 'a\n'.repeat(4999) + 'b', '\n' ],
		[ 'x'.repeat(32768), 'x' ],
		[ ('x'.repeat(1023) + '\n').repeat(128), 'x' ],
	]) {
		for (let i = 0; i < 3; i++) {
			input(text + extra);
			assert.equal(timers.size, 0, 'a new edit cancels obsolete restoration');
			input(text);
			assert.equal(view.yamlPlainText, true);
			assert.equal(view.yamlHighlight.innerHTML, '');
			assert.equal(timers.size, 1);
		}
		editor.attrs.compositionstart();
		assert.equal(timers.size, 0);
		input(text.slice(0, -1) + '词');
		assert.equal(timers.size, 0, 'do not rebuild during composition');
		editor.attrs.compositionend();
		view.flushAnimationFrames();
		assert.equal(timers.size, 1);
		const [ [ id, restore ] ] = timers;
		timers.delete(id);
		restore();
		assert.equal(view.yamlPlainText, false);
		assert.match(view.yamlHighlight.innerHTML, /词/);
	}
	input('x'.repeat(32769));
	input('x'.repeat(32768));
	assert.equal(timers.size, 1);
	await view.reloadYaml();
	assert.equal(timers.size, 0, 'reload cancels the pending restore');
	assert.equal(view.yamlPlainText, false);
	input('x'.repeat(32769));
	input('x'.repeat(32768));
	assert.equal(timers.size, 1);
	state.dispatch('pagehide');
	assert.equal(timers.size, 0, 'leaving the view cancels the pending restore');
}

async function testYamlVirtualLineNumbers() {
	const state = loadOperation();
	const view = loadView('yaml', state.operation, { createHandlerFn: () => () => {} }, {
		get_yaml: () => ({ content: '#', sha256: 'a'.repeat(64) }),
	});
	const lineHeight = 24, visibleRows = 10;
	Object.assign(view.browserWindow, {
		innerWidth: 390, navigator: { maxTouchPoints: 5 },
		getComputedStyle: () => ({ lineHeight: lineHeight + 'px' }),
	});
	const root = view.render(await view.load());
	const { width: smallWidth } = assertYamlLineNumbers(view, 1);
	const editor = view.yamlEditor;
	const content = '\n'.repeat(512 * 1024);
	const count = content.length + 1;
	Object.assign(editor, {
		isConnected: true, clientHeight: visibleRows * lineHeight, value: content,
		selectionStart: 8, selectionEnd: 19, selectionDirection: 'backward',
	});
	editor.attrs.input();
	root.children[0].attrs.load();
	view.flushAnimationFrames();
	const { first, last, width } = assertYamlLineNumbers(view, count);
	assert.equal(first, 1);
	assert.ok(last >= visibleRows && last <= 128, 'render a bounded window around the visible rows');
	assert.notEqual(width, smallWidth, 'size the gutter for the total number of digits');
	assert.equal(view.yamlPlainText, true);

	for (const top of [ 300000 * lineHeight + 7, (count - visibleRows) * lineHeight, 0 ]) {
		editor.scrollTop = top;
		editor.scrollLeft = 29;
		editor.attrs.scroll();
		view.flushAnimationFrames();
		const range = assertYamlLineNumbers(view, count);
		assert.ok(range.first <= Math.floor(top / lineHeight) + 1);
		assert.ok(range.last >= Math.ceil(top / lineHeight) + visibleRows);
		assert.ok(range.last - range.first < 128, 'scrolling must keep the line-number window bounded');
		assert.equal(range.width, width);
		assert.equal(view.yamlLineNumbers.style.transform,
			'translateY(' + ((range.first - 1) * lineHeight - top) + 'px)',
			'position the first rendered number relative to the scrolled textarea');
		assert.equal(view.yamlEditor, editor);
		assert.equal(editor.value, content);
		assert.deepEqual([ editor.selectionStart, editor.selectionEnd, editor.selectionDirection ], [ 8, 19, 'backward' ]);
		assert.deepEqual([ editor.scrollTop, editor.scrollLeft ], [ top, 29 ]);
	}

	editor.isConnected = false;
	editor.value = '#';
	editor.attrs.input();
	view.flushAnimationFrames();
	assert.equal(assertYamlLineNumbers(view, 1).width, smallWidth);
	assert.equal(view.yamlPlainText, false);
	assert.equal(view.beforeUnloadListenerCount(), 0);
}

async function testYamlTypography() {
	for (const mismatch of [ 'fontFamily', 'fontWeight', 'fontStyle', 'letterSpacing', 'wordSpacing', 'tabSize',
		'textAlign', 'direction', 'measured', 'scalar', 'literal', 'height' ]) {
		const state = loadOperation();
		const view = loadView('yaml', state.operation, { createHandlerFn: () => () => {} }, {
			get_yaml: () => ({ content: 'key: value\n', sha256: 'a'.repeat(64) }),
		});
		const fonts = new EventTarget();
		const browser = view.browserWindow;
		browser.document = { fonts };
		const root = view.render(await view.load());
		const { yamlEditor: editor, yamlHighlight: layer } = view;
		let changed = false, probes = 0;
		editor.isConnected = true;
		editor.getBoundingClientRect = layer.getBoundingClientRect = () => ({ left: 8, top: 12 });
		browser.getComputedStyle = element => ({
			borderLeftWidth: '0px', borderTopWidth: '0px', paddingTop: '12px', paddingLeft: '12px',
			lineHeight: '24px',
			[mismatch]: changed && element === layer ? 'different' : 'same',
		});
		editor.before = input => {
			probes++;
			assert.equal(input.tag, 'textarea');
			assert.doesNotMatch(input.value, /key: value/, 'measurement must never copy YAML');
			input.scrollWidth = 350;
			input.remove = () => probes--;
		};
		layer.append = row => {
			probes++;
			Object.defineProperty(row, 'offsetWidth', { get() {
				assert.match(row.innerHTML, /adguardhome-yaml-key/);
				const different = mismatch === 'measured' ||
					(mismatch === 'scalar' && row.innerHTML.includes('adguardhome-yaml-scalar')) ||
					(mismatch === 'literal' && row.innerHTML.includes('adguardhome-yaml-literal'));
				return changed && different ? 352 : 350;
			} });
			row.offsetHeight = changed && mismatch === 'height' ? 26 : 24;
			row.remove = () => probes--;
		};
		root.children[0].attrs.load();
		view.flushAnimationFrames();
		assert.equal(view.yamlPlainText, false);
		assert.equal(probes, 0);
		changed = true;
		fonts.dispatchEvent(new Event('loadingdone'));
		view.flushAnimationFrames();
		assert.equal(view.yamlPlainText, true, mismatch);
		assertYamlLineNumbers(view, 2);
		assert.equal(probes, 0);
		state.dispatch('pagehide');
		assert.equal(getEventListeners(fonts, 'loadingdone').length, 0);
	}
}

function testDraftNavigation() {
	const state = loadOperation();
	const scope = state.operation.createPageScope();
	scope.attach({ isConnected: true });
	const assigned = [];
	state.window.location.assign = url => assigned.push(url);
	const link = {
		href: 'https://router.example/cgi-bin/luci/admin/services/adguardhome/log',
		getAttribute() { return this.href; },
		protocol: 'https:', origin: state.window.location.origin, hasAttribute() { return false; },
	};
	const click = (props = {}, target = {}) => {
		const event = {
			button: 0, ...props, target: { closest: () => ({ ...link, ...target }) },
			preventDefault() { this.defaultPrevented = true; },
			stopImmediatePropagation() { this.stopped = true; },
		};
		state.dispatch('click', event);
		assert.equal(event.defaultPrevented, event.stopped);
		return !!event.stopped;
	};
	assert.equal(click(), false);
	scope.setDraft(true);
	scope.setDraft(true);
	assert.equal(state.listeners.get('click').length, 1);
	assert.equal(click({ ctrlKey: true }), false);
	assert.equal(click({ button: 1 }), false);
	assert.equal(click({}, { target: '_blank' }), false);
	assert.equal(click({}, { href: '#' }), false);
	assert.equal(click({}, { protocol: 'javascript:' }), false);
	assert.equal(click({}, { hasAttribute: () => true }), false);
	assert.equal(state.rendered.length, 0);
	assert.equal(click(), true, 'an ordinary same-tab LuCI link must wait for confirmation');
	const cancelled = state.rendered.at(-1).child;
	cancelled[0].attrs.click();
	cancelled[2].attrs.click();
	assert.deepEqual(assigned, []);
	assert.equal(state.listeners.get('beforeunload').length, 1);
	assert.equal(click(), true);
	state.rendered.at(-1).child[2].attrs.click();
	assert.deepEqual(assigned, [ link.href ]);
	assert.equal(state.listeners.get('beforeunload').length, 0, 'no double prompt after confirming');
	assert.equal(click(), false);
	scope.setDraft(true);
	assert.equal(click(), true);
	const obsolete = state.rendered.at(-1).child;
	state.operation.createPageScope();
	obsolete[2].attrs.click();
	assert.deepEqual(assigned, [ link.href ], 'discard buttons retired with their view cannot navigate');
	assert.equal(state.listeners.get('click').length, 0);
	assert.equal(state.listeners.get('beforeunload').length, 0);
}

async function main() {
	testDraftNavigation();
	const bfcacheState = loadOperation();
	const scopes = Array.from({ length: 32 }, () => {
		const scope = bfcacheState.operation.createPageScope();
		scope.attach({ isConnected: true });
		return scope;
	});
	const bfcacheScope = scopes.pop();
	assert.equal(scopes.every(scope => !scope.active()), true,
		'replacing a pagehide listener must not reactivate earlier view scopes');
	assert.equal((bfcacheState.listeners.get('pagehide') ?? []).length, 1,
		'same-document navigation must not retain pagehide listeners for old view roots');
	assert.equal((bfcacheState.listeners.get('pageshow') ?? []).length, 1,
		'multiple view scopes must share one BFCache restoration guard');
	bfcacheState.dispatch('pageshow', { persisted: false });
	assert.equal(bfcacheState.reloads(), 0,
		'an ordinary initial pageshow must not reload the view');
	bfcacheState.dispatch('pagehide', { persisted: true });
	assert.equal((bfcacheState.listeners.get('pagehide') ?? []).length, 0,
		'pagehide must remove the remaining one-shot listener');
	assert.equal(bfcacheScope.active(), false,
		'pagehide must permanently invalidate the old page scope');
	bfcacheState.dispatch('pageshow', { persisted: true });
	bfcacheState.dispatch('pageshow', { persisted: true });
	assert.equal(bfcacheState.reloads(), 1,
		'a BFCache restoration must rebuild the LuCI view exactly once');
	assert.equal(bfcacheScope.active(), false,
		'a BFCache restoration must not reactivate old promises or DOM updates');

	for (const removed of [ false, true ]) {
		const page = loadOperation();
		let frame;
		page.window.requestAnimationFrame = callback => { frame = callback; return 1; };
		const root = { isConnected: false };
		const scope = page.operation.createPageScope();
		let cleanups = 0;
		scope.attach(root, () => cleanups++);
		assert.equal(scope.active(), true, 'LuCI has not inserted the rendered root yet');
		root.isConnected = true;
		if (removed)
			root.isConnected = false;
		frame();
		assert.equal(scope.active(), !removed, 'navigation can remove a view before its first frame');
		assert.equal(cleanups, removed ? 1 : 0);
		assert.equal(page.listeners.get('pagehide').length, removed ? 0 : 1);
	}

	const state = loadOperation();
	const root = { isConnected: false };
	const scope = state.operation.createPageScope();
	let cleanups = 0;
	scope.attach(root, () => cleanups++);
	assert.equal(scope.active(), true,
		'a newly rendered root may be checked before LuCI inserts it');
	root.isConnected = true;
	assert.equal(scope.active(), true);
	root.isConnected = false;
	assert.equal(scope.active(), false,
		'a root removed after insertion must invalidate the page scope');
	assert.equal(cleanups, 1, 'release listeners even if navigation leaves the plugin without pagehide');
	root.isConnected = true;
	assert.equal(scope.active(), false, 'a recycled DOM root must not reactivate stale requests');

	const before = state.rendered.length;
	state.operation.failure('stale XHR error');
	assert.equal(state.rendered.length, before,
		'an inactive page must not show a late failure modal');

	const oldRoot = { isConnected: true };
	const oldScope = state.operation.createPageScope();
	assert.equal(cleanups, 1, 'a later view change must not repeat cleanup');
	oldScope.attach(oldRoot);
	const oldTicket = state.operation.start();
	const afterOldStart = state.rendered.length;
	const currentRoot = { isConnected: true };
	const currentScope = state.operation.createPageScope();
	currentScope.attach(currentRoot);
	assert.equal(state.hidden(), 1,
		'a new page scope must dismiss the old pending spinner even without a countdown timer');
	await new Promise(resolve => setTimeout(resolve, 5));
	state.operation.success('late result from old view', oldTicket);
	assert.equal(state.rendered.length, afterOldStart,
		'creating a new scope must cancel the old timer and reject its late result');

	let attempts = 0;
	await assert.rejects(state.operation.requestActive(async () => {
		attempts++;
		throw new Error('XHR request timed out');
	}, currentScope), /XHR request timed out/);
	assert.equal(attempts, 1,
		'ordinary requests must not be replayed after a transport failure');

	const jobMessages = {
		unknown: translated('unknown job state'),
		unavailable: translated('job unavailable: %s'),
		pending: translated('job still pending'),
	};
	const jobEvents = [];
	let jobReads = 0;
	const beforeJobTimers = state.timerDelays.length;
	state.document.hidden = true;
	const completedJob = await state.operation.waitForJob(async (...args) => {
		jobEvents.push(args);
		jobReads++;
		if (jobReads === 1)
			return { state: 'pending' };
		if (jobReads === 2)
			throw new Error('temporary status failure');
		if (jobReads === 3)
			return { state: 'running' };
		return { state: 'done', ok: true };
	}, 'job-token', currentScope, jobMessages);
	assert.equal(completedJob.ok, true);
	assert.deepEqual(jobEvents, Array.from({ length: 4 }, () => [ 'job-token' ]),
		'polling must send only the token and stop after reading a terminal result');
	assert.deepEqual(state.timerDelays.slice(beforeJobTimers), [ 2000, 2000, 2000 ],
		'job polling must continue every two seconds even while the document is hidden');
	state.document.hidden = false;

	{
		const delayed = loadOperation();
		const scope = delayed.operation.createPageScope();
		let reads = 0;
		const check = async () => { reads++; return { state: 'done', ok: true }; };
		const result = delayed.operation.waitForJob(check, 'token', scope, jobMessages, undefined, [ 200, 300 ]);
		delayed.dispatch('pagehide');
		await assert.rejects(result, error => error?.pageInactive === true);
		assert.equal(reads, 0, 'leaving during the initial delay must suppress the first status RPC');

		const nextScope = delayed.operation.createPageScope();
		delayed.document.hidden = true;
		const resumed = delayed.operation.waitForJob(async () => {
			if (++reads === 1) {
				delayed.document.hidden = false;
				return { state: 'running' };
			}
			return { state: 'done', ok: true };
		}, 'token', nextScope, jobMessages, undefined, [ 200, 300 ]);
		assert.equal(reads, 1, 'a hidden tab must not queue an extra throttled timer');
		await resumed;
		assert.deepEqual(delayed.timerDelays, [ 200, 2000 ],
			'restoring visibility must not shorten the second poll after an immediate first read');
	}

	const sharedResult = { state: 'done', ok: true };
	const sharedReads = [];
	const sharedStatus = async (...args) => {
		sharedReads.push(args);
		return sharedResult;
	};
	for (let observer = 0; observer < 2; observer++) {
		const observerOperation = loadOperation().operation;
		assert.equal(await observerOperation.waitForJob(sharedStatus, 'shared-token',
			observerOperation.createPageScope(), jobMessages), sharedResult);
	}
	assert.deepEqual(sharedReads, [ [ 'shared-token' ], [ 'shared-token' ] ],
		'two pages sharing a token must each read its terminal result without consuming it');

	for (const result of [ null, {}, { state: 'invalid' } ]) {
		await assert.rejects(
			state.operation.waitForJob(async () => result, 'token', currentScope, jobMessages),
			/unknown job state/,
		);
	}
	await assert.rejects(
		state.operation.waitForJob(async () => ({ error: 'expired job' }), 'token', currentScope, jobMessages),
		/expired job/,
	);

	let pendingReads = 0;
	const beforePendingTimers = state.timerDelays.length;
	await assert.rejects(state.operation.waitForJob(async () => {
		pendingReads++;
		return { state: 'running' };
	}, 'token', currentScope, jobMessages, undefined, [ 200, 300, 500, 1000 ]), /job still pending/);
	assert.equal(pendingReads, 182, 'extra reads are confined to the short initial window');
	assert.deepEqual(state.timerDelays.slice(beforePendingTimers, beforePendingTimers + 6),
		[ 200, 300, 500, 1000, 2000, 2000 ]);
	assert.equal(state.timerDelays.slice(beforePendingTimers).reduce((sum, delay) => sum + delay, 0), 360000,
		'the retry-delay budget stays at six minutes, excluding RPC response times');

	let resettingReads = 0;
	const resetErrorCount = await state.operation.waitForJob(async () => {
		resettingReads++;
		if (resettingReads === 6)
			return { state: 'running' };
		if (resettingReads === 12)
			return { state: 'done', ok: false, error: 'rejected' };
		throw new Error('temporary status failure');
	}, 'token', currentScope, jobMessages);
	assert.equal(resetErrorCount.ok, false,
		'a terminal failure belongs to the caller, not the transport error path');
	assert.equal(resettingReads, 12,
		'a successful status read must reset the consecutive failure counter');

	let permanentAttempts = 0;
	await assert.rejects(
		state.operation.requestActive(async () => {
			permanentAttempts++;
			const error = new Error('invalid YAML');
			error.name = 'RPCError';
			throw error;
		}, currentScope),
		/invalid YAML/,
	);
	assert.equal(permanentAttempts, 1,
		'a real method failure must remain visible without retry masking');

	const pending = state.operation.requestActive(
		() => Promise.resolve('late reply'),
		currentScope,
	);
	currentRoot.isConnected = false;
	let inactiveError = null;
	await assert.rejects(pending, error => {
		inactiveError = error;
		return error?.pageInactive === true;
	},
		'a reply reaching a destroyed page must be discarded');
	const rejectedScope = state.operation.createPageScope();
	await assert.rejects(state.operation.requestActive(async () => {
		state.dispatch('pagehide');
		throw new Error('obsolete transport error');
	}, rejectedScope), error => error?.pageInactive === true,
		'finally must discard a stale rejection as well as a stale successful reply');
	let obsoleteLoadSettled = false;
	state.operation.abandonInactiveLoad(inactiveError).then(() => {
		obsoleteLoadSettled = true;
	});
	await new Promise(resolve => setTimeout(resolve, 5));
	assert.equal(obsoleteLoadSettled, false,
		'an obsolete LuCI load chain must remain pending instead of rendering an empty old view');

	let inactiveCalls = 0;
	await assert.rejects(state.operation.requestActive(async () => {
		inactiveCalls++;
	}, currentScope), error => error?.pageInactive === true);
	assert.equal(inactiveCalls, 0,
		'an inactive page must not start another request');

	const jobState = loadOperation();
	const jobScope = jobState.operation.createPageScope();
	const jobRoot = { isConnected: true };
	jobScope.attach(jobRoot);
	let terminalReads = 0;
	await assert.rejects(jobState.operation.waitForJob(async () => {
		terminalReads++;
		jobRoot.isConnected = false;
		return { state: 'done', ok: true };
	}, 'token', jobScope, jobMessages), error => error?.pageInactive === true);
	assert.equal(terminalReads, 1,
		'a terminal response owned by an inactive page must not continue polling');

	const operationSource = fs.readFileSync(operationPath, 'utf8');
	assert.doesNotMatch(operationSource,
		/markApplyPending|sessionStorage|MutationObserver|uci-applied|uci-reverted|requestDuringApply/,
		'the RPC-only frontend must not retain the old global UCI apply mechanism');

	const applyEvents = [];
	const overviewOperation = { isPageActive: () => true };
	const overviewUi = {};
	const overviewView = loadView('overview', overviewOperation, overviewUi);
	let resolveSave;
	const savePromise = new Promise(resolve => { resolveSave = resolve; });
	const overviewContext = Object.assign(Object.create(overviewView), { settingsSubmission: null, submitSettings() {
		applyEvents.push('apply');
		return savePromise;
	} });
	const applyPromise = overviewView.handleSaveApply.call(overviewContext, null, '0');
	assert.deepEqual(applyEvents, [ 'apply' ],
		'Save & Apply must start the single RPC settings transaction');
	resolveSave('settings-result');
	assert.equal(await applyPromise, 'settings-result');
	assert.deepEqual(applyEvents, [ 'apply' ],
		'Save & Apply must not invoke a second global LuCI apply path');
	assert.equal(overviewView.handleSave, null,
		'the standalone Save action must remain hidden and must not commit settings');

	for (const kind of [
		'request-transport',
		'status-transport',
		'missing-acceptance',
		'missing-outcome',
		'indeterminate',
		'reload-failure',
		'reset-failure',
		'bad-token',
	]) {
		const result = await runSettingsSubmissionScenario(kind);
		assert.equal(result.context.committedSettings, null,
			`${kind} must discard the stale committed snapshot`);
		assert.equal(result.context.canChangeCredentials(), false);
		assert.equal(result.map.readonly, true,
			`${kind} must lock the visible form until a full reload`);
		assert.equal(result.resetCalls, kind === 'reset-failure' ? 2 : 1,
			`${kind} must redraw the settings form in read-only mode`);
		assert.equal(result.loadCalls, [ 'reload-failure', 'reset-failure' ].includes(kind) ? 1 : 0,
			`${kind} may rebuild option caches only after a confirmed job success`);
		assert.equal(result.failures.length, 1,
			`${kind} must show one explicit settings failure`);
		assert.equal(result.successes, 0);

		await result.view.submitSettings.call(result.context);
		assert.equal(result.setCalls, 1,
			`${kind} must reject another submission locally after invalidating CAS state`);
	}

	const statusTransport = await runSettingsSubmissionScenario('status-transport');
	assert.equal(statusTransport.statusCalls, 6,
		'settings status transport failures must be bounded before the form is locked');
	assert.deepEqual(statusTransport.timerDelays, [ 200, 2000, 2000, 2000, 2000, 2000 ],
		'ordinary Apply must back off immediately after a status transport error');
	const leftSettings = await runSettingsSubmissionScenario('leave-reload');
	assert.equal(leftSettings.context.committedSettings.revision, 'a'.repeat(64));
	assert.equal(leftSettings.failures.length, 0);
	assert.equal(leftSettings.successes, 0, 'a form reload must not report Apply results after leaving the page');

	const successfulSettings = await runSettingsSubmissionScenario('success');
	assert.equal(successfulSettings.failures.length, 0);
	assert.equal(successfulSettings.successes, 1);
	assert.equal(successfulSettings.resetCalls, 1,
		'a successful transaction must redraw the authoritative settings once');
	assert.equal(successfulSettings.loadCalls, 1,
		'a successful transaction must reload JSONMap option caches once');
	assert.equal(successfulSettings.context.committedSettings?.revision, 'b'.repeat(64));
	assert.equal(successfulSettings.context.committedSettings.workDir, '/mnt/storage/AdGuardHome');
	assert.deepEqual(successfulSettings.setArguments, [
		false,
		'/mnt/storage/AdGuardHome',
		true,
		'redirect',
		true,
		77,
		'a'.repeat(64),
		false,
		false,
	], 'the frontend settings update must not submit the derived config_file');
	for (const mode of [ '0', '1' ]) {
		const result = await runSettingsSubmissionScenario('success', mode);
		assert.deepEqual(result.setArguments, [
			...successfulSettings.setArguments.slice(0, -2), mode === '1', false,
		], `Apply mode ${mode} must propagate its restart choice to the settings RPC`);
		assert.equal(result.setCalls, 1, 'each Apply action must submit exactly one transaction');
		assert.deepEqual(result.timerDelays, mode === '1' ? [ 1000 ] : [ 200 ],
			'forced restart waits for startup before its first status read');
		assert.equal(result.failures.length, 0);
		assert.equal(result.successes, 1);
	}
	assert.equal(successfulSettings.values.get('config.work_dir'), '/mnt/storage/AdGuardHome',
		'the visible JSON model must contain the authoritative work directory');
	assert.equal(successfulSettings.values.get('luci.memory_writeback_interval'), '77',
		'the visible JSON model must contain the authoritative write-back interval');
	assert.equal(successfulSettings.visibleValues.get('config.enabled'), '0',
		'the redrawn enabled flag must show the authoritative value');
	assert.equal(successfulSettings.visibleValues.get('config.work_dir'), '/mnt/storage/AdGuardHome',
		'the redrawn work directory must show the authoritative value');
	assert.equal(successfulSettings.visibleValues.get('config.verbose'), '1',
		'the redrawn verbose flag must show the authoritative value');
	assert.equal(successfulSettings.visibleValues.get('luci.redirect'), 'redirect',
		'the redrawn DNS mode must show the authoritative value');
	assert.equal(successfulSettings.visibleValues.get('luci.run_from_memory'), '1',
		'the redrawn memory checkbox must show the authoritative value without a browser refresh');
	assert.equal(successfulSettings.visibleValues.get('luci.memory_writeback_interval'), '77',
		'dependent fields must redraw from the authoritative option cache');

	for (const name of [ 'overview', 'yaml', 'log', 'core' ]) {
		const source = fs.readFileSync(path.join(
			packageRoot,
			`htdocs/luci-static/resources/view/adguardhome/${name}.js`
		), 'utf8');
		assert.match(source, /operation\.createPageScope\(\)/,
			`${name} must establish a page lifecycle scope`);
		assert.match(source, /const pageScope = operation\.createPageScope\(\);/,
			`${name} must retain the lifecycle scope created by load`);
		assert.match(source, /pageScope\.attach\(/,
			`${name} must attach its rendered root to the lifecycle scope`);
		assert.match(source, /operation\.isPageActive\(pageScope\)/,
			`${name} render must reject results owned by a stale load scope`);
		assert.match(source, /operation\.isPageActive\(/,
			`${name} must guard asynchronous DOM updates`);
		assert.match(source, /operation\.abandonInactiveLoad\(/,
			`${name} must prevent an obsolete load continuation from rendering`);
		// Log and core status use inline feedback, without an apply modal.
		if (name === 'log' || name === 'core')
			continue;
		assert.match(source, /const operationTicket = operation\.start\(\)/,
			`${name} must retain the operation ticket for its long request`);
		assert.match(source, /operation\.success\([\s\S]*?operationTicket[\s\S]*?\)/,
			`${name} success must be scoped to its originating operation ticket`);
		assert.match(source, /operation\.failure\([\s\S]*?operationTicket[\s\S]*?\)/,
			`${name} failure must be scoped to its originating operation ticket`);
	}

	const overview = fs.readFileSync(path.join(
		packageRoot,
		'htdocs/luci-static/resources/view/adguardhome/overview.js'
	), 'utf8');
	assert.match(
		overview,
		/handleSave:\s*null,[\s\S]*?handleSaveApply\(ev, mode\)\s*\{[\s\S]*?this\.submitSettings\(mode === '1'\)/,
		'only Save & Apply may start the RPC-backed settings transaction',
	);
	assert.doesNotMatch(overview, /return this\.handleSave\(\)/,
		'Save & Apply must not delegate to a standalone Save action');
	assert.doesNotMatch(overview, /operation\.markApplyPending\(|ui\.changes\.apply\(/,
		'the settings page must not enter LuCI global UCI apply');
	assert.match(
		overview,
		/result\?\.indeterminate === true[\s\S]*?throw uncertainSettingsUpdateError[\s\S]*?error\?\.settingsUpdateUncertain === true[\s\S]*?this\.committedSettings = null;[\s\S]*?map\.readonly = true;[\s\S]*?await map\.reset\(\);/,
		'an indeterminate settings update must invalidate the stale CAS state and lock the form until reload',
	);
	assert.match(
		overview,
		/operation\.waitForJob\(callGetSettingsUpdate,[\s\S]*?uncertainSettingsUpdateError,/,
		'lost settings job status must preserve the uncertain update error semantics',
	);
	assert.match(
		overview,
		/response\.token[\s\S]*?throw uncertainSettingsUpdateError\([\s\S]*?did not return a valid status token/,
		'every accepted settings apply must return a valid coordinator status token',
	);
	assert.match(
		overview,
		/async function reloadSettingsMap\(map, settings, scope\)\s*\{\s*updateSettingsMap\(map, settings\);[\s\S]*?await map\.load\(\);\s*if \(operation\.isPageActive\(scope\)\)\s*return map\.reset\(\);\s*\}/,
		'the settings redraw must reload JSONMap option caches before resetting the form',
	);
	assert.match(
		overview,
		/const revision = this\.committedSettings\?\.revision;[\s\S]*?typeof revision !== 'string'[\s\S]*?Reload this page before applying settings again/,
		'a settings form whose reconciliation failed must reject another submission locally',
	);
	assert.doesNotMatch(overview, /require uci|uci\.load\(|new form\.Map\(/,
		'the settings page must not read or write UCI directly');
	assert.match(overview, /new form\.JSONMap\(/,
		'the settings page must render from an RPC-owned local JSON model');
	assert.match(overview, /map\.readonly = !settings \|\| !L\.hasViewPermission\(\);/,
		'the local JSON settings model must honor the menu write permission');
	assert.match(
		overview,
		/poll\.remove\(this\.statusPollCallback\)[\s\S]*?this\.statusPollCallback = statusPollCallback;[\s\S]*?poll\.add\(statusPollCallback, POLL_INTERVAL\);/,
		'the settings view must replace its previous status poll callback',
	);
	assert.match(
		overview,
		/if \(!operation\.isPageActive\(pageScope\)\) \{\s*removeStatusPoll\(\);\s*return;\s*\}/,
		'an inactive settings page must unregister its status poll callback',
	);
	assert.match(
		overview,
		/const rendered = await map\.render\(\);\s*if \(!operation\.isPageActive\(pageScope\)\)\s*return operation\.abandonInactiveLoad\(operation\.pageInactiveError\(\)\);/s,
		'the async settings form must not render after its page scope becomes stale',
	);
	const yaml = fs.readFileSync(path.join(
		packageRoot,
		'htdocs/luci-static/resources/view/adguardhome/yaml.js'
	), 'utf8');
	assert.doesNotMatch(yaml, /inactive:\s*true/,
		'an inactive YAML load must not render an empty editor');

	await testYamlTemplateReset();
	await testYamlSubmissions();
	await testYamlPolling();
	await testYamlPayloadLimits();
	await testYamlReadback();
	await testMemoryWriteback();
	await testYamlEditing();
	await testYamlConfirmations();
	await testYamlModes();
	await testYamlHighlightResume();
	await testYamlVirtualLineNumbers();
	await testYamlTypography();
	console.log('navigation lifecycle, shared job polling and settings/YAML reconciliation tests passed');
}

main().catch(error => {
	console.error(error);
	process.exitCode = 1;
});
