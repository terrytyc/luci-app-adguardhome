'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const packageRoot = path.resolve(__dirname, '..');
const rpcPath = path.join(
	packageRoot,
	'root/usr/share/rpcd/ucode/luci.adguardhome'
);
const source = fs.readFileSync(rpcPath, 'utf8');

const extractFunction = require('./lib/source').extractFunction.bind(null, source);

function extractConstant(name) {
	const match = source.match(new RegExp(`^const ${name} = .+;$`, 'm'));
	assert.ok(match, `missing ${name} constant`);
	return match[0];
}

const constants = [
	'CONFIG_NAME',
	'CONFIG_SECTION',
	'LUCI_SECTION',
	'CONFIG_FILENAME',
	'MAX_MEMORY_WRITEBACK_INTERVAL',
	'MAX_WORK_DIR_LENGTH',
	'MAX_WORK_DIR_COMPONENT_LENGTH',
].map(extractConstant).join('\n');
const functions = [
	'valid_work_dir',
	'configured_boolean',
	'configured_interval',
	'settings_revision',
	'committed_config',
	'settings_snapshot',
	'settings_candidate',
].map(extractFunction).join('\n')
	.replace(/for \(let component in components\)/g,
		'for (let component of components)');

const fixture = {
	enabled: '1',
	configFile: '/etc/AdGuardHome/AdGuardHome.yaml',
	workDir: '/etc/AdGuardHome',
	verbose: '0',
	redirect: 'dnsmasq-upstream',
	runFromMemory: '0',
	interval: '60',
	lstatCalls: 0,
	mountReads: 0,
	fstab: null,
	mounts: '/dev/root / ext4 rw 0 0\ntmpfs /tmp tmpfs rw 0 0\n' +
		'tmpfs /opt/ram tmpfs rw 0 0\n/dev/sda1 /tmp/disk ext4 rw 0 0\n',
};

function cursor() {
	return {
		load: name => [ '/etc/config/aghmanager', '/etc/config/fstab' ].includes(name),
		foreach(config, section, callback) {
			for (const entry of fixture.fstab ?? []) callback(entry);
		},
		get(config, section, option) {
			return {
				'aghmanager.config.enabled': fixture.enabled,
				'aghmanager.config.config_file': fixture.configFile,
				'aghmanager.config.work_dir': fixture.workDir,
				'aghmanager.config.verbose': fixture.verbose,
				'aghmanager.config.jail_mount': fixture.mountsRO,
				'aghmanager.luci.managed_jail_mount': fixture.managedRO,
				'aghmanager.luci.redirect': fixture.redirect,
				'aghmanager.luci.run_from_memory': fixture.runFromMemory,
				'aghmanager.luci.memory_writeback_interval': fixture.interval,
				'aghmanager.luci.passwall_sync': fixture.passwallSync,
			}[`${config}.${section}.${option}`];
		},
		unload() {},
	};
}

const sandbox = {
	index: (list, item) => list.indexOf(item),
	type(value) {
		if (Array.isArray(value))
			return 'array';
		if (typeof value === 'boolean')
			return 'bool';
		if (Number.isInteger(value))
			return 'int';
		if (value === null)
			return 'null';
		return typeof value;
	},
	lc: value => value.toLowerCase(),
	match: (value, expression) => value.match(expression),
	int: value => Math.trunc(Number(value)),
	length: value => value.length,
	split: (value, separator) => value.split(separator),
	substr: (value, start, count) => value.substr(start, count),
	readfile() {
		fixture.mountReads++;
		return fixture.mounts;
	},
	lstat(pathname) {
		fixture.lstatCalls++;
		if (pathname === '/etc/config/fstab')
			return fixture.fstab ? { type: 'file' } : null;
		if (pathname === '/etc')
			return { type: 'directory', uid: 0, gid: 0, mode: 0o755 };
		if (pathname === '/etc/AdGuardHome')
			return { type: 'directory', uid: 853, gid: 853, mode: 0o700 };
		return null;
	},
	sha256: value => crypto.createHash('sha256').update(value).digest('hex'),
	cursor,
};
vm.createContext(sandbox);
vm.runInContext(`${constants}\n${functions}\nthis.api = {
	valid_work_dir,
	configured_boolean,
	settings_snapshot,
	settings_candidate,
};`, sandbox, { filename: rpcPath });

for (const value of [ '1', 'on', 'true', 'yes', 'enabled' ])
	assert.equal(sandbox.api.configured_boolean(value), true, `${value}: native true value`);
for (const value of [ '0', 'off', 'false', 'no', 'disabled', 'ON', 'Yes', 'TRUE',
	'ENABLED', 'invalid', '', undefined, null ])
	assert.equal(sandbox.api.configured_boolean(value), false, `${value}: native default false`);

const snapshot = sandbox.api.settings_snapshot();
assert.equal(snapshot.enabled, true);
assert.equal(snapshot.config_file, undefined,
	'config_file must remain an internal value derived from work_dir');
assert.equal(snapshot.work_dir, fixture.workDir);
assert.equal(snapshot.verbose, false);
assert.equal(snapshot.redirect, fixture.redirect);
assert.equal(snapshot.run_from_memory, false);
assert.equal(snapshot.memory_writeback_interval, 60);
assert.equal(snapshot.passwall_sync, true, 'existing configurations default to automatic refresh');
assert.match(snapshot.revision, /^[0-9a-f]{64}$/);
fixture.passwallSync = '0';
const optedOut = sandbox.api.settings_snapshot();
assert.equal(optedOut.passwall_sync, false);
assert.notEqual(optedOut.revision, snapshot.revision);
for (const value of [ '1', 'on', 'enabled', null ]) {
	fixture.passwallSync = value;
	assert.equal(sandbox.api.settings_snapshot().revision, snapshot.revision);
}
for (const value of [ 'off', 'disabled', 'invalid', '' ]) {
	fixture.passwallSync = value;
	assert.equal(sandbox.api.settings_snapshot().revision, optedOut.revision);
}
delete fixture.passwallSync;
fixture.mountsRO = [ '/mnt/other/data', fixture.workDir + '/data' ];
assert.equal(sandbox.api.settings_snapshot().readonly_data, undefined);
assert.equal(sandbox.api.settings_snapshot(fixture.workDir).readonly_data, true);
assert.equal(sandbox.api.settings_snapshot('/mnt/different').readonly_data, false);
fixture.managedRO = [ fixture.workDir + '/data' ];
assert.equal(sandbox.api.settings_snapshot(fixture.workDir).readonly_data, false);
assert.equal(sandbox.api.settings_snapshot('/mnt/other').readonly_data, true);
delete fixture.mountsRO;
delete fixture.managedRO;
fixture.configFile = '/etc/AdGuardHome/other.yaml';
assert.equal(sandbox.api.settings_snapshot(), null,
	'a hand-edited config_file inconsistent with work_dir must fail closed');
fixture.configFile = '/etc/AdGuardHome/AdGuardHome.yaml';

