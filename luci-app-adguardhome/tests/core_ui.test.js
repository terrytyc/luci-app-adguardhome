// SPDX-License-Identifier: Apache-2.0
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { deferred } = require('./lib/helpers');
const read = file => fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
const resource = file => read('htdocs/luci-static/resources/' + file + '.js');
const source = resource('view/adguardhome/core');
const menu = JSON.parse(read('root/usr/share/luci/menu.d/luci-app-adguardhome.json'));
assert.deepEqual(menu['admin/services/adguardhome/core'], {
	title: 'Core Management', order: 40, action: { type: 'view', path: 'adguardhome/core' },
});
assert.doesNotMatch(source, /innerHTML|require poll|setInterval|require uci|require fs|alert-message|spinning/);
assert.match(source, /\/usr\/libexec\/agh-manager\/AdGuardHome/);
assert.doesNotMatch(source, /\/usr\/bin\/AdGuardHome/);

const token = 'a'.repeat(32);
const empty = {
	token, recovery_pending: false,
	installed: '', previous: '', latest: '', available: false, arch: 'amd64', checked: 0,
	auto_update: false, update_time: '04:00', scheduler_ready: true, held_version: '',
	auto_check: true, busy: false, phase: 'idle', action: '', result: '', check_result: '', running: false,
};
const release = {
	...empty, latest: '1.2.3', available: true, checked: 1700000000,
	action: 'check', result: 'ok', check_result: 'ok',
};
const upgrade = { ...release, installed: '1.2.2', previous: '1.2.1', running: true };
const current = { ...upgrade, installed: release.latest, previous: upgrade.installed, available: false, action: 'install' };

// Run the LuCI view and its real bounded polling helper with a deterministic
// RPC transcript. No real timers, network requests or router are required.
async function loadPage(states, writable = true) {
	const calls = [];
	const delays = [];
	const modals = [];
	const responses = [];
	const module = { extend: value => value };
	const window = Object.assign(new EventTarget(), {
		setTimeout(fn, ms) { delays.push(ms); queueMicrotask(fn); },
		location: { reload: () => assert.fail('unrequested reload') },
	});
	function E(tag, attrs, children = []) {
		assert.ok(Array.isArray(children), 'use text children instead of LuCI HTML');
		return { tag, attrs, children, isConnected: true, closest: () => null,
			textContent: children.join(''), click: attrs.click, change: attrs.change };
	}
	const sandbox = vm.createContext({
		window, E, document: { hidden: false }, baseclass: module, view: module,
		_: text => text,
		L: { resource: file => file, hasViewPermission: () => writable },
		ui: {
			showModal(title, [body, warning, buttons]) {
				modals.push({ title, body, warning, cancel: buttons.children[0], confirm: buttons.children[2] });
			},
			hideModal() { modals.at(-1).confirm.isConnected = false; },
		},
		rpc: {
			declare({ object, method, params, reject }) {
				assert.equal(object, 'luci.adguardhome');
				assert.ok([ 'get_core_state', 'core_action' ].includes(method));
				assert.deepEqual(Array.from(params || []), method === 'core_action' ? [ 'action', 'version', 'update_time' ] : []);
				assert.equal(reject, true);
				return async (...args) => {
					calls.push([ method, ...args ]);
					const value = method === 'core_action' ? responses.shift() || { accepted: true, token } : states.shift();
					if (value instanceof Error)
						throw value;
					return value;
				};
			},
		},
	});
	vm.runInContext('String.prototype.format = function(v) { return this.replace("%s", v); }', sandbox);
	const evaluate = code => vm.runInContext('(function(){\n' + code + '\n})()', sandbox);
	sandbox.operation = evaluate(resource('adguardhome/operation'));
	const page = evaluate(source);
	const root = page.render(await page.load());
	return { page, root, calls, delays, modals, responses, window,
		writes: () => calls.filter(call => call[0] === 'core_action'),
		revoke: () => { writable = false; } };
}

function assertLocked(page) {
	for (const control of [ page.policy, page.updateTime, page.saveSchedule, page.check, page.install, page.rollback ])
		assert.equal(control.disabled, true);
}

