'use strict';

const assert = require('node:assert/strict');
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
	'SERVICE_NAME',
	'INSTANCE_NAME',
	'CONFIG_NAME',
	'CONFIG_SECTION',
	'LUCI_SECTION',
	'CONFIG_FILENAME',
	'MEMORY_RUNTIME_DIRECTORY',
	'MEMORY_WORK_DIRECTORY',
	'CORE_BINARY',
	'MEMORY_STATE_PATH',
	'ADGUARD_UID',
	'ADGUARD_GID',
	'MAX_WORK_DIR_LENGTH',
	'MAX_WORK_DIR_COMPONENT_LENGTH',
].map(extractConstant).join('\n');

const functionNames = [
	'valid_work_dir',
	'configured_boolean',
	'encoded_device',
	'same_inode',
	'memory_state_active',
	'committed_config',
	'configuration_state',
	'config_path',
	'service_snapshot',
	'service_lookup',
	'service_status',
];
const functions = functionNames.map(extractFunction).join('\n')
	// ucode iterates array values with `for (value in array)`; JavaScript uses
	// `of` for the same dependency-free host-test operation.
	.replace(/for \(let component in components\)/g,
		'for (let component of components)');

const PERSISTENT_WORK_DIR = '/etc/AdGuardHome';
const PERSISTENT_CONFIG = `${PERSISTENT_WORK_DIR}/AdGuardHome.yaml`;
const CUSTOM_WORK_DIR = '/mnt/storage/AdGuardHome';
const CUSTOM_CONFIG = `${CUSTOM_WORK_DIR}/AdGuardHome.yaml`;
const MEMORY_RUNTIME_DIR = '/tmp/luci-app-adguardhome-memory';
const MEMORY_WORK_DIR = `${MEMORY_RUNTIME_DIR}/work`;
const CORE_BINARY = '/usr/libexec/agh-manager/AdGuardHome';
const STATE_PATH = `${MEMORY_RUNTIME_DIR}/state`;
const BACKING_DEVICE = 2049;
const BACKING_INODE = 42;
const PERSISTENT_DATA_DEVICE = 2049;
const MEMORY_DATA_DEVICE = 23;

const fixture = {
	cursorReads: 0,
	requested: '0',
	serviceRunning: true,
	command: [ CORE_BINARY, '--config', PERSISTENT_CONFIG, '--work-dir', MEMORY_WORK_DIR ],
	workDir: PERSISTENT_WORK_DIR,
	configFile: PERSISTENT_CONFIG,
	runtimePresent: true,
	runtimeType: 'directory',
	dataPresent: true,
	entries: [ 'data' ],
	version: 5,
	persistentDataInode: 43,
	memoryDataInode: 52,
	legacyOverlay: false,
	statePersistentDataInode: 43,
	stateMemoryDataInode: 52,
	backingUid: 853,
	backingGid: 853,
	backingMode: 0o700,
	backingDataMode: 0o700,
	stateReadLimit: 0,
	symlinkPath: null,
	writablePath: null,
	filePath: null,
	lstatPaths: [],
	lsdirPaths: [],
	openPaths: [],
	readfilePaths: [],
};

const directory = (uid, gid, mode, inode, major = 8, minor = 1) => ({
	type: 'directory', uid, gid, mode, inode,
	dev: { major, minor },
});
const stateMetadata = content => ({
	type: 'file', uid: 0, gid: 0, mode: 0o600, nlink: 1,
	size: content.length, inode: 99, dev: { major: 0, minor: 23 },
});

function stateContent() {
	return `version=${fixture.version}\n` +
		`persistent_work_dir=${fixture.workDir}\n` +
		`backing_device=${BACKING_DEVICE}\n` +
		`backing_inode=${BACKING_INODE}\n` +
		`persistent_data_device=${PERSISTENT_DATA_DEVICE}\n` +
		`persistent_data_inode=${fixture.statePersistentDataInode}\n` +
		`memory_data_device=${MEMORY_DATA_DEVICE}\n` +
		`memory_data_inode=${fixture.stateMemoryDataInode}\n`;
}