const candidate = sandbox.api.settings_candidate(
	true,
	fixture.workDir,
	false,
	fixture.redirect,
	true,
	120,
	true
);
assert.equal(candidate.run_from_memory, true);
assert.equal(candidate.memory_writeback_interval, 120);
assert.match(candidate.revision, /^[0-9a-f]{64}$/);
assert.equal(candidate.config_file, undefined,
	'the settings candidate must not accept or expose config_file');
const legacyRecord =
	`enabled=1\n` +
	`config_file=${fixture.workDir}/AdGuardHome.yaml\n` +
	`work_dir=${fixture.workDir}\n` +
	`verbose=0\n` +
	`redirect=${fixture.redirect}\n` +
	`run_from_memory=1\n` +
	`memory_writeback_interval=120\n`;
assert.equal(candidate.revision, sandbox.sha256(legacyRecord),
	'the default must retain the previous seven-line revision');
const optedOutCandidate = sandbox.api.settings_candidate(
	true, fixture.workDir, false, fixture.redirect, true, 120, false);
assert.equal(optedOutCandidate.revision, sandbox.sha256(legacyRecord + 'passwall_sync=0\n'),
	'only opting out adds a line to the settings revision');
assert.equal(sandbox.api.settings_candidate(
	true,
	'/tmp/AdGuardHome',
	false,
	fixture.redirect,
	false,
	60,
	true
), null, 'volatile work_dir values must fail closed');
for (const workDir of [ '/opt/dns-custom', '/srv/dns', '/dns', '/opt/ramdisk/dns', '/tmp/disk/dns' ]) {
	assert.ok(sandbox.api.settings_candidate(true, workDir, false, 'none', false, 60, true),
		`${workDir}: persistent directories must not require a specific name or prefix`);
}
for (const workDir of [ '/', '/etc', '/opt/ram/dns', '/tmp/dns', '/srv/../dns',
	'/etc/luci-app-adguardhome-core', '/etc/luci-app-adguardhome-core/previous',
	'/tmp/run/luci-app-adguardhome-core/state', '/var/run/luci-app-adguardhome-core',
	'/usr/share/dns', '/etc/init.d/new', '/etc/config', '/root/.luci-app-adguardhome/jobs' ]) {
	assert.equal(sandbox.api.settings_candidate(true, workDir, false, 'none', false, 60, true), null,
		`${workDir}: unsafe or memory-backed directories must be rejected`);
}

const component255 = 'a'.repeat(255);
const component256 = `${component255}a`;
const maxWorkDir = `${Array(15).fill(`/${component255}`).join('')}/${'b'.repeat(199)}`;
assert.equal(maxWorkDir.length, 4040);
assert.ok(sandbox.api.settings_candidate(true, `/opt/${component255}`, false, 'none', false, 60, true),
	'a 255-byte component must remain valid');
let lstatCalls = fixture.lstatCalls;
let mountReads = fixture.mountReads;
assert.equal(sandbox.api.settings_candidate(
	true, `/opt/${component256}`, false, 'none', false, 60, true), null,
	'a 256-byte component must be rejected');
assert.equal(fixture.lstatCalls, lstatCalls, 'component bounds must run before lstat');
assert.equal(fixture.mountReads, mountReads, 'component bounds must run before mount parsing');
assert.ok(sandbox.api.settings_candidate(true, maxWorkDir, false, 'none', false, 60, true),
	'a 4040-byte work directory must remain valid');
lstatCalls = fixture.lstatCalls;
mountReads = fixture.mountReads;
assert.equal(sandbox.api.settings_candidate(
	true, `${maxWorkDir}b`, false, 'none', false, 60, true), null,
	'a 4041-byte work directory must be rejected');
assert.equal(fixture.lstatCalls, lstatCalls, 'total bounds must run before lstat');
assert.equal(fixture.mountReads, mountReads, 'total bounds must run before mount parsing');

const mountedFilesystems = fixture.mounts;

// Missing external mounts block reads/starts, while saved settings retain a
// revision so the user can disable the service or select another directory.
fixture.fstab = [ { target: '/mnt/disk/', enabled: '0' } ];
fixture.workDir = '/mnt/disk/AdGuardHome';
fixture.configFile = `${fixture.workDir}/AdGuardHome.yaml`;
assert.equal(sandbox.api.valid_work_dir(fixture.workDir), null);
assert.ok(sandbox.api.settings_snapshot()?.revision);
assert.equal(sandbox.api.settings_candidate(true, fixture.workDir, false, 'none', false, 60, true), null);
assert.ok(sandbox.api.settings_candidate(false, fixture.workDir, false, 'none', false, 60, true));
assert.ok(sandbox.api.valid_work_dir('/mnt/disk-other/AdGuardHome'));
fixture.mounts += '/dev/sda1 /mnt/disk ext4 ro 0 0\n';
assert.equal(sandbox.api.valid_work_dir(fixture.workDir), null);
fixture.mounts += '/dev/sda1 /mnt/disk ext4 rw 0 0\n';
assert.equal(sandbox.api.valid_work_dir(fixture.workDir), fixture.workDir);
fixture.mounts += '/dev/sda1 /mnt/disk ext4 ro 0 0\n';
assert.equal(sandbox.api.valid_work_dir(fixture.workDir), null, 'the topmost mount controls access');
fixture.fstab = null;
fixture.workDir = '/etc/AdGuardHome';
fixture.configFile = `${fixture.workDir}/AdGuardHome.yaml`;
fixture.mounts = '';
assert.equal(sandbox.api.settings_snapshot(), null, 'unknown storage must not be accepted');
fixture.mounts = mountedFilesystems;
assert.equal(sandbox.api.settings_candidate(
	true,
	fixture.workDir,
	false,
	fixture.redirect,
	false,
	10081,
	true
), null, 'oversized write-back intervals must fail closed');

const updateSource = extractFunction('update_settings');
const startSource = extractFunction('start_settings_process');
assert.doesNotMatch(updateSource, /\blaunched\b/,
	'settings must not retain an unreachable post-launch catch branch');
assert.match(updateSource,
	/prepare_yaml_job\(token, expected_revision, candidate\.revision, 'settings'\)/,
	'settings and YAML transactions must share one job lock');
assert.doesNotMatch(updateSource, /candidate\.revision == current\.revision|unchanged/,
	'every Save & Apply must reach the coordinator even when values are unchanged');