async function main() {
	{
		const { page, calls, modals, delays, responses, writes } = await loadPage([
			empty, { ...empty, busy: true, phase: 'checking' }, release,
			{ ...release, busy: true, phase: 'downloading' }, { ...current, previous: '', running: false },
		]);
		assert.deepEqual(calls, [ [ 'get_core_state' ] ], 'opening the page only reads local state');
		assert.deepEqual(delays, []);
		assert.equal(page.values.installed.textContent, 'Not installed');
		assert.equal(page.values.checked.textContent, 'Not checked yet');
		assert.equal(page.policy.value, 'auto_on');
		assert.equal(page.updateTime.value, '04:00');
		assert.equal(page.saveSchedule.disabled, true);
		assert.equal(page.install.textContent, 'Install');
		assert.equal(page.install.disabled, true);
		assert.equal(page.rollback.disabled, true);
		const check = page.check.click();
		assert.equal(page.values.operation.attrs['aria-live'], 'polite');
		assert.match(page.values.operation.textContent, /Checking/);
		assert.equal(page.notice.hidden, true, 'progress never inserts another row above the buttons');
		await check;
		assert.deepEqual(writes(), [ [ 'core_action', 'check', '', '' ] ]);
		assert.equal(page.values.checked.textContent, new Date(release.checked * 1000).toLocaleString());
		assert.equal(page.values.checkResult.textContent, 'Ready to install');
		assert.equal(page.install.disabled, false);
		page.install.click();
		assert.match(modals[0].body.textContent, /1\.2\.3.*GitHub/);
		assert.match(modals[0].warning.textContent, /DNS/);
		modals[0].cancel.click();
		modals[0].confirm.click();
		assert.equal(writes().length, 1, 'a cancelled confirmation cannot submit');
		page.install.click();
		const pending = deferred();
		responses.push(pending.promise);
		const install = modals[1].confirm.click();
		assertLocked(page);
		modals[1].confirm.click();
		page.check.click();
		page.refresh.click();
		assert.deepEqual(writes().slice(1), [ [ 'core_action', 'install', '1.2.3', '' ] ]);
		pending.resolve({ accepted: true, token });
		await install;
		assert.equal(page.values.installed.textContent, '1.2.3');
		assert.match(page.values.running.textContent, /Start the service/);
		assert.equal(page.values.checkResult.textContent, 'Up to date');
		assert.equal(page.install.disabled, true);
		assert.equal(page.rollback.disabled, true);
		assert.deepEqual(delays, [ 500, 2000, 500, 2000 ], 'stop polling after each completed job');
	}

	{
		const { page, modals, writes } = await loadPage([
			upgrade, current, { ...upgrade, action: 'rollback' },
			{ ...upgrade, auto_check: false, action: 'auto_off', scheduler_ready: false },
			{ ...upgrade, action: 'auto_on', update_time: '00:05' },
		]);
		assert.equal(page.values.arch.textContent, 'amd64');
		assert.equal(page.values.running.textContent, 'Running');
		assert.equal(page.values.checkResult.textContent, 'Update available');
		assert.equal(page.install.textContent, 'Update');
		page.install.click();
		assert.deepEqual(writes(), []);
		await modals[0].confirm.click();
		assert.equal(page.values.previous.textContent, '1.2.2');
		page.rollback.click();
		assert.match(modals[1].body.textContent, /1\.2\.2.*AdGuardHome\.yaml.*data directory.*will be lost/);
		assert.equal(writes().length, 1);
		await modals[1].confirm.click();
		assert.equal(page.values.installed.textContent, '1.2.2');
		page.policy.value = 'auto_off';
		page.policy.change();
		assert.equal(page.updateTime.disabled, true);
		assert.equal(writes().length, 2, 'schedule edits are local until saved');
		const off = page.saveSchedule.click();
		assertLocked(page);
		assert.match(page.scheduleMessage.textContent, /Saving schedule/);
		assert.equal(page.policy.value, 'auto_off', 'the pending choice must not jump back');
		await off;
		assert.equal(page.policy.value, 'auto_off');
		assert.equal(page.scheduleWarning.hidden, true, 'off does not depend on cron availability');
		page.policy.value = 'auto_on';
		page.policy.change();
		assert.equal(page.updateTime.disabled, false);
		page.updateTime.value = '00:05';
		page.updateTime.change();
		await page.saveSchedule.click();
		assert.equal(page.policy.value, 'auto_on');
		assert.equal(page.saveSchedule.disabled, true);
		assert.deepEqual(writes(), [
			[ 'core_action', 'install', '1.2.3', '' ], [ 'core_action', 'rollback', '1.2.2', '' ],
			[ 'core_action', 'auto_off', '', '04:00' ], [ 'core_action', 'auto_on', '', '00:05' ],
		]);
	}

	{
		const result = { ...upgrade, action: 'auto_update', auto_update: true, held_version: '1.2.3', update_time: '23:59' };
		const { page, modals, writes } = await loadPage([ upgrade, upgrade, { ...upgrade, busy: true }, result ]);
		page.policy.value = 'auto_update';
		page.policy.change();
		assert.equal(page.updateHelp.hidden, false);
		assert.equal(page.scheduleMessage.textContent, 'Unsaved changes');
		for (const invalid of [ '', '00:60', '24:00', '12:00:59', '0:01' ]) {
			page.updateTime.value = invalid;
			page.updateTime.change();
			assert.equal(page.saveSchedule.disabled, true);
			assert.match(page.scheduleMessage.textContent, /valid time/);
			page.saveSchedule.click();
		}
		assert.deepEqual(writes(), []);
		assert.deepEqual(modals, []);
		page.updateTime.value = '23:59';
		page.updateTime.change();
		await page.refresh.click();
		assert.equal(page.policy.value, 'auto_update');
		assert.equal(page.updateTime.value, '23:59', 'refresh leaves policy drafts intact');
		page.saveSchedule.click();
		assert.match(modals[0].body.textContent, /23:59/);
		assert.match(modals[0].warning.textContent, /DNS/);
		modals[0].cancel.click();
		modals[0].confirm.click();
		assert.deepEqual(writes(), []);
		page.saveSchedule.click();
		const saving = modals[1].confirm.click();
		assertLocked(page);
		assert.equal(page.policy.value, 'auto_update');
		await saving;
		assert.deepEqual(writes(), [ [ 'core_action', 'auto_update', '', '23:59' ] ]);
		assert.equal(page.saveSchedule.disabled, true);
		assert.equal(page.scheduleMessage.textContent, 'Schedule saved.');
		assert.match(page.scheduleWarning.textContent, /skip.*1\.2\.3/);
	}

	{
		const { page, responses, writes } = await loadPage([ { ...empty, scheduler_ready: false }, empty, empty ]);
		assert.match(page.scheduleWarning.textContent, /cron/);
		assert.equal(page.saveSchedule.disabled, false, 'allow repair of a missing schedule');
		await page.saveSchedule.click();
		assert.equal(page.scheduleWarning.hidden, true);
		page.policy.value = 'auto_off';
		page.policy.change();
		responses.push({ error: 'busy' });
		await page.saveSchedule.click();
		assert.equal(page.policy.value, 'auto_on', 'restore the saved policy on rejection');
		assert.match(page.scheduleMessage.textContent, /Another operation/);
		assert.deepEqual(writes(), [
			[ 'core_action', 'auto_on', '', '04:00' ], [ 'core_action', 'auto_off', '', '04:00' ],
		]);
	}

	for (const [ override, expected ] of [
		[ {}, /Schedule saved\./ ],
		[ { update_time: '06:30' }, /Schedule saved\./ ],
		[ { auto_check: true }, /differs/ ],
	]) {
		const result = { ...upgrade, action: 'auto_off', auto_check: false, ...override };
		const { page, writes } = await loadPage([ upgrade, result ]);
		page.updateTime.value = '12:45';
		page.updateTime.change();
		page.policy.value = 'auto_off';
		page.policy.change();
		await page.saveSchedule.click();
		assert.match(page.scheduleMessage.textContent, expected, 'disabling only changes the policy');
		assert.deepEqual(writes(), [ [ 'core_action', 'auto_off', '', upgrade.update_time ] ]);
		assert.equal(page.updateTime.value, result.update_time);
	}

	{
		const { page } = await loadPage([ upgrade, { ...upgrade, action: 'auto_on' } ]);
		page.updateTime.value = '12:45';
		page.updateTime.change();
		await page.saveSchedule.click();
		assert.equal(page.updateTime.value, '04:00');
		assert.match(page.scheduleMessage.textContent, /differs/, 'a successful job must reflect the requested time');
	}

	{
		const checked = {
			...upgrade, token: 'b'.repeat(32), saved_schedule_token: token, update_time: '12:45',
			action: 'check', check_result: 'network', result: 'network', latest: '', available: false,
		};
		for (const [ override, expected ] of [
			[ {}, /Schedule saved\./ ],
			[ { update_time: '12:46' }, /differs/ ],
			[ { auto_update: true }, /differs/ ],
			[ { saved_schedule_token: '' }, /may still be running/ ],
			[ { saved_schedule_token: 'c'.repeat(32) }, /may still be running/ ],
		]) {
			const { page, writes } = await loadPage([ upgrade, { ...checked, ...override } ]);
			page.updateTime.value = '12:45';
			page.updateTime.change();
			await page.saveSchedule.click();
			assert.match(page.scheduleMessage.textContent, expected);
			assert.match(page.values.operation.textContent, /Check for updates.*network access/);
			assert.match(page.values.checkResult.textContent, /network access/);
			assert.deepEqual(writes(), [ [ 'core_action', 'auto_on', '', '12:45' ] ]);
		}
		const { page } = await loadPage([ upgrade, checked ]);
		await page.check.click();
		assert.match(page.notice.textContent, /may still be running/, 'save receipts never confirm other operations');
	}

	{
		const installation = { ...current, auto_update: true, token: '', saved_schedule_token: token };
		const { page, modals } = await loadPage([ upgrade,
			{ ...installation, busy: true, phase: 'switching' }, { ...installation, result: 'recovered' } ]);
		page.policy.value = 'auto_update';
		page.policy.change();
		page.saveSchedule.click();
		await modals[0].confirm.click();
		assert.equal(page.scheduleMessage.textContent, 'Schedule saved.');
		assert.match(page.values.operation.textContent, /installation.*previous state was restored/);
	}

	for (const [ result, message ] of [
		[ 'snapshot', /snapshot.*persistent directory.*plugin log/i ],
		[ 'stale', /selected version has changed/i ],
	]) {
		const { page, modals } = await loadPage([ current, { ...current, action: 'rollback', result } ]);
		page.rollback.click();
		await modals[0].confirm.click();
		assert.match(page.values.operation.textContent, message);
		assert.equal(page.values.installed.textContent, current.installed);
	}

	{
		const { page, writes, modals } = await loadPage([ upgrade, current ], false);
		assertLocked(page);
		page.install.click();
		page.rollback.click();
		page.saveSchedule.click();
		page.check.click();
		await page.refresh.click();
		assert.equal(page.values.installed.textContent, '1.2.3');
		assertLocked(page);
		assert.deepEqual(writes(), []);
		assert.deepEqual(modals, []);
	}

	{
		const { page, calls, delays } = await loadPage([
			{ ...upgrade, busy: true, phase: 'verifying' },
			new Error('read error'), { ...current, action: 'rollback', result: 'recovered' },
		]);
		assertLocked(page);
		assert.match(page.values.operation.textContent, /Verifying/);
		assert.equal(page.notice.hidden, true);
		await new Promise(setImmediate);
		assert.equal(page.values.checkResult.textContent, 'Up to date');
		assert.match(page.values.operation.textContent, /Roll back.*previous state was restored/);
		assert.equal(page.rollback.disabled, false);
		assert.deepEqual(delays, [ 2000, 2000 ]);
		assert.deepEqual(calls, Array(3).fill([ 'get_core_state' ]));
	}

	for (const state of [ {}, null, { ...upgrade, latest: '<img src=x>' }, { ...upgrade, busy: 0 }, new Error('denied'),
		{ ...upgrade, update_time: '23:60' }, { ...upgrade, auto_update: true, auto_check: false },
		{ ...upgrade, scheduler_ready: 1 }, { ...upgrade, held_version: 'invalid' } ]) {
		const { page, writes } = await loadPage([ state, { ...empty, installed: 'unknown', running: null } ]);
		assertLocked(page);
		assert.equal(page.policy.value, '');
		page.check.click();
		await page.refresh.click();
		assert.equal(page.values.installed.textContent, 'Unrecognized core');
		assert.equal(page.values.running.textContent, 'Unknown');
		assert.deepEqual(writes(), []);
	}

	{
		const { page } = await loadPage([ { ...upgrade, result: 'recovery_required' } ]);
		assert.equal(page.check.disabled, false);
		assert.equal(page.install.disabled, false);
	}

	{
		const { page } = await loadPage([ upgrade, { ...release, token: 'b'.repeat(32) } ]);
		await page.check.click();
		assert.match(page.notice.textContent, /may still be running/);
	}

	{
		const { page } = await loadPage([ upgrade, { ...release, result: 'busy' } ]);
		await page.check.click();
		assert.match(page.notice.textContent, /Another operation/);
	}

	{
		const { page, writes } = await loadPage([ { ...upgrade, result: 'recovery_required', recovery_pending: true } ]);
		assertLocked(page);
		assert.match(page.values.operation.textContent, /Recovery is incomplete/);
		page.check.click();
		page.rollback.click();
		assert.deepEqual(writes(), []);
	}

	{
		const unmanaged = { ...upgrade, installed: 'unknown', running: false };
		const { page, modals, writes } = await loadPage([
			unmanaged, { ...unmanaged, action: 'install', result: 'unmanaged' }, { ...current, running: false },
		]);
		assert.match(page.notice.textContent, /neither run nor overwrite/);
		assert.equal(page.values.checkResult.textContent, 'Ready to verify');
		assert.equal(page.install.textContent, 'Verify and adopt');
		assert.equal(page.rollback.disabled, true);
		page.rollback.click();
		page.install.click();
		assert.deepEqual(writes(), []);
		assert.match(modals[0].body.textContent, /1\.2\.3.*byte for byte/);
		assert.match(modals[0].warning.textContent, /will not change or start/);
		await modals[0].confirm.click();
		assert.match(page.values.operation.textContent, /unchanged.*back up and remove/);
		assert.equal(page.rollback.disabled, true);
		page.install.click();
		await modals[1].confirm.click();
		assert.match(page.values.running.textContent, /Start the service/);
		assert.equal(page.values.installed.textContent, '1.2.3');
		assert.deepEqual(writes(), Array(2).fill([ 'core_action', 'install', '1.2.3', '' ]));
	}

	for (const reply of [ {}, new Error('lost reply'), { accepted: true, token } ]) {
		const { page, writes, responses, calls } = await loadPage([ upgrade, ...Array(6).fill(new Error('unavailable')) ]);
		responses.push(reply);
		await page.check.click();
		assertLocked(page);
		assert.match(page.notice.textContent, /may still be running/);
		assert.equal(calls.length, reply.accepted ? 8 : 2, 'only read retries are allowed, and are bounded');
		page.check.click();
		assert.deepEqual(writes(), [ [ 'core_action', 'check', '', '' ] ]);
	}

	{
		const { page, responses, calls, modals, revoke } = await loadPage([ upgrade, { ...current, check_result: 'network' } ]);
		responses.push({ error: 'stale' });
		page.install.click();
		await modals[0].confirm.click();
		assert.match(page.notice.textContent, /version has changed/);
		assert.match(page.values.checkResult.textContent, /network access/);
		page.rollback.click();
		revoke();
		await modals[1].confirm.click();
		assert.equal(calls.length, 3, 'check permissions again at confirmation');
	}

	{
		const pending = deferred();
		const { page, calls, window } = await loadPage([ upgrade, pending.promise ]);
		const refresh = page.refresh.click();
		window.dispatchEvent(new Event('pagehide'));
		pending.resolve({ ...current, busy: true });
		await refresh;
		assert.equal(page.values.installed.textContent, '1.2.2');
		assert.equal(calls.length, 2, 'no follow-up reads after leaving the page');
	}
	console.log('core page confirmation, status, permissions and polling tests passed');
}

main().catch(error => {
	console.error(error);
	process.exitCode = 1;
});
