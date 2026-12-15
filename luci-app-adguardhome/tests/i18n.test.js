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
for (const file of [ 'adguardhome/operation', 'view/adguardhome/overview', 'view/adguardhome/log', 'view/adguardhome/yaml' ]) {
	for (const [, id] of source(file).matchAll(/\b_\('([^']+)'\)/g))
		check(id);
}

const overview = source('view/adguardhome/overview');
const helpers = {
	_: id => catalog.get(id) || id,
	operation: { requestActive: fn => fn() },
	callGetVersions: () => ({ version: 'AdGuard Home, version v1.0.1', plugin_version: '3.8.1' }),
};
vm.runInNewContext(extractFunction(overview, 'normalizeSettings') +
	'\nasync ' + extractFunction(overview, 'getVersions'), helpers);
assert.throws(() => helpers.normalizeSettings({ error: 'Current settings are unavailable or invalid' }), /当前设置/);
helpers.getVersions().then(({ core }) => assert.equal(core, 'v1.0.1')).catch(error => {
	console.error(error);
	process.exitCode = 1;
});
