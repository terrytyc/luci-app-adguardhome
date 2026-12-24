'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { extractFunction } = require('./lib/source');
const { translated } = require('./lib/helpers');

const packageRoot = path.resolve(__dirname, '..');
const rpcPath = path.join(
	packageRoot,
	'root/usr/share/rpcd/ucode/luci.adguardhome'
);
const viewPath = path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/log.js'
);
const rpcSource = fs.readFileSync(rpcPath, 'utf8');
const viewSource = fs.readFileSync(viewPath, 'utf8');

function loadLogView(handler) {
	const failures = [];
	const notifications = [];
	const successes = [];
	const scope = { attach: node => node };
	const operation = {
		stylesheet: () => 'adguardhome/style.css?v=mock',
		createPageScope: () => scope,
		isPageActive: () => true,
		isPageInactiveError: error => error?.pageInactive === true,
		pageInactiveError: () => Object.assign(new Error('inactive'), { pageInactive: true }),
		abandonInactiveLoad: error => { throw error; },
		requestActive: request => request(),
		start: () => ({}),
		failure: message => failures.push(String(message)),
		success: message => successes.push(String(message)),
	};
	const rpc = {
		declare: specification => async (...args) => handler(specification.method, ...args),
	};
	const ui = {
		createHandlerFn: () => () => {},
		addNotification(_title, node, level) {
			notifications.push({ level, text: String(node.textContent ?? '') });
		},
	};
	const element = (tag, attrs = {}, children = []) => {
		const childList = Array.isArray(children) ? children : [ children ];
		const text = childList.map(child => {
			if (child != null && typeof child === 'object' && 'textContent' in child)
				return child.textContent;
			return String(child ?? '');
		}).join('');
		return {
			tag,
			attrs,
			children: childList,
			disabled: attrs?.disabled != null,
			scrollTop: null,
			textContent: text,
			value: text,
			rows: attrs.rows,
			wrap: attrs.wrap,
		};
	};
	const view = { extend: definition => definition };
	const sandbox = {
		E: element,
		L: { resource: path => path },
		_: translated,
		operation,
		rpc,
		ui,
		view,
	};
	vm.createContext(sandbox);
	const definition = vm.runInContext(
		'(function(operation, rpc, ui, view, E, _) {\n' + viewSource +
			'\n}).call(globalThis, operation, rpc, ui, view, E, _)',
		sandbox,
		{ filename: viewPath },
	);

	return { definition, failures, notifications, successes };
}

async function testLogPresentation() {
	let queries = 0;
	let refreshed = false;
	const state = loadLogView(async (method, source, lines) => {
		assert.equal(method, 'get_log');
		queries++;
		assert.equal(source, 'both');
		assert.equal(lines, queries === 3 ? 500 : 100);
		return {
			core: { log: refreshed ? 'newest\noldest' : '', source: 'core', lines: 0 },
			plugin: { log: '', source: 'plugin', lines: 0 },
		};
	});
	const view = state.definition;
	const root = view.render(await view.load());
	assert.equal(root.attrs.class, 'adguardhome-view');
	assert.equal(root.children[0].attrs.href, 'adguardhome/style.css?v=mock');
	const toolbar = root.children[3].children[0];
	assert.equal(toolbar.attrs.class, 'adguardhome-actions adguardhome-log-toolbar');
	const wrapLabel = toolbar.children[1];
	const wrap = wrapLabel.children[1];
	assert.equal(String(wrapLabel.children[0]), 'Wrap lines');
	assert.equal(wrap.attrs.type, 'checkbox');
	const details = root.children.filter(node => node.tag === 'details');
	assert.equal(details.length, 2);
	for (const section of details) {
		assert.equal(section.attrs.open, true);
		assert.equal(section.children[0].tag, 'summary');
		section.attrs.open = false;
	}
	for (const output of Object.values(view.logOutputs)) {
		assert.equal(String(output.value), 'No log output.', 'an empty success remains distinct from a failed read');
		assert.equal(output.rows, 1, 'empty logs must not reserve a large blank editor');
		assert.equal(output.wrap, 'off');
		assert.match(output.attrs.class, /adguardhome-log-output/);
	}
	wrap.attrs.change({ target: { checked: true } });
	assert.equal(view.logOutputs.core.wrap, 'soft');
	assert.equal(view.logOutputs.plugin.wrap, 'soft');
	wrap.attrs.change({ target: { checked: false } });
	assert.equal(view.logOutputs.core.wrap, 'off');
	assert.equal(queries, 1, 'folding and wrapping must not issue log queries');
	view.lineSelect.value = '100';
	refreshed = true;
	await view.handleRefresh();
	assert.equal(queries, 2, 'manual refresh needs a single combined log request');
	assert.equal(view.logOutputs.core.rows, 20);
	assert.equal(view.logOutputs.plugin.rows, 1);
	assert.equal(view.logOutputs.core.scrollTop, 0);
	view.lineSelect.value = '500';
	const selection = view.lineSelect.attrs.change();
	assert.equal(view.lineSelect.disabled, true);
	await selection;
	assert.equal(view.lineSelect.disabled, false);
	assert.equal(queries, 3, 'selecting a new line count refreshes both logs in one call');
	for (const summary of Object.values(view.logSummaries))
		assert.match(String(summary.textContent), /up to 500 lines/);
}

