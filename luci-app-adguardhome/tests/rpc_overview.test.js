'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const packageRoot = path.resolve(__dirname, '..');
const rpcPath = path.join(packageRoot, 'root/usr/share/rpcd/ucode/luci.adguardhome');
const source = fs.readFileSync(rpcPath, 'utf8');

const extractFunction = require('./lib/source').extractFunction.bind(null, source);

const functions = [
	'committed_config', 'has_pending_edits', 'version_key',
	'version_reply', 'private_version_file', 'load_version_record', 'store_version_record', 'querylog_monitor_fresh', 'monitors_available',
	'configured_boolean', 'configuration_state', 'service_snapshot', 'service_lookup', 'service_status',
	'same_inode', 'read_yaml', 'credentials_info', 'credential_content', 'update_credentials', 'reset_yaml',
	'requested_log_lines', 'requested_log_source', 'log_result', 'bounded_reader', 'overview_key', 'split_socket_alive', 'overview_cached',
	'yaml_scalar', 'yaml_config_values', 'yaml_section_value',
	'valid_port', 'yaml_bool', 'valid_dns_name', 'http_port', 'yaml_material_value',
	'tls_material_complete', 'config_info', 'probe_overview', 'overview_generation', 'overview_info', 'worker_read', 'log_task', 'deferred_read',
	'root_private_directory', 'root_private_temporary_file', 'root_private_lock_file', 'yaml_archive_entry', 'scan_yaml_jobs',
	'parse_yaml_job_state', 'mark_yaml_job_indeterminate',
].map(extractFunction).join('\n')
	.replace(/for \(let (\w+) in /g, 'for (let $1 of ');

const fixture = {};
function monitors() {
	return { AdGuardHome: { instances: {
		monitor: { running: true, pid: 67 }, querylog_monitor: { running: true, pid: 68 },
	} } };
}
function reset() {
	Object.assign(fixture, {
		workDir: '/etc/AdGuardHome', configFile: '/etc/AdGuardHome/AdGuardHome.yaml',
		enabled: '1', pendingPath: '', requested: '0', active: false, running: true, locked: false,
		redirect: 'dnsmasq-upstream', integration: 0, integrationProbes: [],
		busy: false, unsafeLock: false, closeSucceeds: true, throwRead: false,
		jobEntries: [], jobRecords: {}, temporaryMetadata: null,
		maintenanceMetadata: { type: 'file', uid: 0, gid: 0, mode: 0o600, nlink: 1, size: 0 },
		recoverySucceeds: true, recoveries: [],
		yaml: 'dns:\n  port: 53335\nhttp:\n  address: 0.0.0.0:3000\n',
		listening: [ 3000 ], reads: 0, cursors: 0, serviceCalls: 0,
		jobChecks: 0, locks: 0, closes: 0, probes: [], hashes: 0,
		badInode: false, badDevice: false, badSize: false, fileCloseSucceeds: true,
		hashUnavailable: false, connectionUnavailable: false, serviceFailure: false,
		emptyService: false,
		probeCalls: [], probeFailure: null, probeOutput: null, probeCloses: 0, duringProbe: null,
	});
}
reset();

function metadata() {
	return { type: 'file', inode: 31, size: fixture.yaml.length, dev: { major: 8, minor: 1 } };
}
const digest = value => crypto.createHash('sha256').update(value).digest('hex');
const template = 'users:\n  - name: admin\n    password: template-hash\ndns:\n  port: 53335\n';

const sandbox = {
	running_log_batch: null, CORE_BINARY: '/usr/libexec/agh-manager/AdGuardHome', version_cache: null,
	MANAGER_DIR: '/etc/luci-app-adguardhome-core',
	MAX_VERSION_LENGTH: 256, VERSION_CACHE_DIR: '/var/run/luci-app-adguardhome-version',
	VERSION_CACHE_FILE: '/var/run/luci-app-adguardhome-version/core',
	MEMORY_STATE_PATH: '/tmp/luci-app-adguardhome-memory/state',
	MEMORY_WORK_DIRECTORY: '/tmp/luci-app-adguardhome-memory/work',
	active_reads: {}, MAX_READ_WAITERS: 16, overview_cache: null,
	index: (value, text) => value.indexOf(text), rindex: (value, text) => value.lastIndexOf(text),
	read_logs: () => {}, slice: (list, ...args) => list.slice(...args), join: (separator, arr) => arr.join(separator),
	CONFIG_NAME: 'aghmanager', CONFIG_SECTION: 'config', LUCI_SECTION: 'luci',
	CONFIG_FILENAME: 'AdGuardHome.yaml', SERVICE_NAME: 'aghmanager',
	INSTANCE_NAME: 'adguardhome', YAML_UPDATE_COMMAND: '/etc/init.d/AdGuardHome',
	MAX_CONFIG_LENGTH: 512 * 1024, MAX_LOG_LENGTH: 512 * 1024,
	YAML_JOB_DIRECTORY: '/var/run/luci-app-adguardhome-yaml',
	YAML_JOB_LOCK: '/var/run/luci-app-adguardhome-yaml/update.lock',
	ensure_yaml_job_directory: () => true,
	YAML_MAINTENANCE_MARKER: '/var/run/luci-app-adguardhome-yaml/removing',
	YAML_JOB_STATE_LIMIT: 256,
	TEMPLATE_DIRECTORY: '/usr/share/luci-app-adguardhome',
	core_version: () => 'AdGuard Home, version v0.107.76',
	readfile: pathname => /^\/proc\/6[78]\/stat$/.test(pathname) ? '67 (sh) S 1 2 3'
		: pathname === '/usr/share/luci-app-adguardhome/version' ? '3.0.0-r6\n'
		: pathname === '/proc/uptime' ? '150.5' : pathname.endsWith('/querylog-tick') ? '140' : null,
	type: value => value == null ? 'null' : Array.isArray(value) ? 'array' : Number.isInteger(value) ? 'int' : typeof value,
	keys: Object.keys, push: (values, ...items) => values.push(...items), shift: values => values.shift(),
	lc: value => value.toLowerCase(),
	// Native global match() returns a list of capture arrays.
	match: (value, expression) => expression.global ? Array.from(value.matchAll(expression)) : value.match(expression),
	int: value => Math.trunc(Number(value)), length: value => value?.length ?? 0,
	split: (value, separator) => value.split(separator),
	substr: (value, start, count) => value.substr(start, count),
	trim: value => value.trim(), replace: (value, pattern, replacement) => value.replace(pattern, replacement),
	// These fixtures use canonical addresses; the native ucode parser test
	// covers iptoarr()/arrtoip() normalization and mapped/scoped IPv6 addresses.
	iptoarr: value => value, arrtoip: value => value,
	valid_work_dir: value => value === fixture.workDir ? value : null,
	memory_state_active: () => fixture.active,
	cursor() {
		fixture.cursors++;
		return {
			load: name => name === '/etc/config/aghmanager',
			get(_config, section, option) {
				return {
					'config.enabled': fixture.enabled, 'config.work_dir': fixture.workDir, 'config.config_file': fixture.configFile,
					'luci.run_from_memory': fixture.requested,
					'luci.redirect': fixture.redirect,
				}[`${section}.${option}`];
			},
			unload() {},
		};
	},
	connect() {
		if (fixture.connectionUnavailable)
			return null;
		return {
			call(object, method, args) {
				assert.equal(object, 'service');
				assert.equal(method, 'list');
				if (args.name === 'AdGuardHome') return monitors();
				assert.equal(args.name, 'aghmanager');
				fixture.serviceCalls++;
				if (fixture.serviceFailure)
					throw new Error('service lookup failed');
				if (fixture.emptyService)
					return {};
				return { aghmanager: { instances: { adguardhome: {
					running: fixture.running, command: [ sandbox.CORE_BINARY, '--config', fixture.configFile, '--work-dir',
						fixture.active ? sandbox.MEMORY_WORK_DIRECTORY : fixture.workDir ],
				} } } };
			},
			disconnect() {},
		};
	},
	config_path: () => fixture.configFile,
	lstat(pathname) {
		if (pathname === fixture.pendingPath) return metadata();
		if (pathname === fixture.configFile)
			return metadata();
		if (pathname === '/var/run/luci-app-adguardhome-yaml')
			return { type: 'directory', uid: 0, gid: 0, mode: 0o700 };
		if (pathname === '/var/run/luci-app-adguardhome-yaml/removing')
			return fixture.maintenanceMetadata;
		if (pathname.startsWith('/var/run/luci-app-adguardhome-yaml/.'))
			return fixture.temporaryMetadata;
		return null;
	},
	stat(pathname) {
		assert.equal(pathname, '/proc/self/fd/42');
		const value = metadata();
		if (fixture.badInode)
			value.inode++;
		if (fixture.badDevice)
			value.dev.minor++;
		if (fixture.badSize)
			value.size++;
		return value;
	},
	open(pathname, mode) {
		assert.equal(pathname, fixture.configFile);
		assert.equal(mode, 'r');
		return {
			fileno: () => 42,
			read(limit) {
				assert.equal(limit, metadata().size + 1, 'request one byte past the checked file size');
				fixture.reads++;
				if (fixture.throwRead)
					throw new Error('read failed');
				return fixture.yaml;
			},
			close: () => fixture.fileCloseSucceeds,
		};
	},
	sha256(content) {
		fixture.hashes++;
		return fixture.hashUnavailable ? null : digest(content);
	},
	credential_record: () => ({ username: 'admin', record_count: 1 }),
	read_template: () => template,
	open_yaml_job_lock() {
		fixture.locks++;
		fixture.locked = !fixture.busy && !fixture.unsafeLock;
		return { file: fixture.locked ? {} : null };
	},
	lsdir(pathname) {
		assert.equal(pathname, '/var/run/luci-app-adguardhome-yaml');
		fixture.jobChecks++;
		if (fixture.unsafeLock)
			return [ 'update.lock' ];
		if (fixture.busy && !fixture.jobEntries.length)
			return [ '1'.repeat(32) ];
		return fixture.jobEntries;
	},
	read_yaml_job_file(pathname) {
		if (fixture.busy && pathname.endsWith('1'.repeat(32)))
			return { state: 'running' };
		return fixture.jobRecords[pathname.slice(pathname.lastIndexOf('/') + 1)] ?? null;
	},
	replace_yaml_job(token, content) {
		assert.equal(fixture.locked, true, 'orphan recovery must hold the exclusive task lock');
		fixture.recoveries.push(token);
		if (fixture.recoverySucceeds)
			fixture.jobRecords[token] = sandbox.parse_yaml_job_state(content);
		return fixture.recoverySucceeds;
	},
	remove_yaml_stage() { assert.fail('read ACL overview must never remove a YAML stage'); },
	unlink() { assert.fail('overview must leave file cleanup to the next write operation'); },
	close_yaml_job_lock() {
		fixture.closes++;
		fixture.locked = false;
		return fixture.closeSucceeds;
	},
	create_pipe: () => [ 10, 11 ].map(fd => ({ fileno: () => fd, close() {} })),
	popen(command, mode) {
		assert.equal(fixture.locked, false, 'overview must not block new jobs or hide terminal results');
		fixture.duringProbe?.();
		assert.equal(mode, 'r');
		assert.ok(command.includes('exec /usr/bin/setsid /bin/sh -c'));
		assert.ok(command.includes(`read -t ${fixture.short ? 1 : 2} status`) && command.includes('kill -KILL "-$$"'));
		const args = command.match(/^\s*\/etc\/init\.d\/AdGuardHome overview_status (\d+) (none|redirect|dnsmasq-upstream|unknown) (\d+) (\d+) 2>\/dev\/null$/m);
		assert.ok(args, 'the shell command may contain only validated ports and a fixed mode');
		const [ dns, redirect, https, http ] = args.slice(1);
		fixture.probeCalls.push(args.slice(1));
		if (fixture.probeFailure === 'open')
			return null;
		if (Number(dns) && redirect !== 'unknown')
			fixture.integrationProbes.push([ dns, redirect ]);
		for (const port of [ https, http ])
			if (Number(port)) fixture.probes.push(Number(port));
		const integration = !Number(dns) || redirect === 'unknown' ? 'unknown' :
			fixture.integration === 0 ? redirect === 'none' ? 'none' : 'ready' :
			fixture.integration === 1 ? 'pending' : 'unknown';
		return {
			read(limit) {
				assert.equal(limit, 128, 'combined status output must remain bounded');
				if (fixture.probeFailure === 'read') throw new Error('probe read failed');
				return fixture.probeOutput ?? `integration=${integration}\nhttps=${fixture.listening.includes(Number(https)) ? 1 : 0}\nhttp=${fixture.listening.includes(Number(http)) ? 1 : 0}\n`;
			},
			close() {
				fixture.probeCloses++;
				return fixture.probeFailure === 'exit' ? 2 : 0;
			},
		};
	},
};
vm.createContext(sandbox);
const methodsSource = source.slice(source.indexOf('const methods = {'),
	source.indexOf("\nreturn { 'luci.adguardhome': methods };"));
vm.runInContext(`${functions}\n${methodsSource}\nthis.rpc = methods; this.overview = overview_info;`,
	sandbox, { filename: rpcPath });

// Near the editor limit, no global match may retain all capture arrays.
{
	const parser = { ...sandbox, index: (text, part) => text.indexOf(part),
		match(text, expression) {
			assert.equal(expression.global, false, 'process large sections one match at a time');
			return text.match(expression);
		} };
	const credentials = source.slice(source.indexOf('function yaml_simple_scalar('),
		source.indexOf('function credentials_info('));
	vm.runInNewContext(`${credentials}\n${extractFunction('yaml_scalar')}\n${extractFunction('yaml_config_values')}`,
		parser);
	const nested = '    nested: ignored\n'.repeat(25000);
	const dns = parser.yaml_config_values('dns:\n  values:\n' + nested + '  port: 5353\n');
	assert.equal(dns.dns.values.port, '5353');
	const suffix = '    password: $2y$10$' + 'a'.repeat(53) + '\n';
	const input = 'users:\n  - name: admin\n' + nested + suffix;
	const record = parser.credential_record(input);
	assert.equal(record.username, 'admin');
	assert.equal(parser.credential_content(input, record, 'updated', ''),
		input.replace('name: admin', "name: 'updated'"));
	assert.equal(parser.credential_record(input + suffix), null, 'a late duplicate remains ambiguous');
	vm.runInNewContext(extractFunction('credentials_info'), parser);
	const single = 'users:\n  - name: admin\n' + suffix;
	const multi = single + '  - name: operator\n' + suffix;
	for (const [ content, available, canRename ] of [
		[ single, true, true ], [ multi, true, false ],
		[ multi.replace('admin', 'other'), false ], [ multi.replace('operator', 'admin'), false ],
	]) {
		parser.read_yaml = () => ({ content, path: '/opt/active/AdGuardHome.yaml', sha256: 'a'.repeat(64) });
		const account = parser.credentials_info();
		assert.equal(account.available, available);
		assert.equal(account.can_rename, canRename);
		assert.equal(account.path, available ? '/opt/active/AdGuardHome.yaml' : undefined);
		assert.equal(account.content, undefined);
	}
}

// uloop workers may inherit any subset of the standard descriptors.
for (const missing of [ [], [ 2 ], [ 0, 2 ], [ 0, 1, 2 ] ]) {
	const reserved = [], closed = [];
	let lockCloses = 0;
	const worker = vm.runInNewContext(`(${extractFunction('worker_read')
		.replace('for (let file in reserved)', 'for (let file of reserved)')})`, {
		active_write_job: { lock: { close: () => ++lockCloses === 1 } },
		lstat: name => !missing.includes(Number(path.basename(name))),
		push: sandbox.push,
		open(name, mode) {
			assert.equal(name, '/dev/null');
			assert.equal(mode, 'r+');
			const fd = missing[reserved.length];
			reserved.push(fd);
			return { fileno: () => fd, close: () => closed.push(fd) };
		},
	});
	assert.equal(worker(snapshot => {
		assert.equal(lockCloses, 1, 'drop the inherited writer lock before running any probe');
		assert.deepEqual(reserved, missing);
		assert.deepEqual(closed, []);
		return snapshot;
	}, 42), 42);
	assert.deepEqual(closed, missing);
}

// A real rpcd request has reply(). The caller must get the deferred
// handle without even opening the YAML file in the parent process.
{
	const work = [], timers = [], answers = [];
	const retained = new Set();
	const request = id => ({
		defer: () => id,
		reply: result => answers.push([ id, result ]),
	});
	sandbox.uloop = {
		task(fn, finish) {
			const child = { fn, finish, finished: () => false, kill() { this.killed = true; } };
			work.push(child);
			return child;
		},
		timer(limit, expire) {
			assert.ok([ 5, 15, 25, 3000 ].includes(limit));
			timers.push(expire);
			// A fired uloop timer retains its callback until explicitly cancelled.
			const timer = { cancel() { retained.delete(timer); } };
			retained.add(timer);
			return timer;
		},
	};
	for (let i = 1; i <= 16; i++)
		assert.equal(sandbox.rpc.get_credentials.call(request(i)), i);
	assert.match(sandbox.rpc.get_credentials.call(request(17)).error, /temporarily unavailable/);
	assert.equal(work.length, 1);
	assert.equal(fixture.reads, 0);
	const result = { available: true, username: 'admin' };
	work[0].finish(result);
	assert.deepEqual(answers, Array.from({ length: 16 }, (_, i) => [ i + 1, result ]));
	assert.equal(sandbox.rpc.get_credentials.call(request(18)), 18);
	assert.equal(work.length, 2, 'only in-flight reads may share a result');
	timers[1]();
	assert.ok(work[1].killed);
	assert.match(answers[16][1].error, /temporarily unavailable/);
	const disconnected = { ...request(19), reply() { throw new Error('disconnected'); } };
	assert.equal(sandbox.rpc.get_credentials.call(disconnected), 19);
	work[1].finish(result);
	assert.equal(sandbox.rpc.get_credentials.call(request(20)), 20);
	assert.equal(work.length, 3, 'a late reply must not release a newer group');
	work[2].finish(result);
	assert.deepEqual(answers[17], [ 20, result ], 'a disconnected client must not drop its peers');
	assert.equal(answers.length, 18);
	assert.deepEqual(Object.keys(sandbox.active_reads), []);
	const logs = (id, source, lines) => sandbox.rpc.get_log.call({
		...request(id), args: { source, lines },
	});
	assert.equal(logs(21, 'plugin', 100), 21);
	assert.equal(logs(22, 'core', 100), 22);
	assert.equal(logs(23, 'plugin', 99), 23);
	assert.equal(logs(24, 'plugin', 500), 24);
	assert.equal(work.length, 3);
	assert.equal(sandbox.active_reads.logs.limits.core, 100);
	assert.equal(sandbox.active_reads.logs.limits.plugin, 500);
	timers.at(-1)();
	assert.equal(work.length, 4, 'all concurrent log reads must share one bounded pipeline');
	sandbox.b64dec = text => Buffer.from(text, 'base64').toString();
	sandbox.b64enc = text => Buffer.from(text).toString('base64');
	const emptyLogs = () => ({ sizes: { core: { bytes: 0, lines: 0 }, plugin: { bytes: 0, lines: 0 } } });
	const plugin = Array(120).fill('plugin').join('\n');
	const readWorker = sandbox.worker_read;
	sandbox.worker_read = () => ({ core: ['core'], plugin: plugin.split('\n') });
	const packed = work[3].fn({ send: () => true });
	sandbox.worker_read = readWorker;
	assert.equal(packed.sizes.plugin[100], 699, 'worker must report the precise 100-row byte boundary');
	const frame = (source, chunk) => work[3].finish({ source, chunk: Buffer.from(chunk).toString('base64') });
	frame('core', 'core');
	frame('plugin', plugin.slice(0, 17));
	frame('plugin', plugin.slice(17));
	assert.equal(answers.length, 18, 'a partial response must not complete any waiter');
	const splitRows = sandbox.split;
	let splits = 0;
	sandbox.split = (...args) => { splits++; return splitRows(...args); };
	work[3].finish(packed);
	sandbox.split = splitRows;
	assert.equal(splits, 0, 'the rpcd parent must not rebuild full arrays for each stream');
	assert.deepEqual(answers.slice(18).map(([ id, item ]) => [ id, item.source, item.lines ]), [
		[ 21, 'plugin', 100 ], [ 22, 'core', 1 ], [ 23, 'plugin', 100 ], [ 24, 'plugin', 120 ],
	]);
	assert.equal(answers[21][1].log, plugin);
	assert.equal(logs(25, 'plugin', 100), 25);
	timers.at(-1)();
	assert.equal(sandbox.running_log_batch.limits.core, 0);
	assert.equal(logs(26, 'core', 300), 26);
	assert.equal(work.length, 5, 'a larger request must wait for the first reader');
	const incomplete = emptyLogs();
	incomplete.sizes.plugin = { bytes: 42, lines: 1 };
	work[4].finish(incomplete);
	assert.match(answers[22][1].error, /Unable to read/, 'an incomplete log must fail explicitly');
	assert.equal(work.length, 6);
	work[5].finish(emptyLogs());
	assert.equal(answers[23][1].lines, 0);
	assert.equal(retained.size, 0, 'completed log batches retained launch timers');
	assert.equal(sandbox.running_log_batch, null);
	assert.deepEqual(Object.keys(sandbox.active_reads), []);
	// A cold version request should coalesce and yield to an active writer,
	// but a stuck writer must not indefinitely block the version read.
	sandbox.active_write_job = {};
	assert.equal(sandbox.rpc.get_version.call(request(27)), 27);
	assert.equal(sandbox.rpc.get_version.call(request(28)), 28);
	for (let i = 0; i < 8; i++) {
		timers.at(-1)();
		assert.equal(retained.size, 1, 'a busy retry must replace its own timer');
	}
	assert.equal(work.length, 6);
	timers.at(-1)();
	assert.equal(work.length, 7);
	work[6].finish({ version: 'core', plugin_version: 'plugin' });
	assert.equal(retained.size, 0, 'the version check retained a timer');
	assert.equal(answers.at(-2)[1].version, 'core');
	assert.equal(answers.at(-1)[1].version, 'core');
	sandbox.active_write_job = null;
	const saved = { connect: sandbox.connect, worker_read: sandbox.worker_read, clock: sandbox.clock };
	const lookups = [];
	sandbox.clock = () => [ 1, 0 ];
	sandbox.connect = () => ({
		defer(_obj, _method, _args, callback) { lookups.push(callback); return 'pending'; },
		disconnect() {},
	});
	sandbox.worker_read = (_read, snapshot) => snapshot;
	const overview = (id, poll) => sandbox.rpc.get_overview.call({ ...request(id), args: { poll } });
	assert.equal(overview(29, true), 'pending');
	assert.equal(overview(30, false), 30);
	lookups.shift()(0, {});
	assert.equal(work.at(-1).fn().poll, false, 'upgrade to a fresh read before the fork');
	assert.equal(logs(31, 'core', 100), 31);
	timers.at(-1)();
	assert.equal(work.length, 8, 'logread yields while the overview probe is running');
	work.at(-1).finish({ status: {} });
	timers.at(-1)();
	assert.equal(work.length, 9);
	work.at(-1).finish(emptyLogs());
	assert.equal(overview(32, true), 'pending');
	const refreshing = sandbox.active_reads.overview;
	assert.equal(refreshing.start, lookups[0]);
	lookups.shift()(0, {});
	assert.equal(work.at(-1).fn().poll, true);
	assert.equal(overview(33, false), 33);
	assert.equal(overview(34, false), 34);
	work.at(-1).finish({ cached: true });
	assert.equal(answers.at(-1)[0], 31, 'a late explicit refresh must not receive cached data');
	assert.equal(lookups.length, 1);
	assert.equal(refreshing.start, lookups[0], 'reuse the lookup only during the refresh');
	lookups.shift()(0, {});
	assert.equal(work.at(-1).fn().poll, false);
	work.at(-1).finish({ fresh: true });
	assert.equal(refreshing.start, undefined, 'completed batch retained the recursive lookup');
	assert.deepEqual(answers.slice(-3).map(([ id, result ]) => [ id, result.fresh ]),
		[ [ 32, true ], [ 33, true ], [ 34, true ] ]);
	assert.equal(overview(35, true), 'pending');
	const expired = sandbox.active_reads.overview;
	const deadline = timers.at(-1);
	logs(36, 'core', 100);
	for (let i = 0; i < 5; i++) timers.at(-1)();
	assert.ok(sandbox.running_log_batch, 'a stalled lookup cannot starve the log reader');
	work.at(-1).finish(emptyLogs());
	deadline();
	assert.equal(expired.start, undefined, 'timed-out batch retained the recursive lookup');
	lookups.shift()(0, {});
	assert.deepEqual(Object.keys(sandbox.active_reads), []);
	const path = ('/' + 'x'.repeat(255)).repeat(15) + '/' + 'a'.repeat(199);
	for (const mode of [ 'local', 'ram', 'lost-frame' ]) {
		const directory = mode === 'ram' ? sandbox.MEMORY_WORK_DIRECTORY : path;
		sandbox.worker_read = (_read, snapshot) => {
			assert.equal(snapshot.work_dir, directory, 'the deferred procd lookup must supply the running directory');
			return { status: { persistent_work_dir: path, active_work_dir: directory } };
		};
		assert.equal(overview(37, false), 'pending');
		lookups.shift()(0, { aghmanager: { instances: { adguardhome: { running: true,
			command: [ sandbox.CORE_BINARY, '--work-dir', directory, '--config', path + '/AdGuardHome.yaml' ] } } } });
		const worker = work.at(-1);
		const frame = worker.fn({ send(part) {
			assert.ok(JSON.stringify(part).length < 4096);
			if (mode !== 'lost-frame') worker.finish(part);
			return true;
		} });
		assert.ok(JSON.stringify(frame).length < 4096, 'the longest valid directory must fit the task pipe');
		worker.finish(frame);
		const reply = answers.at(-1)[1];
		if (mode === 'lost-frame') assert.ok(reply.error);
		else {
			assert.equal(reply.status.persistent_work_dir, path);
			assert.equal(reply.status.active_work_dir, directory);
		}
	}
	// Resource pressure can make uloop return null or throw, including
	// inside a timer callback long after the request was deferred.
	const loop = sandbox.uloop;
	for (const failure of [ () => null, () => { throw new Error('exhausted'); } ]) {
		let before = answers.length;
		sandbox.uloop = { ...loop, timer: failure };
		assert.ok(logs(38, 'plugin', 100).error);
		assert.ok(sandbox.rpc.get_credentials.call(request(39)).error);
		assert.equal(answers.length, before, 'a rejected synchronous request must not send a second reply');
		assert.deepEqual(Object.keys(sandbox.active_reads), []);
		sandbox.uloop = { ...loop, task: failure };
		assert.equal(logs(40, 'core', 100), 40);
		assert.equal(logs(41, 'plugin', 300), 41);
		timers.at(-1)();
		assert.equal(sandbox.running_log_batch, null, 'failed fork left the reader busy');
		assert.equal(overview(42, false), 'pending');
		lookups.shift()(0, {});
		assert.equal(sandbox.rpc.get_version.call(request(43)), 43);
		timers.at(-1)();
		assert.deepEqual(answers.slice(before).map(([ id, result ]) => [ id, !!result.error ]),
			[ [40, true], [41, true], [42, true], [43, true] ]);
		assert.deepEqual(Object.keys(sandbox.active_reads), []);
		sandbox.uloop = loop;
		assert.equal(logs(44, 'plugin', 100), 44);
		timers.at(-1)();
		assert.equal(logs(45, 'core', 100), 45, 'queue a larger follow-up');
		const pending = work.at(-1);
		sandbox.uloop = { ...loop, timer: failure };
		pending.finish(emptyLogs());
		assert.equal(work.at(-1), pending, 'never start a child without its deadline');
		assert.equal(answers.at(-2)[1].lines, 0);
		assert.ok(answers.at(-1)[1].error, 'a queued batch must fail when the deadline cannot be armed');
		assert.equal(sandbox.running_log_batch, null);
		assert.deepEqual(Object.keys(sandbox.active_reads), []);
	}
	sandbox.uloop = loop;
	assert.equal(logs(46, 'core', 100), 46);
	timers.at(-1)();
	work.at(-1).finish(emptyLogs());
	assert.equal(answers.at(-1)[1].lines, 0, 'first retry after scheduling failures must work');
	assert.equal(retained.size, 0, 'timeout or scheduling failure retained a timer');

	// Older rpcd needs a second local connection for a joining reader.
	// Retry only socket creation, never an operation already sent to ubus.
	const connect = sandbox.connect;
	let connections = 0;
	sandbox.connect = () => ++connections % 2 ? null : connect();
	assert.equal(overview(47, true), 'pending');
	assert.equal(sandbox.rpc.get_overview.call({ reply: request(48).reply }), 'pending');
	assert.equal(connections, 4);
	assert.equal(lookups.length, 2);
	lookups.shift()(0, {});
	lookups.shift()();
	work.at(-1).finish({ status: {} });
	assert.deepEqual(answers.slice(-2).map(([ id ]) => id), [ 47, 48 ]);
	sandbox.connect = () => { connections++; return null; };
	assert.ok(overview(49, true).error);
	assert.equal(connections, 6);
	sandbox.connect = () => ({ defer() { connections++; return null; }, disconnect() {} });
	assert.ok(overview(50, true).error);
	assert.equal(connections, 7, 'failed defer must not replay the ubus call');
	sandbox.connect = connect;

	// Hold 16 near-limit deliveries in one reader slot. Each tab can
	// immediately request its second stream without starving the next batch.
	const rows = Array(500).fill('x'.repeat(1046));
	function completeLog(core, plugin) {
		const child = work.at(-1);
		sandbox.worker_read = () => ({ core, plugin });
		const last = child.fn({ send(frame) { child.finish(frame); return true; } });
		sandbox.worker_read = readWorker;
		child.finish(last);
	}
	for (let i = 0; i < 16; i++)
		assert.equal(logs(100 + i, 'both', 500), 100 + i);
	timers.at(-1)();
	const first = sandbox.running_log_batch;
	const readers = work.length;
	const before = answers.length;
	completeLog(rows, rows);
	for (let i = 0; i < 16; i++) {
		if (i) timers.at(-1)();
		assert.equal(answers.length, before + i + 1, 'deliver one large response per turn');
		assert.equal(answers.at(-1)[0], 100 + i);
		assert.equal(answers.at(-1)[1].core.lines, 500);
		assert.equal(answers.at(-1)[1].plugin.retry, true);
		assert.equal(logs(200 + i, 'plugin', 500), 200 + i);
		assert.ok(logs(300, 'core', 100).error, 'count all unsent and queued replies');
		assert.equal(retained.size, 1, 'only the next delivery or reader deadline is live');
		assert.equal(work.length, readers + Number(i === 15));
	}
	assert.equal(first.dispatch, undefined);
	assert.equal(first.replies, undefined);
	completeLog([], rows);
	for (let i = 1; i < 16; i++) timers.at(-1)();
	assert.deepEqual(answers.slice(-16).map(([ id, result ]) => [ id, result.lines ]),
		Array.from({ length: 16 }, (_, i) => [ 200 + i, 500 ]));
	assert.equal(sandbox.running_log_batch, null);
	assert.equal(retained.size, 0);
	assert.equal(logs(301, 'both', 500), 301);
	timers.at(-1)();
	completeLog(rows, rows);
	assert.equal(answers.at(-1)[0], 301, 'one large reply never needs pacing');
	assert.equal(retained.size, 0);
	for (const timer of [ () => null, () => { throw new Error('no timer'); } ]) {
		assert.equal(logs(302, 'both', 500), 302);
		assert.equal(logs(303, 'both', 500), 303);
		timers.at(-1)();
		sandbox.uloop = { ...loop, timer };
		completeLog(rows, rows);
		assert.equal(answers.at(-2)[1].core.lines, 500);
		assert.ok(answers.at(-1)[1].error, 'never strand a waiter on a timer failure');
		assert.equal(sandbox.running_log_batch, null);
		assert.equal(retained.size, 0);
		sandbox.uloop = loop;
	}
	Object.assign(sandbox, saved);
	delete sandbox.uloop;
}

// Exercise cold rpcd reads separately from in-process reuse. A record
// belongs to one stable binary and must be private, bounded and intact.
{
	const binary = { ...metadata(), uid: 0, gid: 0, mode: 0o755, nlink: 1, ctime: 100, mtime: 99 };
	const directory = { type: 'directory', uid: 0, gid: 0, mode: 0o700 };
	const file = { ...metadata(), uid: 0, gid: 0, mode: 0o600, nlink: 1 };
	const manager = { ...directory }, receipt = { ...file };
	let record, onRead;
	let registration = 'a'.repeat(64) + ' 1.2.3\n';
	const api = {
		...sandbox, version_cache: null, time: () => 101, sha256: digest,
		sprintf: (_fmt, value) => JSON.stringify(value),
		lstat(path) {
			if (path === api.CORE_BINARY) return { ...binary };
			if (path === api.MANAGER_DIR) return { ...manager };
			if (path === api.MANAGER_DIR + '/active') return { ...receipt };
			if (path === api.VERSION_CACHE_DIR) return { ...directory };
			assert.equal(path, api.VERSION_CACHE_FILE);
			return { ...file };
		},
		readfile(path, limit) {
			if (path === api.MANAGER_DIR + '/active') {
				assert.equal(limit, 128);
				return registration;
			}
			assert.equal(path, api.VERSION_CACHE_FILE);
			assert.equal(limit, record.length + 1);
			if (onRead) onRead();
			return record;
		},
	};
	vm.runInNewContext(functions, api);
	const key = api.version_key();
	assert.ok(key);
	record = digest(key + '\ncore') + '\ncore';
	file.size = record.length;
	for (const [ object, overrides ] of [
		[ directory, { uid: 1, mode: 0o755, type: 'link' } ],
		[ file, { type: 'link', uid: 1, gid: 1, mode: 0o644, nlink: 2, size: 1024 } ],
		[ manager, { uid: 1, mode: 0o755, type: 'link' } ],
		[ receipt, { type: 'link', uid: 1, gid: 1, mode: 0o644, nlink: 2 } ],
		[ binary, { type: 'link', uid: 1, gid: 1, mode: 0o777, nlink: 2, ctime: 101 } ],
	]) {
		for (const [ field, value ] of Object.entries(overrides)) {
			const old = object[field];
			object[field] = value;
			if ([ binary, manager, receipt ].includes(object)) assert.equal(api.version_key(), null);
			else assert.equal(api.load_version_record(key), null);
			object[field] = old;
		}
	}
	for (const object of [ file, binary ]) {
		onRead = () => object.inode++;
		assert.equal(api.load_version_record(key), null, 'replacement during read');
		object.inode--;
	}
	onRead = null;
	assert.equal(api.load_version_record(key), 'core');
	const original = registration;
	for (registration of [ null, 'b'.repeat(64) + ' 1.2.3\n' ]) {
		assert.notEqual(api.version_key(), key, 'registration is part of the version identity');
		assert.equal(api.load_version_record(api.version_key()), null, 'a registration change must invalidate cached trust');
	}
	registration = original;
	binary.inode++;
	assert.equal(api.load_version_record(api.version_key()), null, 'same size and mtime, new inode');
}

// Poll reuse is restricted to a healthy, unchanged, recent result. It
// must never extend its own lifetime or carry pending edits into the UI.
{
	const lock = '/var/lock/AdGuardHome-integration.lock';
	const paused = '/var/run/luci-app-adguardhome/querylog-paused';
	const saved = { lstat: sandbox.lstat, open: sandbox.open, connect: sandbox.connect, readfile: sandbox.readfile };
	let stamp = 101, available = true, frontend = 54, tickAge = 0;
	const services = monitors();
	const markers = {};
	Object.assign(sandbox, {
		readfile: file => file === '/proc/uptime' ? String(stamp) + '.33 111.00' :
			file.endsWith('/querylog-tick') ? String(stamp - tickAge) : saved.readfile(file),
		values: Object.values, time: () => stamp, clock: () => [ stamp, 0 ], sprintf: (_fmt, data) => JSON.stringify(data),
		connect: () => ({ call: (obj, method, args) => args.name === 'AdGuardHome' ? services : ({ dnsmasq: { instances: { instance: { running: true, pid: frontend } } } }),
			disconnect() {} }),
		lstat: file => file === lock ? metadata() : markers[file] || saved.lstat(file),
		open: (file, flags) => file === lock
			? { fileno: () => 42, lock: mode => mode === 'sn' && available, close: () => {} }
			: saved.open(file, flags),
	});
	function overview(expected, poll = true, pid = 23) {
		const before = fixture.probeCalls.length;
		const result = sandbox.overview({ running: true, pid, poll, config_file: fixture.configFile,
			work_dir: fixture.active ? sandbox.MEMORY_WORK_DIRECTORY : fixture.workDir });
		assert.equal(fixture.probeCalls.length - before, expected);
		sandbox.overview_cache = result._poll;
		return result.status;
	}
	// procd can keep the same jail PID after a worker pauses. A healthy
	// warm read must still validate the actual writer and resolver owners.
	const readProbe = sandbox.readfile, openProbe = sandbox.open;
	let stopped = '', socket = '4029', reads = 0, chunks;
	sandbox.readfile = file => /^\/proc\/(140|141)\/stat$/.test(file)
		? '140 (fixture) ' + (file === stopped ? 'T' : 'S') + ' 1' : readProbe(file);
	sandbox.open = (file, flags) => {
		if (file !== '/proc/net/udp6')
			return openProbe(file, flags);
		let row = 0;
		return {
			read(mode) {
				assert.equal(mode, 16384);
				reads++;
				if (chunks) return chunks[row++];
				return row++ ? null : '1: ::1:37F0 0 07 0 0 0 0 0 ' + socket + ' 0\n';
			},
			close() {},
		};
	};
	fixture.probeOutput = 'writer=140\nfrontend=141 6:4029\nintegration=ready\nhttps=0\nhttp=1\n';
	overview(1, false);
	overview(0);
	assert.equal(reads, 1);
	// A match must be a full, unconnected UDP row, even over read boundaries.
	const row = '1: ::1:37F0 0 07 0 0 0 0 0 4029 0\n';
	for (let cut = 1; cut < row.length; cut++) {
		chunks = [ row.slice(0, cut), row.slice(cut) ];
		overview(0);
	}
	for (const bad of [ row.slice(0, -1), row.replace('07', '01'), row.replace('4029 0', '0 4029 0') ]) {
		chunks = [ bad ];
		overview(1);
	}
	reads = 0;
	chunks = [ ...Array(64).fill('other\n'), row ];
	overview(1);
	assert.equal(reads, 64);
	chunks = null;
	for (stopped of [ '/proc/140/stat', '/proc/141/stat' ])
		overview(1);
	stopped = '';
	socket = '40291';
	overview(1);
	socket = '4029';
	for (const file of [ '/tmp/etc/passwall/var', '/tmp/etc/passwall2/var',
		'/tmp/etc/passwall/acl/default/dnsmasq.d', '/tmp/etc/passwall2/acl/acl_default_dnsmasq.d',
		'/tmp/dnsmasq.instance.d/dnsmasq-passwall.conf', '/var/etc/dnsmasq.conf.instance' ]) {
		markers[file] = metadata();
		overview(1);
		delete markers[file];
		overview(1);
	}
	// A completed settings write already has a new generation. Don't
	// make an immediate identical poll parse the entire service again.
	markers['/etc/config/aghmanager'] = { ...metadata(), ctime: stamp };
	overview(1);
	overview(0);
	delete markers['/etc/config/aghmanager'];
	const previousRead = sandbox.readfile;
	for (const path of [ '/var/etc/dnsmasq.conf.instance', '/tmp/dnsmasq.instance.d/dnsmasq-passwall2.conf' ]) {
		let text = 'server=127.0.0.1#53335';
		markers[path] = { ...metadata(), ctime: stamp, size: text.length };
		sandbox.readfile = (file, limit) => {
			if (file !== path) return previousRead(file, limit);
			assert.equal(limit, markers[path].size + 1);
			return text;
		};
		overview(1);
		for (let i = 0; i < 5; i++) overview(0);
		text = 'server=127.0.0.1#53336';
		overview(1);
		stamp++;
		overview(0);
		const savedHash = sandbox.sha256;
		sandbox.sha256 = content => content === text ? null : savedHash(content);
		overview(1);
		overview(1);
		sandbox.sha256 = savedHash;
		text = 'truncated';
		overview(1);
		overview(1);
		text = null;
		overview(1);
		markers[path].size = 16385;
		markers[path].ctime = stamp;
		overview(1);
		overview(1);
		stamp++;
		overview(1);
		overview(0);
		delete markers[path];
	}
	sandbox.readfile = previousRead;
	fixture.probeOutput = 'writer=140\nfrontend=141 fresh\nintegration=ready\nhttps=0\nhttp=1\n';
	assert.equal(overview(1, false).dns_integration, 'ready');
	assert.equal(sandbox.overview_cache, undefined);
	sandbox.readfile = readProbe;
	sandbox.open = openProbe;
	fixture.probeOutput = null;
	overview(1, false);
	stamp += 10;
	const parse = sandbox.config_info;
	sandbox.config_info = () => { throw new Error('an unchanged file should not need parsing'); };
	overview(0);
	sandbox.config_info = parse;
	// A cached DNS success must not conceal loss of either monitor.
	for (const key of [ 'monitor', 'querylog_monitor' ]) {
		const record = services.AdGuardHome.instances[key];
		for (const test of [ undefined, { running: false }, { running: true, pid: 555 } ]) {
			services.AdGuardHome.instances[key] = test;
			assert.equal(overview(0).monitor_unavailable, true);
		}
		services.AdGuardHome.instances[key] = record;
		assert.equal(overview(0).monitor_unavailable, undefined);
	}
	const read = sandbox.readfile;
	for (const state of [ 'T', 't', 'Z', 'X' ]) {
		sandbox.readfile = file => file === '/proc/67/stat' ? '67 (sh) ' + state + ' 1' : read(file);
		assert.equal(overview(0).monitor_unavailable, true);
	}
	sandbox.readfile = read;
	assert.equal(overview(0).monitor_unavailable, undefined);
	assert.equal(sandbox.overview_cache.config.dns_port, 53335);
	stamp += 15;
	overview(1);
	fixture.probeFailure = 'exit';
	for (tickAge of [ 36, -1, NaN ]) {
		assert.equal(overview(1).querylog_paused, true, 'bad heartbeat survives lock contention');
		assert.equal(sandbox.overview_cache, undefined);
	}
	tickAge = 35;
	assert.equal(overview(1).querylog_paused, undefined);
	fixture.probeFailure = null;
	tickAge = 0;
	overview(1);
	overview(1, false);
	available = false;
	overview(1);
	available = true;
	markers['/tmp/.uci/dhcp'] = metadata();
	overview(1);
	delete markers['/tmp/.uci/dhcp'];
	overview(1);
	fixture.yaml = fixture.yaml.replace('3000', '3555');
	overview(1);
	frontend++;
	overview(1);
	fixture.active = true;
	overview(1);
	overview(1, true, 24);
	overview(0, true, 24);
	markers[paused] = metadata();
	fixture.probeFailure = 'exit';
	assert.equal(overview(1, true, 24).querylog_paused, true, 'busy probe must preserve a pause marker');
	assert.equal(sandbox.overview_cache, undefined);
	fixture.probeFailure = null;
	assert.equal(overview(1, true, 24).querylog_paused, true, 'a healthy probe cannot override a pause marker');
	assert.equal(sandbox.overview_cache, undefined);
	fixture.probeOutput = 'integration=ready\nhttps=0\nhttp=1\nquerylog=paused\n';
	assert.ok(overview(1, true, 24).querylog_paused);
	assert.ok(overview(1, true, 24).querylog_paused);
	fixture.short = true;
	const command = { running: true, pid: 24, config_file: fixture.configFile, work_dir: sandbox.MEMORY_WORK_DIRECTORY };
	sandbox.overview({ ...command, started: [ stamp - 1, 0 ] });
	const probes = fixture.probeCalls.length;
	sandbox.overview({ ...command, started: [ stamp - 2, 0 ] });
	assert.equal(fixture.probeCalls.length, probes, 'never start a probe after its time budget');
	const wrong = sandbox.overview({ ...command, config_file: '/etc/Other/AdGuardHome.yaml' });
	assert.equal(wrong.status.memory_active, false);
	assert.equal(wrong.status.active_work_dir, null);
	assert.equal(wrong.config.web, null);
	assert.equal(wrong.status.dns_integration, 'unknown');
	fixture.short = false;
	Object.assign(sandbox, saved, { overview_cache: null });
	reset();
}

let result = sandbox.overview();
assert.equal(sandbox.rpc.get_version.call().plugin_version, '3.0.0-r6');
assert.equal(result.status.running, true);
assert.equal(result.status.memory_requested, false);
assert.equal(result.status.memory_active, false);
assert.equal(result.status.dns_integration, 'ready');
assert.equal(result.config.dns_port, 53335);
assert.equal(result.config.web.scheme, 'http');
assert.equal(result.config.web.host, null);
assert.equal(result.config.web.port, 3000);
assert.equal(fixture.cursors, 1, 'status and YAML path must share one UCI cursor');
assert.equal(fixture.serviceCalls, 1, 'status and endpoint gate must share one service lookup');
assert.equal(fixture.reads, 1, 'the YAML must be read once per request');
assert.equal(fixture.hashes, 0, 'overview must not calculate an unused YAML revision');
assert.equal(fixture.locks, 0, 'idle polls never contend with writers');
assert.equal(fixture.closes, 0);
assert.equal(fixture.jobChecks, 2, 'compare the job generation before and after probing');
assert.deepEqual(fixture.probes, [ 3000 ]);
assert.equal(fixture.probeCalls.length, 1, 'Web and DNS status must use one init process');
assert.deepEqual(Array.from(fixture.integrationProbes[0]), [ '53335', 'dnsmasq-upstream' ]);
fixture.probeOutput = 'integration=ready\nhttps=0\nhttp=1\nquerylog=paused\n';
assert.equal(sandbox.overview().status.querylog_paused, true);
fixture.probeOutput = null;
for (const newline of [ '\n', '\r\n', '\r' ]) {
	reset();
	fixture.yaml = fixture.yaml.replace(/\n/g, newline);
	const overview = sandbox.overview();
	assert.equal(overview.config.dns_port, 53335);
	assert.equal(overview.config.web.port, 3000);
	assert.equal(fixture.reads, 1);
	assert.equal(fixture.hashes, 0);
}
fixture.integration = 1;
assert.equal(sandbox.overview().status.dns_integration, 'pending');
fixture.integration = 2;
assert.equal(sandbox.overview().status.dns_integration, 'unknown');
fixture.redirect = 'none';
fixture.integration = 0;
assert.equal(sandbox.overview().status.dns_integration, 'none');
fixture.running = false;
result = sandbox.overview();
assert.equal(result.status.dns_integration, 'none', 'none requires no core listener');
assert.equal(result.config.web, null, 'a stopped core must not advertise its Web UI');
fixture.busy = true;
assert.equal(sandbox.overview().status.dns_integration, 'unknown',
	'none must still respect the shared transaction lock');
fixture.busy = false;
fixture.jobEntries = [ 'removing' ];
assert.equal(sandbox.overview().status.dns_integration, 'unknown',
	'none must not probe during package maintenance');
reset();
fixture.running = false;
assert.equal(sandbox.overview().status.dns_integration, 'unknown', 'unexpected stop');
fixture.enabled = '0';
assert.equal(sandbox.overview().status.dns_integration, 'disabled');
for (const pending of [ sandbox.MEMORY_STATE_PATH, '/etc/luci-app-adguardhome-core/transaction',
	'/var/run/luci-app-adguardhome/passwall-pending', '/var/run/luci-app-adguardhome/passwall2-pending' ]) {
	fixture.pendingPath = pending;
	assert.equal(sandbox.overview().status.dns_integration, 'unknown', pending);
}
fixture.pendingPath = '';
fixture.busy = true;
assert.equal(sandbox.overview().status.dns_integration, 'unknown');
for (const unavailable of [ 'connectionUnavailable', 'serviceFailure' ]) {
	reset();
	fixture[unavailable] = true;
	result = sandbox.overview();
	assert.equal(result.status.running, null, `${unavailable}: unknown is not stopped`);
	assert.equal(result.config.web, null);
	assert.deepEqual(fixture.integrationProbes, []);
}
reset();
fixture.emptyService = true;
assert.equal(sandbox.overview().status.running, false,
	'a successful lookup with no instance means stopped');
reset();
sandbox.overview();

fixture.yaml = 'dns:\n  port: 5354\nhttp:\n  address: 0.0.0.0:3080\n';
fixture.listening = [ 3080 ];
fixture.requested = '1';
fixture.active = true;
result = sandbox.overview();
assert.equal(result.status.memory_requested, true);
assert.equal(result.status.memory_active, true);
assert.equal(result.config.dns_port, 5354, 'a new request must not reuse stale YAML values');
assert.equal(result.config.web.port, 3080);
assert.equal(fixture.cursors, 2);
assert.equal(fixture.serviceCalls, 2);
assert.equal(fixture.reads, 2);
assert.equal(fixture.hashes, 0, 'fresh polling must keep skipping the unused revision');

reset();
fixture.yaml += 'tls:\n  enabled: true\n  server_name: router.example.com\n' +
	'  port_https: 1029\n  certificate_path: /etc/cert.pem\n  private_key_path: /etc/key.pem\n';
result = sandbox.overview();
assert.deepEqual(fixture.probes, [ 1029, 3000 ], 'HTTPS failure may fall back to HTTP');
assert.equal(result.config.web.scheme, 'http');
assert.equal(fixture.locks, 0, 'fallback must not take the task lock');
assert.equal(fixture.jobChecks, 2, 'fallback shares the same pair of task observations');
assert.equal(fixture.serviceCalls, 1, 'fallback must not re-query the core service');
assert.equal(fixture.probeCalls.length, 1, 'HTTPS, HTTP fallback and DNS must share one init process');

fixture.listening = [ 1029, 3000 ];
assert.equal(sandbox.overview().config.web.scheme, 'https', 'a listening HTTPS candidate must take precedence');
fixture.yaml += '  force_https: true\n';
fixture.listening = [ 3000 ];
assert.equal(sandbox.overview().config.web, null, 'forced HTTPS must never fall back to HTTP');
assert.equal(fixture.probeCalls[fixture.probeCalls.length - 1][3], '0', 'forced HTTPS must not request an HTTP probe');

for (const failure of [ 'open', 'read', 'exit' ]) {
	reset();
	fixture.probeFailure = failure;
	const failed = sandbox.overview();
	assert.equal(failed.status.running, true);
	assert.equal(failed.config.dns_port, 53335);
	assert.equal(failed.status.dns_integration, 'unknown');
	assert.equal(failed.config.web, null, `${failure}: failed combined probes must not advertise endpoints`);
	assert.equal(fixture.probeCloses, failure === 'open' ? 0 : 1);
}
for (const output of [ '', 'integration=ready\nhttps=0\nhttp=1\nextra',
	'integration=invalid\nhttps=0\nhttp=1\n', 'integration=ready\nhttps=0\nhttp=2\n' ]) {
	reset();
	fixture.probeOutput = output;
	const failed = sandbox.overview();
	assert.equal(failed.status.dns_integration, 'unknown', 'malformed output must fail closed');
	assert.equal(failed.config.web, null);
}
reset();
fixture.redirect = 'none; injected-command';
assert.equal(sandbox.overview().config.web.port, 3000, 'invalid DNS mode may still expose a verified Web endpoint');
assert.equal(fixture.probeCalls[0][1], 'unknown', 'untrusted redirect bytes must never enter a shell command');
reset();
fixture.yaml = 'http:\n  address: 0.0.0.0:3000\n';
result = sandbox.overview();
assert.equal(result.config.web.port, 3000, 'unavailable DNS port must not suppress an independent Web probe');
assert.equal(result.status.dns_integration, 'unknown');
assert.equal(fixture.probeCalls[0][0], '0');

for (const gate of [ 'busy', 'unsafeLock', 'stopped' ]) {
	reset();
	if (gate === 'stopped')
		fixture.running = false;
	else
		fixture[gate] = true;
	result = sandbox.overview();
	assert.equal(result.config.dns_port, 53335, `${gate}: YAML DNS port remains available`);
	assert.equal(result.config.web, null, `${gate}: no endpoint should be advertised`);
	assert.deepEqual(fixture.probes, [], `${gate}: rc.common must not be invoked`);
	assert.equal(fixture.closes, 0, 'no acquired job lock needs releasing');
}

const jobToken = 'a'.repeat(32);
const orphan = state => ({ state, expected_hash: 'b'.repeat(64), candidate_hash: 'c'.repeat(64) });
for (const state of [ 'pending', 'running' ]) {
	reset();
	fixture.jobEntries = [ jobToken ];
	fixture.jobRecords[jobToken] = orphan(state);
	result = sandbox.overview();
	assert.equal(result.config.web.port, 3000, `${state}: a free lock permits recovery and probing`);
	assert.equal(result.status.dns_integration, 'ready');
	assert.equal(fixture.jobRecords[jobToken].state, 'indeterminate',
		'recovery must never infer transaction success from current service state');
	assert.deepEqual(fixture.recoveries, [ jobToken ]);
	assert.equal(fixture.locks, 1);
	assert.equal(fixture.closes, 1, 'orphan recovery releases its lock before probing');
	assert.equal(sandbox.overview().config.web.port, 3000);
	assert.deepEqual(fixture.recoveries, [ jobToken ], 'later polls must preserve the terminal record');
}

const temporary = `.${jobToken}.rpcd-${'d'.repeat(32)}`;
for (const gate of [ 'busy', 'unsafeLock', 'maintenance', 'unsafe-marker', 'unsafe-entry',
	'invalid-record', 'unavailable-directory', 'unsafe-temporary', 'recovery-failure' ]) {
	reset();
	fixture.jobEntries = [ jobToken ];
	fixture.jobRecords[jobToken] = orphan('running');
	if (gate === 'busy' || gate === 'unsafeLock')
		fixture[gate] = true;
	else if (gate === 'maintenance' || gate === 'unsafe-marker') {
		fixture.jobEntries.push('removing');
		if (gate === 'unsafe-marker')
			fixture.maintenanceMetadata.mode = 0o644;
	}
	else if (gate === 'unsafe-entry')
		fixture.jobEntries.push('unexpected');
	else if (gate === 'invalid-record')
		fixture.jobRecords[jobToken] = null;
	else if (gate === 'unavailable-directory')
		fixture.jobEntries = null;
	else if (gate === 'unsafe-temporary') {
		fixture.jobEntries.push(temporary);
		fixture.temporaryMetadata = { type: 'link' };
	}
	else
		fixture.recoverySucceeds = false;
	result = sandbox.overview();
	assert.equal(result.config.web, null, `${gate}: no endpoint should be advertised`);
	assert.equal(result.status.dns_integration, 'unknown');
	assert.deepEqual(fixture.probes, []);
	assert.deepEqual(fixture.recoveries, gate === 'recovery-failure' ? [ jobToken ] : [],
		`${gate}: an unsafe or active task must never be recovered`);
	if (fixture.jobRecords[jobToken])
		assert.equal(fixture.jobRecords[jobToken].state, 'running');
}

reset();
for (const changed of [ 'maintenance', 'pending', 'running', 'success', 'failure', 'indeterminate' ]) {
	reset();
	fixture.duringProbe = () => {
		fixture.jobEntries = [ changed === 'maintenance' ? 'removing' : jobToken ];
		fixture.jobRecords[jobToken] = orphan(changed);
	};
	const raced = sandbox.overview();
	assert.equal(raced.config.web, null, changed);
	assert.equal(raced.status.dns_integration, 'unknown', changed);
	assert.equal(fixture.locks, 0, 'never claim an in-flight transaction as an orphan on the second scan');
	assert.deepEqual(fixture.recoveries, []);
}
reset();
fixture.jobEntries = [ temporary ];
fixture.temporaryMetadata = { type: 'file', uid: 0, gid: 0, mode: 0o600, nlink: 1, size: 0 };
assert.equal(sandbox.overview().config.web.port, 3000,
	'an abandoned safe temporary task record must not suppress the management link');
assert.deepEqual(fixture.jobEntries, [ temporary ], 'overview leaves temporary-file cleanup to a write request');

reset();
fixture.configFile = '/etc/AdGuardHome/other.yaml';
result = sandbox.overview();
assert.equal(result.config.dns_port, null, 'inconsistent UCI config_file must not be read');
assert.equal(result.config.web, null);
assert.deepEqual(fixture.probes, []);

reset();
fixture.throwRead = true;
result = sandbox.overview();
assert.equal(result.status.running, true, 'a failed YAML read must retain the measured service status');
assert.equal(result.config.web, null);
assert.equal(fixture.locks, 0, 'an exception must not leak the job lock');

reset();
fixture.closeSucceeds = false;
fixture.jobEntries = [ jobToken ];
fixture.jobRecords[jobToken] = orphan('running');
assert.equal(sandbox.overview().config.web, null, 'failed lock cleanup must hide the endpoint');

for (const failure of [ 'badInode', 'badDevice', 'badSize', 'fileCloseSucceeds' ]) {
	reset();
	fixture[failure] = failure !== 'fileCloseSucceeds';
	assert.equal(sandbox.overview().config.dns_port, null,
		`${failure}: hashless status reads must retain the checked-file boundary`);
	assert.equal(sandbox.rpc.get_yaml.call().error, 'YAML configuration is unavailable',
		`${failure}: editor reads must retain the same checked-file boundary`);
}

reset();
fixture.yaml += '\0extra: data\n';
assert.ok(sandbox.rpc.get_yaml.call().error, 'an editor cannot safely round-trip a NUL through ubus');
assert.equal(sandbox.rpc.get_credentials.call().available, false);
assert.equal(sandbox.overview().config.dns_port, null);

reset();
assert.equal(sandbox.rpc.get_overview.call().config.dns_port, 53335);
assert.equal(fixture.hashes, 0, 'the overview RPC must use the hashless reader');
const editor = sandbox.rpc.get_yaml.call();
const rawHash = digest(fixture.yaml);
const originalHash = digest(`${fixture.configFile}\n${rawHash}`);
assert.equal(editor.sha256, originalHash, 'the editor revision must bind the path to the file digest');
assert.equal(editor.content_sha256, rawHash, 'read-back must expose the final digest used by the worker');
assert.equal(editor.raw_hash, undefined, 'internal field names must stay private');
assert.equal(editor.content, fixture.yaml);
assert.equal(fixture.hashes, 2);
const credentials = sandbox.rpc.get_credentials.call();
assert.equal(credentials.sha256, originalHash, 'credentials must retain a fresh CAS revision');
assert.equal(credentials.content_sha256, undefined, 'only the YAML read needs the content digest');
assert.equal(credentials.username, 'admin');
assert.equal(credentials.path, fixture.configFile);
assert.equal(credentials.can_rename, true);
assert.equal(fixture.hashes, 4);
const readsBeforeTemplate = fixture.reads;
const restored = sandbox.rpc.reset_yaml.call({ args: { sha256: originalHash } });
assert.equal(restored.content, template);
assert.equal(restored.sha256, undefined, 'reset must not return an unused template revision');
assert.equal(fixture.reads, readsBeforeTemplate, 'loading the template does not reread the active YAML');
assert.equal(fixture.hashes, 4, 'loading the template does not calculate an unused active or template hash');
assert.equal(fixture.yaml, editor.content, 'reset must remain an editor-only operation');

fixture.yaml += '# external edit\n';
assert.equal(sandbox.rpc.reset_yaml.call({ args: { sha256: originalHash } }).content,
	template, 'loading the template does not depend on the active revision; the eventual save checks it');
assert.ok(sandbox.rpc.reset_yaml.call({ args: { sha256: 'invalid' } }).error,
	'the existing public revision parameter must still be validated');
assert.equal(sandbox.rpc.set_credentials.call({ args: {
	username: 'operator', password_hash: '', sha256: originalHash,
} }).error, 'YAML changed since the credential dialog was opened',
'credential updates must reject the outdated revision before staging any write');
assert.equal(sandbox.rpc.get_yaml.call().sha256, digest(`${fixture.configFile}\n${digest(fixture.yaml)}`),
	'the next editor read must return the new revision, not a cached hash');

reset();
fixture.hashUnavailable = true;
assert.equal(sandbox.rpc.get_overview.call().config.dns_port, 53335,
	'status must not depend on an unused digest');
assert.equal(fixture.hashes, 0);
assert.equal(sandbox.rpc.get_yaml.call().error, 'YAML configuration is unavailable',
	'an editor read must still fail closed if its required digest is unavailable');

assert.equal((source.match(/read_yaml\([^)]*, false\)/g) ?? []).length, 1,
	'only the status-only reader may suppress hashing; editor/CAS paths keep the default');