function metadata(pathname) {
	if (pathname === fixture.symlinkPath)
		return { type: 'link', uid: 0, gid: 0, mode: 0o777 };
	if (pathname === fixture.filePath)
		return { type: 'file', uid: 0, gid: 0, mode: 0o644 };
	if (pathname === fixture.writablePath)
		return {
			...directory(0, 0, 0o777, 32),
			perm: { group_write: true, other_write: true },
		};
	if (pathname === '/etc')
		return directory(0, 0, 0o755, 20);
	if (pathname === PERSISTENT_WORK_DIR || pathname === fixture.workDir)
		return directory(fixture.backingUid, fixture.backingGid,
			fixture.backingMode, BACKING_INODE);
	if (pathname === '/mnt')
		return directory(0, 0, 0o755, 30);
	if (pathname === '/mnt/storage')
		return directory(0, 0, 0o755, 31);
	if (pathname === CUSTOM_WORK_DIR)
		return directory(853, 853, 0o700, BACKING_INODE);
	if (pathname === MEMORY_RUNTIME_DIR)
		return fixture.runtimePresent
			? { ...directory(0, 853, 0o710, 50, 0, 23), type: fixture.runtimeType }
			: null;
	if (pathname === MEMORY_WORK_DIR)
		return directory(853, 853, 0o700, 51, 0, 23);
	if (pathname === `${MEMORY_WORK_DIR}/data`)
		return fixture.dataPresent
			? directory(853, 853, 0o700, fixture.memoryDataInode, 0, 23)
			: null;
	if (pathname === `${fixture.workDir}/data`)
		return fixture.legacyOverlay
			? directory(853, 853, 0o700, fixture.memoryDataInode, 0, 23)
			: directory(853, 853, fixture.backingDataMode, fixture.persistentDataInode);
	if (pathname === STATE_PATH || pathname === '/proc/self/fd/77')
		return stateMetadata(stateContent());
	return null;
}

function uciCursor() {
	fixture.cursorReads++;
	return {
		load: name => name === '/etc/config/aghmanager',
		get(config, section, option) {
			const key = `${config}.${section}.${option}`;
			return {
				'aghmanager.config.work_dir': fixture.workDir,
				'aghmanager.config.config_file': fixture.configFile,
				'aghmanager.luci.run_from_memory': fixture.requested,
			}[key];
		},
		unload() {},
	};
}

const sandbox = {
	sprintf(format, value) {
		return format.replace('%u', BigInt.asUintN(64, BigInt(value)).toString());
	},
	type(value) {
		if (Array.isArray(value))
			return 'array';
		if (Number.isInteger(value))
			return 'int';
		if (value === null)
			return 'null';
		return typeof value;
	},
	length: value => value.length,
	split: (value, separator) => value.split(separator),
	substr: (value, start, count) => value.substr(start, count),
	readfile(pathname) {
		fixture.readfilePaths.push(pathname);
		return '/dev/root / ext4 rw 0 0\ntmpfs /tmp tmpfs rw 0 0\n';
	},
	match: (value, expression) => value.match(expression),
	int: value => Math.trunc(value),
	lc: value => value.toLowerCase(),
	lstat(pathname) {
		fixture.lstatPaths.push(pathname);
		return metadata(pathname);
	},
	stat: metadata,
	lsdir(pathname) {
		fixture.lsdirPaths.push(pathname);
		return pathname === MEMORY_WORK_DIR ? [ ...fixture.entries ] : null;
	},
	open(pathname) {
		fixture.openPaths.push(pathname);
		if (pathname !== STATE_PATH)
			return null;
		return {
			fileno: () => 77,
			read(limit) {
				fixture.stateReadLimit = limit;
				return stateContent().slice(0, limit);
			},
			close: () => true,
		};
	},
	cursor: uciCursor,
	connect() {
		return {
			call: () => ({
				aghmanager: {
					instances: {
						adguardhome: { running: fixture.serviceRunning, command: fixture.command },
					},
				},
			}),
			disconnect() {},
		};
	},
};
vm.createContext(sandbox);
vm.runInContext(`${constants}\n${functions}\nthis.memoryApi = {
	memory_state_active,
	config_path,
	service_status,
};`, sandbox, { filename: rpcPath });

const api = sandbox.memoryApi;

assert.match(source, /lines\[0\] == 'version=5'/,
	'only the independent version=5 RAM state layout may be active');
assert.doesNotMatch(source, /backing-data|MEMORY_BACKING_DATA_MOUNT/);
assert.match(source, /persistent_data_device=/,
	'the RPC must authenticate the persistent data identity');