async function testLogErrorPresentation() {
	const initialFailure = loadLogView(async (method, source) => {
		assert.equal(method, 'get_log');
		return { core: { error: 'core reader failed' }, plugin: { error: 'plugin reader failed' } };
	});
	const failedLoad = await initialFailure.definition.load.call(initialFailure.definition);
	initialFailure.definition.render.call(initialFailure.definition, failedLoad);
	assert.equal(String(initialFailure.definition.logOutputs.core.attrs['aria-label']), 'AdGuard Home Core Log');
	assert.equal(String(initialFailure.definition.logOutputs.plugin.attrs['aria-label']), 'Plugin Runtime Log');
	assert.equal(initialFailure.notifications.length, 2,
		'initial core and plugin reader failures must each produce a visible notification');
	assert.deepEqual(initialFailure.notifications.map(item => item.level), [ 'error', 'error' ]);
	assert.match(initialFailure.notifications[0].text, /Unable to read the AdGuard Home core log: core reader failed/);
	assert.match(initialFailure.notifications[1].text, /Unable to read the plugin runtime log: plugin reader failed/);

	for (const source of [ 'core', 'plugin' ]) {
		assert.equal(initialFailure.definition.logOutputs[source].value, '',
			'a failed read must not claim the system log is empty');
		assert.equal(initialFailure.definition.logSummaries[source].textContent, 'Unable to read the system log');
	}
	await initialFailure.definition.handleRefresh();
	assert.equal(initialFailure.notifications.length, 2, 'a continuing failure must not stack notifications');
	assert.equal(initialFailure.definition.logSummaries.core.textContent, 'Unable to read the system log',
		'retrying a failed initial load cannot imply that older results exist');

	let refresh = false;
	const partialFailure = loadLogView(async (_method, source) => {
		if (!refresh)
			return {
				core: { log: 'core-old', lines: 1, source: 'core' },
				plugin: { log: 'plugin-old', lines: 1, source: 'plugin' },
			};
		if (source === 'both')
			return { core: { error: 'core refresh failed' }, plugin: { retry: true } };
		assert.equal(source, 'plugin');
		return { log: 'plugin-new', lines: 1, source };
	});
	const initial = await partialFailure.definition.load.call(partialFailure.definition);
	partialFailure.definition.render.call(partialFailure.definition, initial);
	assert.equal(partialFailure.definition.logOutputs.core.value, 'core-old');
	assert.equal(partialFailure.definition.logOutputs.plugin.value, 'plugin-old');
	assert.equal(partialFailure.definition.logOutputs.plugin.textContent, '',
		'the first log must not remain in the defaultValue text node across refreshes');
	partialFailure.definition.lineSelect.value = '100';
	refresh = true;
	await partialFailure.definition.handleRefresh.call(partialFailure.definition);
	assert.equal(partialFailure.definition.logOutputs.core.value, 'core-old',
		'a failed core refresh must preserve the previously displayed core log');
	assert.equal(partialFailure.definition.logOutputs.plugin.value, 'plugin-new',
		'a successful plugin refresh must still update independently');
	assert.equal(partialFailure.failures.length, 0,
		'a read-only refresh must not open an application failure modal');
	assert.equal(partialFailure.notifications.length, 1);
	assert.equal(partialFailure.notifications[0].level, 'error');
	assert.match(partialFailure.notifications[0].text, /Unable to read the AdGuard Home core log: core refresh failed/);
	assert.equal(partialFailure.successes.length, 0,
		'a partial refresh failure must not be reported as a successful refresh');

	const view = partialFailure.definition;
	assert.equal(view.logSummaries.core.className, 'label warning');
	assert.equal(String(view.logSummaries.core.textContent), 'Refresh failed. Showing the previous result.');
	assert.equal(view.logSummaries.plugin.textContent, 'Showing up to 100 lines (1 returned).');
	view.lineSelect.value = '500';
	await view.handleRefresh();
	assert.equal(partialFailure.notifications.length, 1);
	assert.equal(view.logOutputs.core.value, 'core-old');
	assert.equal(String(view.logSummaries.core.textContent), 'Refresh failed. Showing the previous result.');
	assert.equal(view.logSummaries.plugin.textContent, 'Showing up to 500 lines (1 returned).');
	refresh = false;
	await view.handleRefresh();
	assert.equal(view.logSummaries.core.textContent, 'Showing up to 500 lines (1 returned).',
		'a successful retry must clear the warning even for unchanged content');
	assert.equal(view.logSummaries.core.className, '');
	refresh = true;
	await view.handleRefresh();
	assert.equal(partialFailure.notifications.length, 2, 'a new failure after recovery must be reported');

	for (const broken of [ { source: 'core', lines: 0 }, { source: 'core', log: '', lines: null } ]) {
		let reads = 0;
		const state = loadLogView(() => ({
			core: ++reads === 1 ? { source: 'core', log: 'keep me', lines: 1 } : broken,
			plugin: { source: 'plugin', log: 'updated', lines: 1 },
		}));
		const view = state.definition;
		view.render(await view.load());
		const pending = view.handleRefresh();
		await view.handleRefresh();
		await pending;
		assert.equal(reads, 2, 'one refresh at a time, even when called without a button');
		assert.equal(view.logOutputs.core.value, 'keep me');
		assert.equal(view.lineSelect.disabled, false);
		assert.match(state.notifications[0].text, /log source response was invalid/);
	}
}

