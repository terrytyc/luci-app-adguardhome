'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { translated } = require('./lib/helpers');

const packageRoot = path.resolve(__dirname, '..');
const modulePath = path.join(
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
	LuCIClass.isSubclass = candidate =>
		typeof candidate === 'function' && candidate.prototype instanceof LuCIClass;
	return LuCIClass;
}

function loadOperation() {
	const source = fs.readFileSync(modulePath, 'utf8');
	const LuCIClass = createLuCIClass();
	const rendered = [];
	const timers = new Map();
	let nextTimer = 1;
	let hidden = 0;

	const fakeWindow = {
		setTimeout(callback, delay) {
			const id = nextTimer++;
			timers.set(id, { callback, delay });
			return id;
		},
		clearTimeout(id) {
			timers.delete(id);
		},
	};
	const fakeUi = {
		showModal(title, child, ...classes) {
			const record = { title, child: Array.isArray(child) ? child[0] : child, content: child, classes, headingRemoved: false };
			rendered.push(record);
			return { firstElementChild: { remove() { record.headingRemoved = true; } } };
		},
		hideModal() {
			hidden++;
		},
	};
	const sandbox = {
		E: (tag, attrs, child) => ({ tag, attrs, text: String(child), textChildren: Array.isArray(child),
			children: Array.isArray(child) ? child : [ child ] }),
		L: { env: { apply_display: 2 } },
		Number,
		String,
		_: translated,
		window: fakeWindow,
	};
	vm.createContext(sandbox);
	const ModuleClass = vm.runInContext(
		'(function(window, document, L, baseclass, ui) {\n' + source +
			'\n}).call(globalThis, window, null, L, LuCIClass, fakeUi)',
		Object.assign(sandbox, { LuCIClass, fakeUi }),
		{ filename: modulePath }
	);
	assert.equal(LuCIClass.isSubclass(ModuleClass), true,
		'operation resource must yield an L.Class constructor');

	return {
		operation: new ModuleClass(),
		rendered,
		timers,
		advanceOne() {
			const entry = timers.entries().next().value;
			assert.ok(entry, 'expected a pending timer');
			const [ id, timer ] = entry;
			timers.delete(id);
			timer.callback();
		},
		hidden: () => hidden,
	};
}

const state = loadOperation();
const custom = loadOperation();
{
	const fast = loadOperation();
	const feedback = { isConnected: true, textContent: '' };
	const first = fast.operation.start();
	fast.operation.success(undefined, first, feedback);
	assert.equal(fast.hidden(), 1, 'a successful Apply must release the modal immediately');
	assert.equal(fast.rendered.length, 1);
	assert.equal(feedback.textContent, 'Configuration changes applied.');
	const expireFirst = fast.timers.values().next().value.callback;
	const second = fast.operation.start();
	assert.equal(feedback.textContent, '', 'the next operation retires any previous feedback');
	fast.operation.success('stale', first, feedback);
	assert.equal(feedback.textContent, '');
	fast.operation.success('done', second, feedback);
	expireFirst();
	assert.equal(feedback.textContent, 'done');
	fast.advanceOne();
	assert.equal(feedback.textContent, '');
	assert.equal(fast.hidden(), 2, 'expiring a status message must never close another dialog');
}
custom.operation.start('Writing memory data back…');
assert.equal(custom.rendered.at(-1).child.text, 'Writing memory data back…');
assert.deepEqual(custom.rendered.at(-1).classes, [ 'alert-message', 'notice', 'spinning' ]);
const initialTicket = state.operation.start();
assert.equal(state.rendered.at(-1).child.text,
	'Applying configuration changes…');
assert.deepEqual(state.rendered.at(-1).classes,
	[ 'alert-message', 'notice', 'spinning' ]);
assert.equal(state.rendered.at(-1).child.tag, 'p');
assert.equal(state.rendered.at(-1).headingRemoved, true, 'pending status must not retain the theme-colored empty title');
assert.equal(state.timers.size, 0,
	'pending operations must wait for a real result without repaint or countdown timers');
assert.equal(state.rendered.length, 1);
assert.equal(state.operation._modalContent, state.rendered.at(-1).child,
	'a pending operation without a timer must still own its visible modal');

state.operation.success(undefined, initialTicket);
assert.equal(state.hidden(), 1, 'missing feedback must still release the pending modal immediately');
assert.equal(state.operation._modalContent, null);
assert.equal(state.timers.size, 0);
const feedback = { isConnected: false, textContent: '' };
state.operation.success('stale', null, feedback);
assert.equal(feedback.textContent, '');
assert.equal(state.rendered.length, 1, 'never open a replacement modal for a missing or detached target');
assert.equal(state.timers.size, 0);

feedback.isConnected = true;
state.operation.success('saved, reload required', null, feedback);
assert.equal(feedback.textContent, 'saved, reload required');
assert.equal(state.timers.values().next().value.delay, 2000);
state.advanceOne();
assert.equal(feedback.textContent, '');
assert.equal(state.hidden(), 1, 'expiring a status must not dismiss another modal');