assert.match(source, /memory_data_device=/,
	'the RPC must authenticate the RAM data identity');
assert.doesNotMatch(source, /^const MEMORY_CONFIG_PATH\b/m,
	'the RPC must not define an active YAML path in RAM');
assert.doesNotMatch(source, /^const LEGACY_MEMORY_CONFIG_PATH\b/m,
	'the RPC must not retain an obsolete RAM YAML path');
assert.match(source, /^const CONFIG_NAME = 'aghmanager';$/m,
	'the RPC must read the manager UCI package');
assert.match(source, /^const CONFIG_SECTION = 'config';$/m,
	'the RPC must read managed core settings from config');
assert.match(source, /^const LUCI_SECTION = 'luci';$/m,
	'the RPC must read plugin settings from luci');
assert.doesNotMatch(source, /'AdGuardHome'\s*,\s*'AdGuardHome'/,
	'the RPC must not read the removed mixed-case UCI package');
const configPathSource = extractFunction('config_path');
assert.doesNotMatch(configPathSource,
	/work_dir\s*=\s*MEMORY_WORK_DIRECTORY/,
	'config_path must never select the RAM work directory for YAML');
assert.doesNotMatch(configPathSource, /memory_namespace/,
	'a stale data-only RAM namespace must not independently hide persistent YAML');

assert.equal(api.service_status().memory_active, true,
	'a valid v5 generation with its own running work directory should be active');
assert.deepEqual(fixture.readfilePaths, [ '/proc/mounts' ],
	'one status request must validate persistent storage only once');
assert.equal(fixture.lstatPaths.length, 10,
	'RAM status must reuse the validated workdir instead of repeating its three metadata reads');
assert.equal(api.config_path(), PERSISTENT_CONFIG,
	'valid RAM mode must keep YAML in the persistent work directory');
assert.equal(api.service_status().memory_active, true,
	'the independent RAM state validator should report the active generation');

fixture.backingUid = 0;
fixture.backingGid = 853;
fixture.backingMode = 0o777;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), true,
	'a restored persistent work directory must not be rejected for its owner or mode');
fixture.backingUid = 853;
fixture.backingGid = 853;
fixture.backingMode = 0o700;

fixture.backingDataMode = 0o755;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), true,
	'a service-owned writable persistent data directory can have mode 0755');
fixture.backingDataMode = 0o555;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a read-only persistent data directory cannot be a write-back target');
fixture.backingDataMode = 0o700;

// With xino enabled, the kernel can encode a layer in the top inode bit.
fixture.persistentDataInode = -9223372036854775804n;
fixture.statePersistentDataInode = '9223372036854775812';
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), true);
fixture.statePersistentDataInode = '9223372036854775813';
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false);
fixture.persistentDataInode = fixture.statePersistentDataInode = 43;

const longPath = ('/' + 'a'.repeat(255)).repeat(15) + '/' + 'a'.repeat(199);
for (const length of [ 860, 861, 4040 ]) {
	fixture.workDir = longPath.slice(0, length);
	assert.equal(api.memory_state_active(fixture.workDir), true,
		`a valid ${length}-byte path must fit in a version=5 record`);
	assert.equal(fixture.stateReadLimit, 4309);
}
fixture.workDir += 'a';
assert.equal(api.memory_state_active(fixture.workDir), false);
fixture.workDir = PERSISTENT_WORK_DIR;

fixture.runtimePresent = false;
fixture.lstatPaths.length = 0;
fixture.lsdirPaths.length = 0;
fixture.openPaths.length = 0;
fixture.readfilePaths.length = 0;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'an absent RAM namespace cannot be active');
assert.deepEqual(fixture.lstatPaths, [ MEMORY_RUNTIME_DIR ],
	'an absent runtime directory must stop before querying persistent or RAM work directories');
assert.deepEqual(fixture.readfilePaths, [],
	'an absent runtime directory must not read /proc/mounts');
assert.deepEqual(fixture.lsdirPaths, [], 'persistent mode must not enumerate an absent RAM work directory');
assert.deepEqual(fixture.openPaths, [], 'persistent mode must not try opening an absent RAM state record');
fixture.requested = '1';
fixture.readfilePaths.length = 0;
fixture.lstatPaths.length = 0;
assert.equal(api.service_status().memory_active, false,
	'a checked memory request must not bypass the absent-runtime fast path');