const acl = JSON.parse(fs.readFileSync(path.join(packageRoot,
	'root/usr/share/rpcd/acl.d/luci-app-adguardhome.json'), 'utf8'));
assert.ok(acl['luci-app-adguardhome'].read.ubus['luci.adguardhome'].includes('get_overview'));
assert.match(source, /get_overview:\s*\{\s*args: \{ poll: false \},\s*call: function\(request\) \{\s*return deferred_read\(request, \(snapshot\) => overview_info\(snapshot\), 'overview'\);/);
for (const unused of [ 'get_status', 'get_config_info' ]) {
	assert.equal(sandbox.rpc[unused], undefined);
	assert.ok(!acl['luci-app-adguardhome'].read.ubus['luci.adguardhome'].includes(unused));
}

// Stop at the transaction boundary to count path resolution independently of
// the existing native worker/staging integration test.
reset();
let pathReads = 0;
let submissions = 0;
sandbox.config_path = () => { pathReads++; return fixture.configFile; };
sandbox.random_token = () => 'a'.repeat(32);
sandbox.prepare_yaml_job = (token, expected, candidate, kind) => {
	assert.equal(kind, 'yaml', 'editor and account jobs share the YAML status method');
	submissions++;
	assert.equal(expected, rawHash, 'the worker needs the raw content digest');
	return { error: 'path checked' };
};
sandbox.join = (separator, values) => values.join(separator);
sandbox.credential_record = () => ({
	username: 'admin', name_line: 0, name_prefix: '  - name: ', record_count: 1,
	start: 0, section: 'users:\n  - name: admin', fields: /\n[^\n]+/g,
});
vm.runInContext(extractFunction('update_yaml'), sandbox);
const editCredentials = () => sandbox.rpc.set_credentials.call({ args: {
	username: 'operator', password_hash: '', sha256: originalHash,
} });
assert.equal(editCredentials().error, 'path checked');
assert.equal(pathReads, 1, 'credentials must reuse the verified YAML snapshot');
assert.equal(sandbox.rpc.set_yaml.call({ args: {
	content: 'dns: {}\n', sha256: originalHash, verified_path: '/tmp/untrusted',
} }).error, 'path checked');
assert.equal(pathReads, 2, 'the public YAML method must resolve its path and ignore caller-supplied paths');
fixture.workDir = '/mnt/other';
fixture.configFile = fixture.workDir + '/AdGuardHome.yaml';
assert.notEqual(sandbox.rpc.get_yaml.call().sha256, originalHash);
assert.equal(sandbox.rpc.get_credentials.call().path, fixture.configFile,
	'an identical username in a new directory must show the current YAML path');
assert.match(sandbox.rpc.set_yaml.call({ args: {
	content: 'dns: {}\n', sha256: originalHash, verified_yaml: editor,
} }).error, /location changed/);
assert.match(editCredentials().error, /YAML changed/);
reset();
fixture.yaml += '# external edit\n';
assert.match(sandbox.update_yaml('dns: {}\n', originalHash).error, /changed/);
assert.equal(submissions, 2, 'neither stale content nor a different path with identical bytes may stage an update');

console.log('single-snapshot overview RPC, concurrent probes and descriptor safety tests passed');
