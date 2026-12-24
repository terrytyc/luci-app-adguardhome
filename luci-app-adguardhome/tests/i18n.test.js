// SPDX-License-Identifier: Apache-2.0
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { extractFunction } = require('./lib/source');
const read = file => fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
const po = read('po/zh_Hans/AdGuardHome.po');
const catalog = new Map();
for (const [, id, str] of po.matchAll(/^msgid (".+")\r?\nmsgstr (".*")$/gm)) {
	assert.ok(!catalog.has(JSON.parse(id)), 'duplicate ' + id);
	catalog.set(JSON.parse(id), JSON.parse(str));
}

function check(id) {
	if (id === 'AdGuard Home')
		return;
	const translation = catalog.get(id);
	assert.match(translation || '', /\p{Script=Han}/u, 'missing Chinese translation for ' + id);
	assert.deepEqual(translation.match(/%[ds]/g), id.match(/%[ds]/g), id);
}

// LuCI can serve the new language pack while the browser still has 3.6 scripts.
for (const id of [
	'Working directory',
	'Persistent data and AdGuardHome.yaml are stored in this directory.',
	'Run from memory',
	'Only data is copied to RAM; the core executable and YAML stay in place. Live write-back does not restart services and cannot guarantee consistency during concurrent changes or power loss.',
	'Active storage', 'Persistent storage', 'Persistent storage (memory fallback)',
	'Persistent storage (memory on next start)',
])
	check(id);

const source = file => read('htdocs/luci-static/resources/' + file + '.js');
for (const file of [ 'adguardhome/bcrypt', 'adguardhome/operation', 'view/adguardhome/overview', 'view/adguardhome/log', 'view/adguardhome/yaml', 'view/adguardhome/core' ]) {
	for (const [, id] of source(file).matchAll(/\b_\('([^']+)'\)/g))
		check(id);
}

// RPC errors use exact keys looked up by the views. Exercise the finite job
// labels through the real formatter, without translating paths or log text.
const rpc = read('root/usr/share/rpcd/ucode/luci.adguardhome');
for (const [, id] of rpc.matchAll(/\berror:\s*(?:[\w?.]+\s*\|\|\s*)?'([^'\n]+)'/g))
	check(id);
const jobs = {
	active_write_job: null,
	open_yaml_job_lock: () => ({ file: true }),
	remove_yaml_stage: () => true,
	mark_yaml_job_indeterminate: () => false,
};
vm.runInNewContext(extractFunction(rpc, 'update_job_status'), jobs);
for (const [ kind, method ] of [ [ 'yaml', false ], [ 'settings', true ], [ 'writeback', 'writeback' ] ]) {
	for (const [ state, reason ] of [ [ null ], [ 'running' ], [ 'success' ],
		[ 'indeterminate' ], [ 'indeterminate', 'recovery' ], [ 'indeterminate', 'unverified' ],
		[ 'failure' ], [ 'failure', 'restored' ] ]) {
		jobs.read_yaml_job = () => state && { kind, state, reason };
		jobs.close_yaml_job_lock = () => state !== 'success';
		check(jobs.update_job_status('token', method).error);
	}
}

const overview = source('view/adguardhome/overview');
const helpers = {
	_: id => catalog.get(id) || id,
	operation: { requestActive: fn => fn() },
	callGetVersions: () => ({ version: 'AdGuard Home, version v1.0.1', plugin_version: '3.8.1' }),
};
vm.runInNewContext(extractFunction(overview, 'normalizeSettings') +
	'\n' + extractFunction(overview, 'errorMessage') +
	'\n' + extractFunction(source('adguardhome/bcrypt'), 'requireWebCrypto') +
	'\nasync ' + extractFunction(overview, 'getVersions'), helpers);
assert.throws(() => helpers.requireWebCrypto(), /浏览器.*getRandomValues/);
const diagnostic = 'I/O error /mnt/AdGuardHome/AdGuardHome.yaml (errno 5, %s)';
assert.equal(helpers.errorMessage(new Error(diagnostic)), diagnostic);
assert.throws(() => helpers.normalizeSettings({ error: 'Current settings are unavailable or invalid' }), /当前设置/);
helpers.getVersions().then(({ core }) => assert.equal(core, 'v1.0.1')).catch(error => {
	console.error(error);
	process.exitCode = 1;
});