const helpers = [
	'requested_log_lines',
	'requested_log_source',
	'bounded_reader', 'append_log_line', 'read_logs', 'log_result',
].map(name => extractFunction(rpcSource, name)).join('\n');

const MAX_LOG_LENGTH = 512 * 1024;
let logInput = '';
let logStatus = 0;
let stalled = false;
let logProcess;
const sandbox = {
	MAX_LOG_LENGTH,
	type(value) {
		if (Number.isInteger(value))
			return 'int';
		return Array.isArray(value) ? 'array' : typeof value;
	},
	length: value => value.length,
	split: (value, separator) => value.split(separator),
	push: (array, value) => array.push(value),
	shift: array => array.shift(),
	slice: (array, start, end) => array.slice(start, end),
	match: (line, re) => line.match(re),
	reverse: array => Array.from(array).reverse(),
	join: (separator, array) => array.join(separator),
	substr: (value, start, count) => value.substr(start, count),
	index: (value, search) => value.indexOf(search),
	create_pipe: () => [ 8, 9 ].map(fd => ({ fileno: () => fd, close() {} })),
	popen(command, mode) {
		assert.equal(mode, 'r');
		// Supply the watchdog's inherited descriptors and substitute logd.
		const reader = stalled ? 'sleep 15' : `busybox grep -E "$2"; return ${logStatus}`;
		const setup = `
			dir=$(busybox mktemp -d) || exit 1
			busybox mkfifo "$dir/watch" || exit 1
			exec 8<>"$dir/watch" 9>&8
			busybox rm "$dir/watch" && busybox rmdir "$dir" || exit 1
		`;
		// WSL may launch the shell as a process-group leader. In that
		// case util-linux setsid forks and must wait for the real command.
		const script = setup + command
			.replace('/usr/bin/setsid /bin/sh', process.platform === 'win32'
				? '/usr/bin/setsid --wait busybox ash' : '/usr/bin/setsid busybox ash')
			.replace('guard=$!', `guard=$!\nlogread() { ${reader}; }`)
			.replace('/sbin/logread', 'logread');
		const args = [ 'ash', '-c', script ];
		const distro = process.env.WSL_DISTRO_NAME ? [ '-d', process.env.WSL_DISTRO_NAME ] : [];
		logProcess = process.platform === 'win32'
			? spawnSync('wsl.exe', [ ...distro, '--exec', 'busybox', ...args ], { input: logInput, encoding: 'utf8', windowsHide: true, timeout: 8000 })
			: spawnSync('busybox', args, { input: logInput, encoding: 'utf8', timeout: 8000 });
		assert.ifError(logProcess.error);
		let offset = 0;
		return {
			read(limit) {
				assert.equal(limit, 8192);
				const chunk = logProcess.stdout.slice(offset, offset + limit);
				offset += chunk.length;
				return chunk;
			},
			close: () => logProcess.status,
		};
	},
};
vm.createContext(sandbox);
vm.runInContext(`${helpers}\nthis.testHelpers = {
	requested_log_lines,
	requested_log_source,
	read_log: (lines, source) => log_result(read_logs({
		core: source === 'plugin' ? 0 : lines, plugin: source === 'core' ? 0 : lines,
	}), source, lines),
};`, sandbox, { filename: rpcPath });