assert.match(updateSource,
	/start_settings_process\(job, expected_revision, candidate\.revision, \[\s*'settings_update'/,
	'settings must be applied asynchronously through the coordinator command');
assert.match(startSource,
	/function\(\) \{\s*finish_write_process\(\s*token, expected_hash, candidate_hash, job\.lock/,
	'the process callback must not forward or interpret a raw wait status');
assert.doesNotMatch(updateSource, /system\(|popen\(|\/bin\/sh|uci\.(?:set|commit)/,
	'the RPC transaction must not use a shell or commit UCI itself');
assert.doesNotMatch(source, /uci\.(?:set|commit)\(/,
	'the RPC backend must remain read-only with respect to UCI');
assert.doesNotMatch(source, /function settings_process_succeeded\(/,
	'raw wait status must never be treated as settings convergence proof');

assert.match(source,
	/function update_settings\(enabled, work_dir, verbose, redirect,\s*run_from_memory, interval, expected_revision, force_restart, passwall_sync\)/,
	'the settings update API must derive config_file instead of accepting it');
const setSettingsStart = source.indexOf('\tset_settings: {');
const setSettingsEnd = source.indexOf('\tget_settings_update: {', setSettingsStart);
assert.ok(setSettingsStart >= 0 && setSettingsEnd > setSettingsStart);
const setSettingsMethod = source.slice(setSettingsStart, setSettingsEnd);
assert.doesNotMatch(setSettingsMethod, /config_file/,
	'the set_settings RPC schema and call must not expose config_file');
assert.doesNotMatch(setSettingsMethod, /lock_descriptor/,
	'the public RPC must not accept the internal inherited lock descriptor');
assert.doesNotMatch(source, /\bget_password_info\s*:/,
	'the unused legacy password information RPC must be removed');
assert.doesNotMatch(source, /\bset_password\s*:/,
	'the unused legacy password update RPC must be removed');

const finishSettingsSource = extractFunction('finish_write_process');
assert.doesNotMatch(finishSettingsSource,
	/settings_snapshot|service_running|exitcode|\.code|\.signal|settings_process_succeeded/,
	'the callback may only trust the init-written authenticated terminal record');
assert.match(finishSettingsSource,
	/^function finish_write_process\(token, expected_hash, candidate_hash,\s*held_lock, kind, stage, original\)/,
	'the callback signature must not accept a process wait status');

const expectedHash = '1'.repeat(64);
const candidateHash = '2'.repeat(64);
const token = '3'.repeat(32);
let launchedArguments = null;
let settingsSnapshots = 0;
const launchSandbox = {
	CONFIG_NAME: 'aghmanager',
	has_pending_edits: () => false,
	type: sandbox.type,
	match: sandbox.match,
	settings_candidate: sandbox.api.settings_candidate,
	settings_snapshot: () => { settingsSnapshots++; return snapshot; },
	random_token: () => token,
	prepare_yaml_job: () => ({ token, lock: {}, lock_descriptor: 193 }),
	YAML_UPDATE_COMMAND: '/etc/init.d/AdGuardHome',
	uloop: {
		process(command, args) {
			assert.equal(command, '/etc/init.d/AdGuardHome');
			launchedArguments = Array.from(args);
			return {};
		},
	},
	discard_yaml_job() { assert.fail('an accepted job must not be discarded'); },
	close_yaml_job_lock() { assert.fail('the parent lock must remain held for the callback'); },
};
vm.createContext(launchSandbox);
vm.runInContext(`${startSource}\n${updateSource}\n${extractFunction('memory_writeback')}\nthis.update = update_settings; this.writeback = memory_writeback;`, launchSandbox);
vm.runInContext(`this.setSettings = ({ ${setSettingsMethod} }).set_settings;`, launchSandbox);
assert.equal(launchSandbox.setSettings.args.force_restart, false);
assert.equal(launchSandbox.setSettings.args.passwall_sync, true);
const oldPage = { ...snapshot, run_from_memory: true, memory_writeback_interval: 120 };
delete oldPage.passwall_sync;
assert.equal(launchSandbox.setSettings.call({ args: oldPage }).accepted, true,
	'old pages without either flag must keep ordinary Apply behavior');
assert.equal(settingsSnapshots, 1, 'a settings submission reads its current snapshot once');
assert.deepEqual(launchedArguments, [
	'settings_update', '1', fixture.workDir, '0', fixture.redirect, '1', '120',
	snapshot.revision, token, candidate.revision, '193', '0', '1',
], 'ordinary Apply retains the tenth lock descriptor and passes the two distinct flags');
const ordinaryArguments = [ ...launchedArguments ];
launchSandbox.has_pending_edits = () => true;
assert.match(launchSandbox.setSettings.call({ args: snapshot }).error, /pending/);
launchSandbox.has_pending_edits = () => false;
for (const force_restart of [ false, true ]) {
	assert.equal(launchSandbox.setSettings.call({ args: { ...oldPage, force_restart } }).accepted, true);
	assert.deepEqual(launchedArguments, [ ...ordinaryArguments.slice(0, -2), force_restart ? '1' : '0', '1' ],
		'the force flag must not alter settings revisions or worker credentials');
}
assert.equal(launchSandbox.setSettings.call({ args: { ...oldPage, passwall_sync: false } }).accepted, true);
assert.deepEqual(launchedArguments, [
	...ordinaryArguments.slice(0, 9), optedOutCandidate.revision, '193', '0', '0',
], 'explicit false must change the candidate revision as well as the last worker argument');
launchSandbox.settings_snapshot = () => optedOut;
launchedArguments = null;
assert.match(launchSandbox.setSettings.call({ args: oldPage }).error, /changed since/,
	'a concurrent opt-out must invalidate an older page revision');
assert.equal(launchedArguments, null);
const afterOptOut = { ...oldPage, revision: optedOut.revision, force_restart: true };
assert.equal(launchSandbox.setSettings.call({ args: afterOptOut }).accepted, true);
assert.deepEqual(launchedArguments.slice(7), [
	optedOut.revision, token, optedOutCandidate.revision, '193', '1', '0',
], 'a refreshed old page must preserve a committed opt-out, including on Force Apply');
assert.equal(launchSandbox.setSettings.call({ args: { ...afterOptOut, redirect: 'none' } }).accepted, true);
assert.equal(launchedArguments[12], '0', 'hiding the preference cannot implicitly turn it on');
assert.equal(launchSandbox.setSettings.call({ args: { ...afterOptOut, passwall_sync: true } }).accepted, true);
assert.deepEqual(launchedArguments.slice(7), [ optedOut.revision, token, candidate.revision, '193', '1', '1' ]);
launchSandbox.settings_snapshot = () => { settingsSnapshots++; return snapshot; };
settingsSnapshots = 0;
launchedArguments = null;
for (const value of [ null, 0, 1, '0', '1', 'true', [], {} ]) {
	assert.equal(launchSandbox.setSettings.call({ args: { ...snapshot, force_restart: value } }).error,
		'Invalid force restart flag');
	assert.equal(launchSandbox.setSettings.call({ args: { ...snapshot, passwall_sync: value } }).error,
		'Invalid settings');
}
assert.equal(settingsSnapshots, 0, 'invalid flags must fail before reading settings or creating a job');
assert.equal(launchedArguments, null);
launchSandbox.prepare_yaml_job = () => ({ token, reused: true });
assert.equal(launchSandbox.setSettings.call({ args: snapshot }).reused, true);
assert.match(launchSandbox.setSettings.call({ args: { ...snapshot, force_restart: true } }).error,
	/already in progress/,
	'forced Apply must not reuse an ordinary job that may skip the restart');
assert.equal(launchedArguments, null, 'reusing or rejecting an active job must not launch another worker');
launchSandbox.prepare_yaml_job = () => ({ token, lock: {}, lock_descriptor: 193 });
settingsSnapshots = 0;
launchedArguments = null;
assert.ok(launchSandbox.update(true, fixture.workDir, false, fixture.redirect,
	true, 120, expectedHash, false).error, 'a stale page revision is rejected before launching a worker');
assert.equal(settingsSnapshots, 1);
assert.equal(launchedArguments, null);

// Legacy directories can be retained only to stop the existing instance.
// The exemption is derived from the authoritative snapshot inside the RPC.
const legacyWorkDir = '/usr/share/legacy-agh';
launchSandbox.settings_snapshot = () => ({ ...snapshot, work_dir: legacyWorkDir });
assert.equal(launchSandbox.update(false, legacyWorkDir, false, 'none',
	false, 60, snapshot.revision, false).accepted, true);
assert.equal(launchedArguments[2], legacyWorkDir);
launchedArguments = null;
for (const [ enabled, location ] of [ [ true, legacyWorkDir ], [ false, '/etc/config/other' ] ]) {
	assert.equal(launchSandbox.update(enabled, location, false, 'none',
		false, 60, snapshot.revision, false).error, 'Invalid settings');
	assert.equal(launchedArguments, null);
}

launchSandbox.sha256 = sandbox.sha256;
launchSandbox.valid_work_dir = sandbox.api.valid_work_dir;
launchSandbox.memory_state_active = () => true;
launchSandbox.service_running = () => assert.fail('manual write-back must leave procd queries to the worker');
launchSandbox.settings_snapshot = () => ({ ...snapshot, run_from_memory: true });
let writebackJob;
launchSandbox.prepare_yaml_job = (jobToken, expected, hash, kind) => {
	assert.equal(kind, 'writeback');
	writebackJob = [ jobToken, expected, hash ];
	return { token: jobToken, lock: {}, lock_descriptor: 193 };
};
assert.equal(launchSandbox.writeback(snapshot.revision).accepted, true);
const writebackHash = sandbox.sha256(`memory_writeback:${snapshot.revision}`);
assert.deepEqual(writebackJob, [ token, snapshot.revision, writebackHash ]);
assert.deepEqual(launchedArguments, [
	'memory_writeback_job', snapshot.revision, writebackHash, token, '193',
], 'write-back accepts only a committed revision, never draft settings');
launchSandbox.settings_snapshot = () => optedOutCandidate;
launchedArguments = null;
assert.ok(launchSandbox.writeback(candidate.revision).error);
assert.equal(launchedArguments, null, 'a stale revision must not launch a RAM write-back');
assert.equal(launchSandbox.writeback(optedOutCandidate.revision).accepted, true);
assert.equal(launchedArguments[1], optedOutCandidate.revision);
launchSandbox.settings_snapshot = () => ({ ...snapshot, run_from_memory: true });
fixture.fstab = [ { target: fixture.workDir } ];
assert.ok(sandbox.api.settings_snapshot()?.revision,
	'saved settings stay readable while their required mount is unavailable');
launchedArguments = null;
assert.ok(launchSandbox.writeback(snapshot.revision).error,
	'write-back must check the required mount even when the RAM state is present');
assert.equal(launchedArguments, null);
fixture.mounts += `/dev/sda1 ${fixture.workDir} ext4 rw 0 0\n`;
assert.equal(launchSandbox.writeback(snapshot.revision).accepted, true);
fixture.fstab = null;
fixture.mounts = mountedFilesystems;
launchSandbox.prepare_yaml_job = () => ({ token, reused: true });
launchedArguments = null;
assert.equal(launchSandbox.writeback(snapshot.revision).reused, true);
assert.equal(launchedArguments, null, 'repeated requests must reuse the running job');
for (const revision of [ '', null, 'bad', expectedHash ])
	assert.ok(launchSandbox.writeback(revision).error);
launchSandbox.memory_state_active = () => false;
assert.ok(launchSandbox.writeback(snapshot.revision).error);
launchSandbox.memory_state_active = () => true;
assert.equal(launchSandbox.writeback(snapshot.revision).accepted, true);
launchSandbox.settings_snapshot = () => snapshot;
assert.ok(launchSandbox.writeback(snapshot.revision).error);
launchSandbox.prepare_yaml_job = () => ({ token, lock: {}, lock_descriptor: 193 });

for (const failure of [ 'unavailable', 'exception' ]) {
	let discarded = 0;
	let released = 0;
	launchSandbox.discard_yaml_job = () => { discarded++; return true; };
	launchSandbox.close_yaml_job_lock = () => { released++; return true; };
	launchSandbox.uloop.process = () => {
		if (failure === 'exception') throw new Error('spawn failed');
		return null;
	};
	assert.ok(launchSandbox.update(true, fixture.workDir, false, fixture.redirect,
		true, 120, snapshot.revision, false).error);
	assert.equal(discarded, 1, `${failure}: failed launch must discard its pending job`);
	assert.equal(released, 1, `${failure}: failed launch must release its held lock`);
}

let record;
let replacements;
let closes;
const finishSandbox = {
	read_yaml_job() { return record; },
	replace_yaml_job(jobToken, content) {
		replacements.push({ token: jobToken, content });
		return true;
	},
	close_yaml_job_lock() {
		closes++;
		return true;
	},
};
vm.createContext(finishSandbox);
vm.runInContext(`${finishSettingsSource}\nthis.finish = finish_write_process;`,
	finishSandbox, { filename: rpcPath });

record = {
	kind: 'settings',
	state: 'success',
	sha256: candidateHash,
	expected_hash: expectedHash,
	candidate_hash: candidateHash,
};
replacements = [];
closes = 0;
finishSandbox.finish(token, expectedHash, candidateHash, {}, 'settings');
assert.deepEqual(replacements, [],
	'a valid init-written success terminal must survive callback completion');
assert.equal(closes, 1);

record = {
	kind: 'settings',
	state: 'running',
	expected_hash: expectedHash,
	candidate_hash: candidateHash,
};
replacements = [];
closes = 0;
finishSandbox.finish(token, expectedHash, candidateHash, {}, 'settings');
assert.deepEqual(replacements, [{
	token,
	content: `indeterminate:${expectedHash}:${candidateHash}:settings\n`,
}], 'a killed coordinator without a terminal marker must be indeterminate');
assert.equal(closes, 1);

record = null;
replacements = [];
closes = 0;
finishSandbox.finish(token, expectedHash, candidateHash, {}, 'writeback');
assert.deepEqual(replacements, [{
	token,
	content: `indeterminate:${expectedHash}:${candidateHash}:writeback\n`,
}], 'a missing terminal marker must never become success');
assert.equal(closes, 1);
assert.match(source, /get_settings:\s*\{/);
assert.match(source, /set_settings:\s*\{/);
assert.match(source, /get_settings_update:\s*\{/);
assert.match(source, /return update_job_status\(request.args.token, false\);/);
assert.match(source, /return update_job_status\(request.args.token, true\);/);
assert.doesNotMatch(source, /\bconsume\s*[:,)]|request\.args\.consume/);
assert.doesNotMatch(source, /function (yaml_job_status|settings_job_status)\(/);

const jobFixture = {
	record: null,
	lockAvailable: true,
	lockError: null,
	recoverySucceeds: true,
	stageRemovalSucceeds: true,
	closeSucceeds: true,
	reads: 0,
	closes: 0,
	stageRemovals: 0,
	recoveries: 0,
};
const jobSandbox = {
	active_write_job: null,
	length: value => value.length,
	read_yaml_job() {
		jobFixture.reads++;
		return jobFixture.record;
	},
	open_yaml_job_lock() {
		return {
			file: jobFixture.lockAvailable ? {} : null,
			error: jobFixture.lockError,
		};
	},
	scan_yaml_jobs() {
		assert.fail('observing the current task must not scan historical job records');
	},
	close_yaml_job_lock() {
		jobFixture.closes++;
		return jobFixture.closeSucceeds;
	},
	discard_yaml_job() {
		assert.fail('reading a shared result must never delete its record');
	},
	remove_yaml_stage(jobToken) {
		assert.equal(jobToken, token);
		jobFixture.stageRemovals++;
		return jobFixture.stageRemovalSucceeds;
	},
	replace_yaml_job(jobToken, content) {
		assert.equal(jobToken, token);
		assert.equal(content, `indeterminate:${expectedHash}:${candidateHash}:${jobFixture.record.kind}\n`);
		jobFixture.recoveries++;
		if (jobFixture.recoverySucceeds)
			jobFixture.record = { ...jobFixture.record, state: 'indeterminate' };
		return jobFixture.recoverySucceeds;
	},
};
vm.createContext(jobSandbox);
vm.runInContext(extractFunction('mark_yaml_job_indeterminate') + '\n' +
extractFunction('update_job_status') + '\nthis.query = update_job_status;',
jobSandbox, { filename: rpcPath });

let currentKind = 'yaml';
jobSandbox.active_write_job = { token, kind: 'settings' };
assert.equal(jobSandbox.query(token, true).state, 'running');
assert.match(jobSandbox.query(token, false).error, /unavailable/);
assert.equal(jobFixture.reads, 0, 'active jobs need no disk reads even on a wrong-kind poll');
jobSandbox.active_write_job = null;
function resetJob(state) {
	Object.assign(jobFixture, {
		record: state ? {
			state, kind: currentKind, expected_hash: expectedHash, candidate_hash: candidateHash,
			sha256: candidateHash, restarted: true,
		} : null,
		lockAvailable: true, lockError: null, recoverySucceeds: true,
		stageRemovalSucceeds: true, closeSucceeds: true,
		reads: 0, closes: 0, stageRemovals: 0, recoveries: 0,
	});
}

for (const settings of [ false, true ]) {
	currentKind = settings ? 'settings' : 'yaml';
	const query = token => jobSandbox.query(token, settings);
	const label = settings ? 'settings' : 'YAML';
	const title = settings ? 'Settings' : 'YAML';
	resetJob(null);
	assert.equal(query(token).error, `${title} update job is unavailable`);
	assert.equal(jobFixture.closes, 0, 'an unavailable job must not acquire or close a lock');

	for (const state of [ 'pending', 'running', 'success', 'failure', 'indeterminate' ]) {
		resetJob(state);
		jobFixture.lockAvailable = false;
		assert.equal(query(token).state, state === 'pending' ? 'pending' : 'running',
			'a busy worker must hide terminal bytes until its lock is released');
		assert.equal(jobFixture.closes, 0);
	}

	resetJob('running');
	jobFixture.lockAvailable = false;
	jobFixture.lockError = 'unsafe lock';
	assert.equal(query(token).error, 'unsafe lock');

	for (const state of [ 'pending', 'running' ]) {
		resetJob(state);
		let result = query(token);
		assert.equal(result.state, 'done');
		assert.equal(result.ok, false);
		assert.equal(result.indeterminate, true);
		assert.equal(jobFixture.stageRemovals, settings ? 0 : 1,
			'only an interrupted YAML transaction must enter stage cleanup');
		assert.equal(jobFixture.recoveries, 1,
			'both job types must publish indeterminate through the shared helper');
		assert.equal(jobFixture.reads, 3, 'recovery must re-read the authenticated terminal record');
		assert.equal(jobFixture.closes, 1);
	}

	resetJob('running');
	jobFixture.recoverySucceeds = false;
	assert.equal(query(token).error, `Unable to recover interrupted ${label} update state`);
	assert.equal(jobFixture.closes, 1);

	resetJob('success');
	let result = query(token);
	assert.equal(result.ok, true);
	assert.equal(result.restarted, true);
	assert.equal(result[settings ? 'revision' : 'sha256'], candidateHash,
		'the two public result shapes must retain their distinct revision field');
	assert.equal(result[settings ? 'sha256' : 'revision'], undefined);
	assert.equal(jobFixture.closes, 1);
	assert.deepEqual(query(token), result,
		'a second observer of the reused token must receive the same successful result');

	resetJob('failure');
	result = query(token);
	assert.equal(result.ok, false);
	assert.equal(result.error, settings ? 'Settings were rejected or changed concurrently' :
		'YAML was rejected or changed concurrently');

	assert.deepEqual(query(token), result, 'failure results must also remain readable');
	resetJob('indeterminate');
	result = query(token);
	assert.deepEqual(query(token), result, 'unknown outcomes must remain unknown to every observer');

	resetJob('success');
	jobFixture.closeSucceeds = false;
	assert.equal(query(token).error, `Unable to release ${label} update lock`);
}

currentKind = 'yaml';
resetJob('running');
jobFixture.stageRemovalSucceeds = false;
assert.match(jobSandbox.query(token, false).error, /Unable to recover interrupted YAML/);
assert.equal(jobFixture.recoveries, 0, 'failed stage cleanup must retain the pending recovery record');

for (const state of [ 'success', 'failure', 'running', 'indeterminate' ]) {
	currentKind = 'writeback';
	resetJob(state);
	jobFixture.record.restarted = false;
	const result = jobSandbox.query(token, 'writeback');
	assert.equal(result.state, 'done');
	assert.equal(result.ok, state === 'success');
	assert.equal(result.revision, undefined, 'write-back does not publish a new settings revision');
	assert.equal(result.sha256, undefined, 'write-back does not publish a new YAML revision');
	if (state === 'success')
		assert.equal(result.restarted, false);
	else if (state === 'failure')
		assert.match(result.error, /Write-back failed/);
	else
		assert.equal(result.indeterminate, true);
	assert.equal(jobFixture.stageRemovals, 0);
	assert.deepEqual(jobSandbox.query(token, 'writeback'), result,
		'write-back results must survive repeated reads');
}
console.log('asynchronous settings and memory write-back RPC transaction tests passed');

// The shared writer retains separate creation and replacement policies while
// using one audited exclusive-create / flush / rename sequence.
const writeFixture = {};
const jobDirectory = '/var/run/luci-app-adguardhome-yaml';
const jobPath = `${jobDirectory}/${token}`;
const temporaryPath = `${jobDirectory}/.${token}.rpcd-${'4'.repeat(32)}`;
const pending = `pending:${expectedHash}:${candidateHash}:yaml\n`;
const terminal = `indeterminate:${expectedHash}:${candidateHash}:yaml\n`;
function resetWrites() {
	Object.assign(writeFixture, {
		directory: true, entries: new Map(), ensureCalls: 0,
		failure: null, unlinked: [], renamed: false,
		busy: false, lockCloses: 0, stats: 0, reads: 0,
		pathUnavailable: false,
	});
}
function jobMetadata(name) {
	if (name === jobDirectory)
		return writeFixture.directory ? { type: 'directory', uid: 0, gid: 0, mode: 0o700 } : null;
	const content = writeFixture.entries.get(name);
	return content === undefined ? null : {
		type: 'file', uid: 0, gid: 0, mode: 0o600, nlink: 1, size: content.length,
	};
}
const writeSandbox = {
	active_write_job: null,
	int: Number,
	sort: (array, compare) => array.sort(compare),
	shift: array => array.shift(),
	YAML_JOB_DIRECTORY: jobDirectory,
	YAML_MAINTENANCE_MARKER: `${jobDirectory}/removing`,
	YAML_JOB_STATE_LIMIT: 256,
	MAX_CONFIG_LENGTH: 512 * 1024,
	type: value => Array.isArray(value) ? 'array' : typeof value,
	length: value => value.length,
	match: (value, expression) => value.match(expression),
	substr: (value, start, count) => value.substr(start, count),
	push: (values, value) => values.push(value),
	config_path: () => writeFixture.pathUnavailable ? null : '/etc/AdGuardHome/AdGuardHome.yaml',
	random_token: () => '4'.repeat(32),
	lstat(name) { writeFixture.stats++; return jobMetadata(name); },
	lsdir: () => Array.from(writeFixture.entries.keys())
		.filter(name => name.startsWith(`${jobDirectory}/`))
		.map(name => name.slice(jobDirectory.length + 1)),
	open_yaml_job_lock: () => writeFixture.busy
		? { busy: true } : { file: {}, descriptor: 193 },
	close_yaml_job_lock: () => { writeFixture.lockCloses++; return true; },
	ensure_yaml_job_directory() {
		writeFixture.ensureCalls++;
		writeFixture.directory = true;
		return true;
	},
	readfile(name) {
		writeFixture.reads++;
		if (writeFixture.failure === 'wrong-record')
			return `failure:${candidateHash}:${expectedHash}:yaml\n`;
		return writeFixture.renamed && writeFixture.failure === 'post-validation'
			? 'broken' : writeFixture.entries.get(name);
	},
	open(name, mode, permissions) {
		assert.equal(mode, 'wx');
		assert.equal(permissions, 0o600);
		if (writeFixture.entries.has(name))
			return null;
		writeFixture.entries.set(name, '');
		return {
			write(content) {
				if (writeFixture.failure === 'throw')
					throw new Error('write failed');
				writeFixture.entries.set(name, content);
				return content.length - (writeFixture.failure === 'partial-write' ? 1 : 0);
			},
			flush: () => writeFixture.failure !== 'flush',
			close: () => writeFixture.failure !== 'close',
		};
	},
	rename(from, to) {
		if (writeFixture.failure === 'rename')
			return false;
		writeFixture.entries.set(to, writeFixture.entries.get(from));
		writeFixture.entries.delete(from);
		writeFixture.renamed = true;
		return true;
	},
	unlink(name) {
		writeFixture.unlinked.push(name);
		return writeFixture.entries.delete(name);
	},
};
vm.createContext(writeSandbox);
vm.runInContext([
	'yaml_job_path', 'root_private_directory', 'root_private_file', 'parse_yaml_job_state',
	'write_yaml_job', 'write_new_yaml_job', 'replace_yaml_job',
	'root_private_temporary_file', 'root_private_lock_file', 'yaml_archive_entry', 'read_yaml_job', 'read_yaml_job_file',
	'discard_yaml_job', 'yaml_stage_path', 'remove_yaml_stage', 'scan_yaml_jobs',
	'mark_yaml_job_indeterminate', 'prepare_yaml_job', 'update_job_status',
].map(extractFunction).join('\n').replace(/for \(let (\w+) in (.+)\)/g, 'for (let $1 of $2)') +
'\nthis.api = { write_new_yaml_job, replace_yaml_job, prepare_yaml_job, update_job_status, read_yaml_job, scan_yaml_jobs };',
writeSandbox, { filename: rpcPath });

resetWrites();
for (let index = 0; index < 16; index++)
	writeFixture.entries.set(`${jobDirectory}/${index.toString(16).padStart(32, '0')}`, terminal);
assert.equal(writeSandbox.api.scan_yaml_jobs(false).terminal.length, 16);
assert.equal(writeFixture.stats, 17, '16 task records need one directory check and 16 file checks, previously 32 checks');
assert.equal(writeFixture.reads, 16, 'each retained result is still freshly read');
for (const read of [ () => writeSandbox.api.read_yaml_job(token), () => writeSandbox.api.scan_yaml_jobs(false) ]) {
	resetWrites();
	writeFixture.entries.set(jobPath, terminal);
	writeFixture.directory = false;
	const result = read();
	assert.ok(result == null || result.error, 'standalone reads and scans must reject an unavailable parent directory');
	assert.equal(writeFixture.reads, 0, 'an invalid parent directory must prevent state file reads');
}

resetWrites();
writeFixture.directory = false;
assert.equal(writeSandbox.api.write_new_yaml_job(token, expectedHash, candidateHash, 'yaml'), true);
assert.equal(writeFixture.ensureCalls, 1, 'only creation may establish the private job directory');
assert.equal(writeFixture.entries.get(jobPath), pending);
assert.equal(writeFixture.entries.has(temporaryPath), false);
assert.equal(writeSandbox.api.write_new_yaml_job(token, expectedHash, candidateHash, 'yaml'), false,
	'create-only must refuse an existing job record');
assert.equal(writeFixture.entries.get(jobPath), pending);
assert.equal(writeSandbox.api.replace_yaml_job(token, terminal), true);
assert.equal(writeFixture.entries.get(jobPath), terminal);

for (const [state, reason, message] of [
	[ 'failure', '', /rejected/ ],
	[ 'failure', 'restored', /previous configuration and runtime were restored/ ],
	[ 'indeterminate', '', /was interrupted/ ],
	[ 'indeterminate', 'recovery', /recovery did not complete/ ],
	[ 'indeterminate', 'unverified', /result could not be confirmed/ ],
]) {
	resetWrites();
	const content = `${state}:${expectedHash}:${candidateHash}${reason ? ':' + reason : ''}:yaml\n`;
	writeFixture.entries.set(jobPath, content);
	const result = writeSandbox.api.update_job_status(token, false);
	assert.equal(result.state, 'done');
	assert.equal(result.ok, false);
	assert.equal(result.indeterminate === true, state === 'indeterminate', 'unconfirmed recovery must still require a reload');
	assert.match(result.error, message);
	assert.equal(writeFixture.entries.get(jobPath), content, 'reading an existing terminal must preserve its reason');
}
for (const invalid of [
	`pending:${expectedHash}:${candidateHash}:restored\n`,
	`failure:${expectedHash}:${candidateHash}:recovery\n`,
	`indeterminate:${expectedHash}:${candidateHash}:restored\n`,
	`indeterminate:${expectedHash}:${candidateHash}:unknown\n`,
]) {
	resetWrites();
	writeFixture.entries.set(jobPath, invalid);
	assert.equal(writeSandbox.api.read_yaml_job(token), null, 'only fixed state/reason combinations are valid');
}

resetWrites();
writeFixture.directory = false;
assert.equal(writeSandbox.api.replace_yaml_job(token, terminal), false,
	'replacement must not reconstruct a removed job directory');
assert.equal(writeFixture.ensureCalls, 0);
assert.equal(writeFixture.entries.size, 0);

for (const operation of [ 'create', 'replace' ]) {
	const write = () => operation === 'create'
		? writeSandbox.api.write_new_yaml_job(token, expectedHash, candidateHash, 'yaml')
		: writeSandbox.api.replace_yaml_job(token, terminal);
	for (const failure of [ 'partial-write', 'flush', 'close', 'rename', 'throw', 'wrong-record' ]) {
		resetWrites();
		writeFixture.failure = failure;
		if (operation === 'replace')
			writeFixture.entries.set(jobPath, pending);
		assert.equal(write(), false, `${operation}: ${failure} must fail`);
		assert.equal(writeFixture.entries.has(temporaryPath), false,
			`${operation}: ${failure} must remove its own temporary file`);
		assert.equal(writeFixture.entries.get(jobPath), operation === 'replace' ? pending : undefined,
			`${operation}: ${failure} must preserve the prior target`);
	}
	resetWrites();
	writeFixture.entries.set(temporaryPath, 'owned-by-another-writer');
	assert.equal(write(), false);
	assert.equal(writeFixture.entries.get(temporaryPath), 'owned-by-another-writer',
		'exclusive-create failure must never remove an unowned temporary file');

	resetWrites();
	writeFixture.failure = 'post-validation';
	assert.equal(write(), false);
	assert.equal(writeFixture.entries.has(jobPath), operation === 'replace',
		'failed final validation may remove only a record created by this call');
}

resetWrites();
assert.equal(writeSandbox.api.replace_yaml_job(token, 'invalid'), false);
assert.equal(writeFixture.entries.size, 0, 'invalid state bytes must be rejected before staging');
console.log('shared atomic job writer creation/replacement policy tests passed');

// Report the operation holding the shared lock, even across different views.
resetWrites();
writeFixture.busy = true;
const tryWrite = kind => writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, kind);
assert.equal(tryWrite('settings').error, 'The plugin is busy. Try again shortly.');
for (const [ holder, caller, label ] of [
	[ 'settings', 'writeback', 'A settings update' ],
	[ 'writeback', 'settings', 'RAM write-back' ],
	[ 'yaml', 'settings', 'A YAML update' ],
]) {
	const record = `pending:${expectedHash}:${candidateHash}:${holder}\n`;
	writeFixture.entries.set(jobPath, record);
	assert.equal(tryWrite(caller).error, `${label} is in progress. Try again shortly.`);
	assert.equal(tryWrite(holder).token, token);
	assert.equal(writeFixture.entries.get(jobPath), record);
}

resetWrites();
writeFixture.entries.set(jobPath, pending);
writeFixture.busy = true;
for (const other of [ 'settings', 'writeback' ]) {
	assert.match(writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, other).error,
		/in progress/, 'matching digests cannot alias a different operation');
	assert.match(writeSandbox.api.update_job_status(token, other === 'settings' ? true : other).error,
		/unavailable/, 'wrong status method must not observe an active task');
	assert.equal(writeFixture.entries.get(jobPath), pending);
}
const reused = writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, 'yaml');
assert.equal(reused.token, token);
assert.equal(reused.reused, true);
writeFixture.entries.set(jobPath, `success:${candidateHash}:1:${expectedHash}:${candidateHash}:yaml\n`);
writeFixture.busy = false;
const firstObserver = writeSandbox.api.update_job_status(token, false);
assert.equal(firstObserver.ok, true);
assert.deepEqual(writeSandbox.api.update_job_status(reused.token, false), firstObserver,
	'two callers sharing a real stored token must both read its terminal result');
assert.equal(writeFixture.entries.has(jobPath), true);

// A pre-upgrade job can match the default preference, never the opt-out.
resetWrites();
writeFixture.busy = true;
writeFixture.entries.set(jobPath, `pending:${snapshot.revision}:${candidate.revision}:settings\n`);
const submitSettings = next => writeSandbox.api.prepare_yaml_job(
	'5'.repeat(32), snapshot.revision, next.revision, 'settings');
assert.equal(submitSettings(candidate).token, token);
assert.match(submitSettings(optedOutCandidate).error, /in progress/);

// Upgrades can encounter untyped tasks from a still running older worker.
// Never relabel those results or reuse their token, even with identical hashes.
for (const state of [ 'pending', 'running:123' ]) {
	resetWrites();
	const legacy = `${state}:${expectedHash}:${candidateHash}\n`;
	writeFixture.entries.set(jobPath, legacy);
	writeFixture.busy = true;
	for (const method of [ false, true, 'writeback' ])
		assert.match(writeSandbox.api.update_job_status(token, method).error, /unavailable/);
	assert.equal(tryWrite('yaml').error, 'Another operation is in progress. Try again shortly.');
	assert.equal(writeFixture.entries.get(jobPath), legacy);
	writeFixture.busy = false;
	assert.equal(tryWrite('yaml').error, 'A previous operation was interrupted. Reload the page before trying again.');
	assert.match(writeFixture.entries.get(jobPath), /^indeterminate:/);
	assert.equal(writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, 'yaml').reused, false);
	assert.match(writeSandbox.api.update_job_status(token, false).error, /unavailable/);
}

resetWrites();
writeFixture.entries.set(`${jobDirectory}/removing`, '');
const maintenance = writeSandbox.api.prepare_yaml_job(
	'5'.repeat(32), expectedHash, candidateHash, 'yaml');
assert.match(maintenance.error, /package maintenance/);
assert.equal(writeFixture.entries.size, 1, 'maintenance must not create a pending job');
assert.equal(writeFixture.lockCloses, 1);

for (const settings of [ false, true, 'writeback' ]) {
	const kind = settings === 'writeback' ? 'writeback' : settings ? 'settings' : 'yaml';
	for (const terminalState of [
		`success:${candidateHash}:1:${expectedHash}:${candidateHash}:${kind}\n`,
		`failure:${expectedHash}:${candidateHash}:${kind}\n`,
		`indeterminate:${expectedHash}:${candidateHash}:${kind}\n`,
	]) {
		resetWrites();
		writeFixture.entries.set(jobPath, terminalState);
		const completed = writeSandbox.api.update_job_status(token, settings);
		assert.equal(completed.state, 'done');
		const wrongKind = settings ? false : 'writeback';
		assert.match(writeSandbox.api.update_job_status(token, wrongKind).error, /unavailable/);
		assert.deepEqual(writeSandbox.api.update_job_status(token, settings), completed,
			'the current result remains readable after a repeated query');
		const nextToken = '5'.repeat(32);
		assert.equal(writeSandbox.api.prepare_yaml_job(
			nextToken, candidateHash, '6'.repeat(64), 'yaml').reused, false);
		writeFixture.busy = true;
		assert.match(writeSandbox.api.update_job_status(token, wrongKind).error, /unavailable/);
		assert.deepEqual(writeSandbox.api.update_job_status(token, settings), completed,
			'another submission must not hide the previous completed task while its worker holds the lock');
		assert.equal(writeFixture.entries.has(jobPath), false);
		assert.equal(writeFixture.entries.get(`${jobDirectory}/.done-1-${token}`), terminalState);
		assert.match(writeFixture.entries.get(`${jobDirectory}/${nextToken}`), /^pending:/,
			'querying an old token must preserve the current worker');
		writeFixture.busy = false;
		writeFixture.entries.set(`${jobDirectory}/${nextToken}`, terminal);
		assert.deepEqual(writeSandbox.api.update_job_status(token, settings), completed);
	}
}

const activeYaml = '/etc/AdGuardHome/AdGuardHome.yaml';
resetWrites();
writeFixture.pathUnavailable = true;
writeFixture.entries.set(jobPath, terminal);
const offlineStage = `${activeYaml}.luci-${token}`;
writeFixture.entries.set(offlineStage, 'underlying storage must stay untouched');
assert.equal(writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, 'yaml').reused, false,
	'an interrupted task must not block settings recovery while its disk is offline');
assert.equal(writeFixture.entries.has(offlineStage), true,
	'offline cleanup must not remove a same-named file in the underlying filesystem');
assert.equal(writeFixture.entries.get(`${jobDirectory}/.done-1-${token}`), terminal);
for (const retained of [ 1, 15, 16 ]) {
	resetWrites();
	writeFixture.entries.set(activeYaml, 'active YAML must survive');
	const oldTokens = Array.from({ length: retained }, (_, index) => index.toString(16).padStart(32, '0'));
	for (const oldToken of oldTokens)
		writeFixture.entries.set(`${jobDirectory}/${oldToken}`, terminal);
	const oldStage = `${activeYaml}.luci-${oldTokens[0]}`;
	writeFixture.entries.set(oldStage, 'orphaned stage');
	assert.equal(writeSandbox.api.prepare_yaml_job(token, expectedHash, candidateHash, 'yaml').reused, false);
	assert.equal(writeFixture.entries.has(oldStage), false,
		'orphaned YAML stages must be cleaned by the next write, before its workdir can change');
	assert.equal(writeFixture.entries.get(activeYaml), 'active YAML must survive');
	for (const oldToken of oldTokens)
		assert.equal(writeFixture.entries.has(`${jobDirectory}/${oldToken}`), false,
			'the next submission must archive completed records retained by older versions');
	assert.equal(writeSandbox.api.scan_yaml_jobs(true).archived.length, Math.min(retained, 8));
}

resetWrites();
writeFixture.entries.set(jobPath, terminal);
writeFixture.failure = 'flush';
assert.ok(writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, 'yaml').error);
assert.equal(writeSandbox.api.update_job_status(token, false).indeterminate, true,
	'failure to create a new pending record must not lose the previous result');
writeFixture.failure = '';
assert.ok(writeSandbox.api.prepare_yaml_job(token, expectedHash, candidateHash, 'yaml').error,
	'a reused token must not shadow its own archive');
writeFixture.entries.set(`${jobDirectory}/.done-1-${token}`, pending);
assert.match(writeSandbox.api.update_job_status(token, false).error, /unavailable/,
	'archives can never promote pending or running records to completed jobs');

resetWrites();
for (let index = 1; index <= 12; index++) {
	const next = index.toString(16).repeat(32);
	assert.equal(writeSandbox.api.prepare_yaml_job(next, expectedHash, candidateHash, 'yaml').reused, false);
	assert.equal(writeSandbox.api.replace_yaml_job(next, terminal), true);
	assert.equal(writeFixture.entries.size, Math.min(9, index));
	writeFixture.entries = new Map([ ...writeFixture.entries ].reverse());
	for (let old = Math.max(1, index - 8); old < index; old++)
		assert.equal(writeSandbox.api.update_job_status(old.toString(16).repeat(32), false).state, 'done');
}
assert.match(writeSandbox.api.update_job_status('1'.repeat(32), false).error, /unavailable/);

resetWrites();
writeFixture.entries.set(jobPath, terminal);
const oversizedStage = `${activeYaml}.luci-${token}`;
writeFixture.entries.set(oversizedStage, 'x'.repeat(512 * 1024 + 1));
assert.ok(writeSandbox.api.prepare_yaml_job('5'.repeat(32), expectedHash, candidateHash, 'yaml').error);
assert.equal(writeFixture.entries.has(oversizedStage), true, 'unsafe stage files must never be removed');
assert.equal(writeFixture.entries.get(jobPath), terminal, 'failed cleanup must retain the recovery record');
assert.equal(writeFixture.lockCloses, 1);
console.log('current-task observations and terminal/stage cleanup tests passed');

let randomBytes;
const randomSandbox = {
	type: value => typeof value,
	length: value => value.length,
	hexenc: value => Buffer.from(value, 'latin1').toString('hex'),
	readfile(filename, limit) {
		assert.equal(filename, '/dev/urandom');
		assert.equal(limit, 16, 'random reads must remain bounded to 128 bits');
		return randomBytes;
	},
};
vm.createContext(randomSandbox);
vm.runInContext(extractFunction('random_token') + '\nthis.token = random_token;', randomSandbox);
for (const bytes of [ null, '', 'a'.repeat(15), 'a'.repeat(17) ]) {
	randomBytes = bytes;
	assert.equal(randomSandbox.token(), null, 'failed or short random reads must be rejected');
}
randomBytes = '\x00\xff'.repeat(8);
assert.equal(randomSandbox.token(), '00ff'.repeat(8), 'binary random bytes must survive hex encoding');
console.log('bounded native random-token read contract tests passed');