assert.deepEqual(fixture.readfilePaths, [ '/proc/mounts' ]);
assert.equal(fixture.lstatPaths.length, 4,
	'without RAM, status needs only the validated workdir and absent runtime lookup');
fixture.runtimePresent = true;
fixture.requested = '0';
for (const invalid of [ 'symlinkPath', 'writablePath' ]) {
	fixture[invalid] = MEMORY_RUNTIME_DIR;
	fixture.lstatPaths.length = 0;
	fixture.lsdirPaths.length = 0;
	fixture.readfilePaths.length = 0;
	assert.equal(api.service_status().memory_active, false,
		`${invalid}: an existing abnormal runtime object must retain validation`);
	assert.deepEqual(fixture.readfilePaths, [ '/proc/mounts' ],
		'an existing abnormal runtime must still validate persistent storage');
	assert.ok(!fixture.lstatPaths.includes(MEMORY_WORK_DIR),
		'an unsafe runtime ancestor must not be traversed');
	assert.deepEqual(fixture.lsdirPaths, []);
	fixture[invalid] = null;
}
fixture.runtimeType = 'file';
fixture.lstatPaths.length = 0;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a regular file at the runtime path must not be treated as an absent namespace');
assert.ok(!fixture.lstatPaths.includes(MEMORY_WORK_DIR));
fixture.runtimeType = 'directory';
assert.equal(api.service_status().memory_active, true,
	'an existing authenticated RAM generation remains active even when memory was unchecked');

fixture.legacyOverlay = true;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a legacy RAM overlay must not be treated as a persistent write-back target');
fixture.legacyOverlay = false;

fixture.persistentDataInode = 44;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a replaced persistent data inode must fail closed');
fixture.persistentDataInode = fixture.statePersistentDataInode;

fixture.stateMemoryDataInode = 53;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a state record which no longer matches the RAM data inode must fail closed');
fixture.stateMemoryDataInode = fixture.memoryDataInode;

fixture.requested = '0';
fixture.cursorReads = 0;
let status = api.service_status();
assert.equal(fixture.cursorReads, 1,
	'each status request must use one UCI cursor for requested and active state');
assert.equal(status.memory_requested, false);
assert.equal(status.memory_active, true,
	'memory_active must not be derived from the requested checkbox');
assert.equal(status.active_work_dir, MEMORY_WORK_DIR);
assert.equal(status.persistent_work_dir, PERSISTENT_WORK_DIR);
fixture.serviceRunning = false;
assert.equal(api.service_status().active_work_dir, null, 'a retained generation is not a running core');
assert.equal(api.service_status().memory_active, false);
fixture.serviceRunning = true;
fixture.command = [ CORE_BINARY, '--work-dir', PERSISTENT_WORK_DIR, '--config', PERSISTENT_CONFIG ];
fixture.lstatPaths.length = 0;
status = api.service_status();
assert.equal(status.active_work_dir, PERSISTENT_WORK_DIR);
assert.equal(status.memory_active, false, 'a stale RAM state cannot override a local running command');
assert.ok(!fixture.lstatPaths.includes(MEMORY_RUNTIME_DIR), 'local mode must not inspect the RAM namespace');
const normal = [ CORE_BINARY, '--config', PERSISTENT_CONFIG, '--work-dir', MEMORY_WORK_DIR ];
for (const command of [ undefined, [], [ CORE_BINARY, '--work-dir' ],
	[ CORE_BINARY, '--work-dir', MEMORY_WORK_DIR ],
	[ CORE_BINARY, '--work-dir', MEMORY_WORK_DIR, '--config', CUSTOM_CONFIG ],
	[ CORE_BINARY, '--work-dir', PERSISTENT_WORK_DIR, '--config', CUSTOM_CONFIG ],
	[ '/other', '--work-dir', MEMORY_WORK_DIR, '--config', PERSISTENT_CONFIG ],
	[ CORE_BINARY, '--work-dir', '/unknown', '--config', PERSISTENT_CONFIG ],
	[ ...normal, '--work-dir', PERSISTENT_WORK_DIR ], [ ...normal, '--config', PERSISTENT_CONFIG ],
	[ ...normal, '--config=' + CUSTOM_CONFIG ], [ ...normal, '--work-dir=/different' ],
	[ ...normal, '-w', '/different' ], [ ...normal, '-c', CUSTOM_CONFIG ],
	[ ...normal, '--config' ], [ ...normal, '--work-dir' ] ]) {
	fixture.command = command;
	status = api.service_status();
	assert.equal(status.memory_active, false);
	assert.equal(status.active_work_dir, null, 'an unknown supervisor command must not invent a fallback');
}
fixture.command = normal;