const tested = sandbox.testHelpers;
assert.equal(tested.requested_log_lines(1), 100);
assert.equal(tested.requested_log_lines(100), 100);
assert.equal(tested.requested_log_lines(101), 300);
assert.equal(tested.requested_log_lines(300), 300);
assert.equal(tested.requested_log_lines(301), 500);
assert.equal(tested.requested_log_lines(9999), 500);
assert.equal(tested.requested_log_lines('500'), 100);

assert.equal(tested.requested_log_source('core'), 'core');
assert.equal(tested.requested_log_source('plugin'), 'plugin');
assert.equal(tested.requested_log_source('all'), 'core');
assert.equal(tested.requested_log_source(undefined), 'core');

assert.equal(tested.requested_log_source('both'), 'both');
logInput = 'AdGuardHome: oldest\n' + 'AdGuardHome[1]: repeated\n'.repeat(900) + 'AdGuardHome: latest\n';
const pair = tested.read_log(100, 'both');
assert.equal(pair.plugin.log, 'AdGuardHome: latest\nAdGuardHome: oldest');
assert.equal(pair.core.lines, 100);
logInput = 'AdGuardHome[1]: oldest\nAdGuardHome: plugin\nAdGuardHome[1]: newest\n';
for (const source of [ 'core', 'plugin' ]) {
	const result = tested.read_log(100, source);
	assert.equal(result.log, source === 'core'
		? 'AdGuardHome[1]: newest\nAdGuardHome[1]: oldest' : 'AdGuardHome: plugin');
	assert.equal(result.lines, source === 'core' ? 2 : 1);
	assert.equal(result.source, source);
}
const largeLines = Array.from({ length: 500 }, (_, i) =>
	`AdGuardHome[1]: ${String(i).padStart(3, '0')}:`.padEnd(1104, 'x'));
logInput = largeLines.join('\n') + '\n';
assert.ok(Buffer.byteLength(logInput) > MAX_LOG_LENGTH);
const largeLog = tested.read_log(500, 'core');
assert.equal(largeLog.log.split('\n')[0], largeLines[499],
	'over-limit reads must retain the complete newest record, not the old prefix');