const errorText = 'failed: <img src=x onerror=alert(1)> & text';
state.operation.failure(errorText);
assert.equal(state.rendered.at(-1).child.textChildren, true,
	'LuCI interprets scalar children as HTML; operation messages must use a text-child array');
assert.equal(state.rendered.at(-1).child.text, errorText);
assert.deepEqual(state.rendered.at(-1).classes, [ 'alert-message', 'error' ]);
assert.equal(state.rendered.at(-1).headingRemoved, true, 'failure status must not retain an empty title');
assert.equal(state.timers.size, 0, 'failure status must remain until dismissed');
const dismissFailure = state.rendered.at(-1).content[1].children[0].attrs.click;
dismissFailure();
assert.equal(state.hidden(), 2, 'failure status must close by explicit action');

const staleTicket = state.operation.start();
state.operation.success('first result', staleTicket, feedback);
const staleClose = state.timers.values().next().value.callback;
const currentTicket = state.operation.start();
assert.equal(state.timers.size, 0,
	'a new pending operation must cancel the previous result-close timer');
const currentRenderCount = state.rendered.length;
staleClose();
dismissFailure();
state.operation.failure('obsolete result', staleTicket);
assert.equal(state.rendered.length, currentRenderCount);
assert.equal(state.hidden(), 3,
	'an old result-close callback must not hide the current pending modal');
assert.equal(state.operation._modalContent, state.rendered.at(-1).child);
state.operation.failure('current result', currentTicket);
assert.equal(state.rendered.at(-1).child.text, 'current result');
assert.equal(state.timers.size, 0);
state.rendered.at(-1).content[1].children[0].attrs.click();
assert.equal(state.hidden(), 4);

state.operation.success('saved', null, feedback);
state.rendered.at(-1).child.isConnected = false;
state.advanceOne();
assert.equal(state.hidden(), 4, 'the result timer must not close a subsequent YAML confirmation');
assert.equal(state.operation._modalContent, null);
state.operation.failure('retry');
const replaced = state.rendered.at(-1);
replaced.child.isConnected = false;
replaced.content[1].children[0].attrs.click();
assert.equal(state.hidden(), 4, 'a stale close control must not close a replacement dialog');

const overview = fs.readFileSync(path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/overview.js'
), 'utf8');
const yaml = fs.readFileSync(path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/yaml.js'
), 'utf8');
const log = fs.readFileSync(path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/log.js'
), 'utf8');

for (const [ name, source ] of [ [ 'overview', overview ], [ 'yaml', yaml ], [ 'log', log ] ]) {
	assert.match(source, /require adguardhome\.operation as operation/,
		`${name} view must use the shared operation status`);
	if (name === 'log')
		continue;
	assert.match(source, /operation\.start\(\)/,
		`${name} view must show operation progress`);
	assert.match(source, /operation\.success\(/,
		`${name} view must show operation success`);
	assert.match(source, /operation\.failure\(/,
		`${name} view must show operation failure`);
}

assert.match(overview, /Change Username and Password/);
assert.doesNotMatch(overview,
	/Changes the password for the admin account stored in AdGuardHome\.yaml/);
assert.doesNotMatch(overview,
	/HTTP keeps the host used to access LuCI and uses the port from YAML http\.address/);
const operationSource = fs.readFileSync(modulePath, 'utf8');
assert.match(operationSource, /const JOB_POLL_INTERVAL = 2000;/);
assert.match(operationSource, /const JOB_POLL_LIMIT = 180;/);
assert.match(operationSource, /\+\+consecutiveErrors >= 6/);
assert.doesNotMatch(operationSource, /APPLY_WAIT_SECONDS|Date\.now|remaining|%ds/,
	'apply progress must be driven by the job result, not a guessed deadline');
assert.match(overview, /operation\.waitForJob\(callGetYamlUpdate,/);
assert.match(overview, /operation\.waitForJob\(callGetSettingsUpdate,/);
assert.match(overview, /operation\.waitForJob\(callGetMemoryWriteback,/);
assert.match(yaml, /operation\.waitForJob\(callGetYamlUpdate,/);
assert.doesNotMatch(overview + yaml, /POLL_LIMIT|consecutiveErrors/,
	'all three update flows must share the bounded job polling implementation');
assert.doesNotMatch(log, /operation\.(?:start|success|failure)\(/,
	'read-only log refreshes must not show an apply countdown or apply result');
const reloadBody = yaml.slice(yaml.indexOf('\tasync handleReload('), yaml.indexOf('\tasync reloadYaml('));
assert.doesNotMatch(reloadBody, /operation\.(?:start|success|failure)\(/,
	'reloading YAML from disk must not claim configuration changes were applied');
assert.doesNotMatch(overview, /this\.settingsRevision/,
	'the authoritative settings snapshot must own its revision');
assert.doesNotMatch(log, /this\.logLines/,
	'the selected line count must come directly from the select control');

console.log('operation status and view integration tests passed');
