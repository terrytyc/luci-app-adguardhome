// SPDX-License-Identifier: Apache-2.0
import * as uloop from 'uloop';
import { readfile, writefile, lsdir } from 'fs';
import { cursor } from 'uci';

let methods = loadfile('/tmp/rpc.uc', { raw_mode: true })()['luci.adguardhome'];
const JOBS = '/var/run/luci-app-adguardhome-yaml';
function check(value, message) { if (!value) die(message); }
function call(name, args) { return methods[name].call({ args: args || {} }); }
function reject_other_methods(token, method) {
	for (let other in [ 'get_yaml_update', 'get_settings_update', 'get_memory_writeback' ]) {
		if (other == method)
			continue;
		let wrong = call(other, { token });
		check(!!wrong.error && !wrong.state && !wrong.ok,
			`${other} accepted a token for ${method}`);
	}
}
function wait(submit, method, handoff) {
	check(submit.accepted, sprintf('Submission failed: %J', submit));
	reject_other_methods(submit.token, method);
	let released = false;
	for (let i = 0; i < 500; i++) {
		let timer = uloop.timer(10, function() { uloop.end(); });
		uloop.run();
		let result = call(method, { token: submit.token });
		if (handoff && !released && index(readfile(`${JOBS}/${submit.token}`), 'success:') == 0) {
			check(call(method, { token: submit.token }).state == 'running',
				'Published success escaped the worker lock');
			writefile('/tmp/release-worker', '1');
			released = true;
		}
		if (result.state == 'done') {
			reject_other_methods(submit.token, method);
			check(!handoff || released, 'The worker lock handoff was not exercised');
			return result;
		}
		check(!result.error, sprintf('Polling failed: %J', result));
	}
	die('Native RPC task did not complete');
}

uloop.init();
let settings = call('get_settings');
let descriptors = length(lsdir('/proc/self/fd'));
let previous = null;
for (let mode in ['success', 'failure', 'success', 'exit', 'success', 'handoff']) {
	writefile('/tmp/worker-mode', mode);
	let submit = call('set_settings', settings);
	if (mode == 'handoff') {
		let reused = call('set_settings', settings);
		check(reused.reused && reused.token == submit.token, 'Ordinary Apply did not reuse its active job');
		settings.force_restart = true;
		check(!!call('set_settings', settings).error, 'Forced Apply reused an ordinary active job');
		settings.force_restart = false;
		writefile('/tmp/release-pending', '1');
	}
	let result = wait(submit, 'get_settings_update', mode == 'handoff');
	check(readfile('/tmp/worker-force') == '0\n', 'Ordinary Apply did not send the default zero flag');
	check(result.ok == (mode == 'success' || mode == 'handoff'), `${mode}: incorrect result`);
	check(!!result.indeterminate == (mode == 'exit'), `${mode}: incorrect recovery`);
	check(sprintf('%J', call('get_settings_update', { token: submit.token })) == sprintf('%J', result),
		'The current completed result must remain readable');
	if (previous) check(call('get_settings_update', { token: previous }).state == 'done',
		'A second submission hid the previous terminal result');
	if (previous) reject_other_methods(previous, 'get_settings_update');
	check(length(lsdir(JOBS)) <= 10, 'Too many archived results');
	check(length(lsdir('/proc/self/fd')) == descriptors, `${mode}: leaked descriptor`);
	previous = submit.token;
}

writefile('/tmp/worker-mode', 'success');
settings.force_restart = true;
check(wait(call('set_settings', settings), 'get_settings_update').ok, 'Forced settings submission failed');
check(readfile('/tmp/worker-force') == '1\n', 'Forced Apply did not reach the worker');
for (let flag in [null, 0, 1, '1', 'true', [], {}]) {
	settings.force_restart = flag;
	check(!!call('set_settings', settings).error, 'Nonboolean force flag was accepted');
}
check(length(lsdir('/proc/self/fd')) == descriptors, 'Forced settings submission leaked a descriptor');

// Exercise the second native callback and its held read-only YAML descriptor.
writefile('/tmp/worker-mode', 'success');
let credentials = call('get_credentials');
check(wait(call('set_credentials', { username: 'admin2', password_hash: '', sha256: credentials.sha256 }),
	'get_yaml_update').ok, 'Credential update failed');
check(call('get_credentials').username == 'admin2', 'Credential update did not reach YAML');
let yaml = call('get_yaml');
let edit = call('set_yaml', { content: `${yaml.content}# test\n`, sha256: yaml.sha256 });
check(edit.accepted, 'Direct YAML update rejected');
// Delay the uloop callback beyond publication and child exit. Polling
// cannot report completion until the parent has cleaned up the stage.
let published = false;
for (let attempt = 0; attempt < 300; attempt++) {
	if (index(readfile(`${JOBS}/${edit.token}`), 'success:') == 0) {
		published = true;
		break;
	}
	sleep(10);
}
check(published, 'YAML worker did not publish');
sleep(50);
check(call('get_yaml_update', { token: edit.token }).state == 'running',
	'YAML status finished before stage cleanup');
check(wait(edit, 'get_yaml_update').ok, 'Direct YAML update failed');
check(length(filter(lsdir('/mnt/adguardhome'), (name) => index(name, '.luci-') >= 0)) == 0,
	'YAML callback left its staging file');
check(length(lsdir('/proc/self/fd')) == descriptors, 'YAML callback leaked a descriptor');
let uci = cursor();
uci.set('adguardhome', 'config', 'config_file', '/tmp/untrusted');
uci.commit('adguardhome');
uci.unload('adguardhome');
check(!!call('set_yaml', { content: yaml.content, sha256: yaml.sha256, verified_path: yaml.path }).error,
	'The public YAML method bypassed configured-path validation');
printf('RPC_LIFECYCLE_OK tasks=9 force=validated handoff=running records=bounded descriptors=stable\n');