assert.equal(largeLog.log, largeLines.slice(-474).reverse().join('\n'),
	'only the oldest incomplete record may be discarded at the byte limit');
assert.equal(largeLog.lines, 474);
assert.ok(Buffer.byteLength(largeLog.log) <= MAX_LOG_LENGTH);
logInput = 'AdGuardHome[1]:'.padEnd(MAX_LOG_LENGTH - 1, 'x') + '\n';
assert.equal(tested.read_log(100, 'core').log, logInput.slice(0, -1),
	'a complete record exactly at the byte limit must remain intact');
const boundaryLines = Array.from({ length: 257 }, (_, i) =>
	`AdGuardHome[1]: ${i}:`.padEnd(2047, 'x'));
logInput = boundaryLines.join('\n') + '\n';
const boundaryLog = tested.read_log(300, 'core');
assert.equal(boundaryLog.lines, 256,
	'a newline sentinel must not discard a complete record that fits the byte limit');
assert.equal(boundaryLog.log, boundaryLines.slice(1).reverse().join('\n'));
logInput = largeLines.map(line => line.slice(0, 19)).join('\n') + '\n';
for (const lines of [ 100, 300, 500 ])
	assert.equal(tested.read_log(lines, 'core').lines, lines);
logStatus = 7;
assert.equal(tested.read_log(100, 'core').error,
	'The system log reader exited unsuccessfully',
	'a failed logread must be reported');
logStatus = 0;
logInput = '';
stalled = true;
assert.equal(tested.read_log(100, 'plugin').error, 'The system log reader exited unsuccessfully',
	'the session deadline must terminate the stalled reader before the host timeout');
stalled = false;
assert.equal(tested.read_log(100, 'core').log, '');

assert.ok(rpcSource.includes('exec /usr/bin/setsid /bin/sh -c'),
	'the timeout signal must be confined to the log command session');
assert.doesNotMatch(rpcSource, /logread[^\n]*\$\{requested_source\}/,
	'caller-controlled source must never enter a shell command');
assert.match(rpcSource, /pipe\.read\(8192\)/, 'read logs in bounded chunks');
assert.match(rpcSource, /args: \{ source: 'core', lines: 100 \}/);
assert.match(viewSource, /params: \[ 'source', 'lines' \]/);
assert.match(viewSource, /callGetLog\('both', lines\)/);
assert.match(viewSource, /typeof result\?\.error === 'string'[\s\S]*?throw new Error\(result\.error\)/,
	'the log view must surface RPC reader failures instead of showing an empty success');
const normalizeLogSource = extractFunction(viewSource, 'normalizeLog');
const normalizeSandbox = {};
vm.createContext(normalizeSandbox);
vm.runInContext(`${normalizeLogSource}; this.normalizeLog = normalizeLog;`, normalizeSandbox);
assert.throws(
	() => normalizeSandbox.normalizeLog({ error: 'reader failed', source: 'core' }),
	/reader failed/,
	'an RPC reader error must be executed as a failure, not normalized to an empty log',
);
assert.deepEqual(
	JSON.parse(JSON.stringify(normalizeSandbox.normalizeLog({
		log: 'newest',
		lines: 1,
		source: 'plugin',
	}))),
	{ log: 'newest', lines: 1, source: 'plugin' },
);
assert.match(viewSource, /AdGuard Home Core Log/);
assert.match(viewSource, /Plugin Runtime Log/);
assert.match(viewSource, /\.scrollTop = 0;/,
	'refresh must return both newest-first views to the top');
assert.doesNotMatch(viewSource, /innerHTML/,
	'log bytes must not be interpreted as HTML');

Promise.all([ testLogErrorPresentation(), testLogPresentation() ]).then(() => {
	console.log('split newest-first log RPC and view contract tests passed');
}).catch(error => {
	console.error(error);
	process.exitCode = 1;
});