fixture.requested = '1';
fixture.entries = [ 'data', 'AdGuardHome.yaml' ];
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a YAML file or any second top-level RAM work entry must invalidate RAM mode');
assert.equal(api.config_path(), PERSISTENT_CONFIG,
	'corrupt RAM data must not hide the independently bound persistent YAML');
status = api.service_status();
assert.equal(status.memory_requested, true);
assert.equal(status.memory_active, false,
	'a requested checkbox must not manufacture an active RAM state');
assert.equal(status.active_work_dir, null, 'an unverified RAM directory must not appear as local storage');

fixture.entries = [];
fixture.dataPresent = false;
assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
	'a missing RAM data directory must invalidate the data generation');
assert.equal(api.config_path(), PERSISTENT_CONFIG,
	'missing RAM data must keep persistent YAML available');

fixture.configFile = `${PERSISTENT_WORK_DIR}/other.yaml`;
assert.equal(api.config_path(), null,
	'a mismatched config_file must fail closed');
assert.equal(api.service_status().memory_active, false,
	'a mismatched config_file must not report RAM mode active');

fixture.configFile = `${MEMORY_WORK_DIR}/AdGuardHome.yaml`;
assert.equal(api.config_path(), null,
	'a YAML path in RAM must remain unavailable');

fixture.entries = [ 'data' ];
fixture.dataPresent = true;
fixture.configFile = PERSISTENT_CONFIG;
for (const old of [ 3, 4 ]) {
	fixture.version = old;
	assert.equal(api.memory_state_active(PERSISTENT_WORK_DIR), false,
		'an obsolete state record must not activate the independent layout');
}
fixture.version = 5;
fixture.workDir = CUSTOM_WORK_DIR;
fixture.configFile = CUSTOM_CONFIG;
assert.equal(api.config_path(), CUSTOM_CONFIG,
	'an exact single-UCI binding may anchor a validated custom persistent work directory');

fixture.symlinkPath = '/mnt/storage';
assert.equal(api.config_path(), null,
	'a symlink ancestor must invalidate a custom persistent YAML namespace');

fixture.symlinkPath = null;
fixture.writablePath = '/mnt/storage';
assert.equal(api.config_path(), CUSTOM_CONFIG,
	'a writable directory ancestor must remain a valid custom persistent namespace');

fixture.writablePath = null;
fixture.filePath = '/mnt/storage';
assert.equal(api.config_path(), null,
	'a non-directory mount ancestor must invalidate a custom persistent YAML namespace');

fixture.filePath = null;
fixture.workDir = '/mnt/storage/../AdGuardHome';
fixture.configFile = `${fixture.workDir}/AdGuardHome.yaml`;
assert.equal(api.config_path(), null,
	'path traversal must remain invalid even with an exact single-UCI binding');

fixture.workDir = MEMORY_WORK_DIR;
fixture.configFile = `${MEMORY_WORK_DIR}/AdGuardHome.yaml`;
assert.equal(api.config_path(), null,
	'the internal RAM directory must never become the configured work_dir');
assert.equal(api.service_status().memory_active, false,
	'an invalid work_dir must return boolean false, not null');

fixture.workDir = PERSISTENT_WORK_DIR;
fixture.configFile = PERSISTENT_CONFIG;
for (const value of [ '1', 'on', 'true', 'yes', 'enabled' ]) {
	fixture.requested = value;
	assert.equal(api.service_status().memory_requested, true,
		`status must reuse the settings boolean parser for ${value}`);
}
for (const value of [ '0', 'off', 'false', 'no', 'disabled', 'ON', 'Yes',
	'TRUE', 'ENABLED', '', undefined ]) {
	fixture.requested = value;
	assert.equal(api.service_status().memory_requested, false,
		`status must reject a disabled or invalid memory request: ${value}`);
}

console.log('v5 independent RAM directory and supervised storage mode tests passed');
