// SPDX-License-Identifier: Apache-2.0
import * as uloop from 'uloop';
import { readfile, writefile, lsdir, unlink } from 'fs';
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
let submissions = 0;
function wait(submit, method, handoff) {
	check(submit.accepted, sprintf('Submission failed: %J', submit));
	submissions++;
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
check(settings.passwall_sync === true, 'Missing sync preference should default to on');
let descriptors = length(lsdir('/proc/self/fd'));
function read_batch(stall, large) {
	let replies = 0;
	let watchdog = uloop.timer(4500, function() { die('Deferred log read did not complete'); });
	function submit(lines) {
		let handle = methods.get_log.call({
			args: { source: 'both', lines },
			defer: () => true,
			reply: function(data) {
				if (large) {
					for (let source in ['core', 'plugin']) {
						let part = data[source];
						let tag = source == 'core' ? 'AdGuardHome[1]:' : 'AdGuardHome:';
						let suffix = source == 'core' ? '核心' : '插件';
						let last = sprintf('%s %03d %01000d %s', tag, 501 - lines, 1, suffix);
						if (part?.lines != lines || index(part.log, `${tag} 500 `) != 0 ||
						    substr(part.log, length(part.log) - length(last)) != last ||
						    length(part.log) != (length(last) + 1) * lines - 1)
							return;
					}
					replies++;
				}
				else if (stall ? !!data.error :
				    data?.plugin?.log == 'AdGuardHome: plugin' && data?.core?.log == 'AdGuardHome[1]: core')
					replies++;
				if (replies == 16) uloop.end();
			},
		});
		check(handle === true, 'Deferred reader was not accepted');
	}
	for (let i = 0; i < 16; i++)
		submit(large ? [100, 300, 500][i % 3] : 100);
	uloop.run();
	watchdog.cancel();
	check(replies == 16, 'Incorrect or missing batched log result');
	// Dispatch the process exit and its uloop pipe cleanup before measuring.
	let drain = uloop.timer(50, () => uloop.end());
	uloop.run();
	check(length(lsdir('/proc/self/fd')) == descriptors, 'Read batch leaked descriptors');
}
writefile('/tmp/large', '1');
read_batch(false, true);
unlink('/tmp/large');
writefile('/tmp/stall', '1');
read_batch(true);
unlink('/tmp/stall');
for (let pid in split(trim(readfile('/tmp/stalled')), ' ')) {
	let status = readfile(`/proc/${pid}/stat`);
	check(!status || split(status, ' ')[2] == 'Z', 'Timed out reader left a live child');
}
read_batch(false);
let counts = split(trim(readfile('/tmp/readers')), '\n');
check(length(counts) == 3, 'Coalesced log requests spawned redundant readers');
// One rpcd stand-in, one uloop worker, one session leader, one watchdog, one reader.
for (let count in counts)
	check(int(count) <= 5, `Unexpected live process count during the read: ${count}`);
printf('RPC_LOG_BATCH_OK requests=48 readers=3 processes=%s timeout=recovered\n', join(',', counts));
let previous = null;
for (let mode in ['success', 'failure', 'capacity', 'readonly', 'resumed', 'success', 'exit', 'success', 'handoff']) {
	writefile('/tmp/worker-mode', mode);
	let submit = call('set_settings', settings);
	if (mode == 'handoff') {
		let reused = call('set_settings', settings);
		check(reused.reused && reused.token == submit.token, 'Ordinary Apply did not reuse its active job');
		settings.verbose = !settings.verbose;
		check(call('set_settings', settings).error == 'A settings update is in progress. Try again shortly.',
			'A different settings request misidentified the active writer');
		settings.verbose = !settings.verbose;
		settings.force_restart = true;
		check(index(call('set_settings', settings).error || '', 'already in progress') >= 0,
			'Forced Apply must report a matching live worker as busy');
		settings.force_restart = false;
		writefile('/tmp/release-pending', '1');
	}
	let result = wait(submit, 'get_settings_update', mode == 'handoff');
	check(readfile('/tmp/worker-force') == '0\n', 'Ordinary Apply did not send the default zero flag');
	check(readfile('/tmp/worker-sync') == '1\n', 'Ordinary Apply did not preserve sync');
	check(result.ok == (mode == 'success' || mode == 'handoff'), `${mode}: incorrect result`);
	check(!!result.indeterminate == (mode == 'exit'), `${mode}: incorrect recovery`);
	if (mode == 'capacity')
		check(index(result.error, 'inodes') >= 0, 'Lost RAM capacity failure');
	if (mode == 'readonly')
		check(index(result.error, 'read-only') >= 0, 'Lost read-only storage failure');
	if (mode == 'resumed')
		check(index(result.error, 'restored') >= 0, 'Lost confirmed RAM recovery');
	check(sprintf('%J', call('get_settings_update', { token: submit.token })) == sprintf('%J', result),
		'The current completed result must remain readable');
	if (previous) check(call('get_settings_update', { token: previous }).state == 'done',
		'A second submission hid the previous terminal result');
	if (previous) reject_other_methods(previous, 'get_settings_update');
	check(length(lsdir(JOBS)) <= 10, 'Too many archived results');
	check(length(lsdir('/proc/self/fd')) == descriptors, `${mode}: leaked descriptor`);
	previous = submit.token;
}

// Model a writer that left a matching pending record without holding the lock.
for (let force in [false, true]) {
	settings.force_restart = force;
	writefile(`${JOBS}/${previous}`, `pending:${settings.revision}:${settings.revision}:settings\n`);
	let recovered = call('set_settings', settings);
	check(force ? recovered.error == 'A previous operation was interrupted. Reload the page before trying again.'
		: recovered.reused && recovered.token == previous,
		'Matching orphan must report interruption on Force Apply and retain the token on ordinary Apply');
	check(call('get_settings_update', { token: previous }).indeterminate,
		'The interrupted result must remain readable by its original caller');
}

writefile('/tmp/worker-mode', 'success');
settings.force_restart = true;
settings.passwall_sync = false;
check(wait(call('set_settings', settings), 'get_settings_update').ok, 'Forced settings submission failed');
check(readfile('/tmp/worker-force') == '1\n', 'Forced Apply did not reach the worker');
check(readfile('/tmp/worker-sync') == '0\n', 'Forced Apply lost the disabled preference');
settings.passwall_sync = true;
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
settings.force_restart = false;
check(call('set_settings', settings).error == 'The plugin is busy. Try again shortly.',
	'The lock handoff must not identify a completed job as active');
check(wait(edit, 'get_yaml_update').ok, 'Direct YAML update failed');
check(length(filter(lsdir('/mnt/adguardhome'), (name) => index(name, '.luci-') >= 0)) == 0,
	'YAML callback left its staging file');
check(length(lsdir('/proc/self/fd')) == descriptors, 'YAML callback leaked a descriptor');
// A child may exit between publishing a result and rpcd dispatching its
// callback. Only a terminal record for this exact operation is conclusive.
yaml = call('get_yaml');
for (let mode in ['mismatch', 'mismatch-full', 'missing', 'truncated', 'normalized', 'success']) {
	writefile('/tmp/worker-mode', mode);
	let submit = call('set_yaml', { content: `${yaml.content}# retry\n`, sha256: yaml.sha256 });
	check(submit.accepted, `${mode}: a previous invalid record blocked the next write`);
	sleep(50);
	let handoff = call('get_yaml_update', { token: submit.token });
	check(handoff.state == 'running' || handoff.state == 'pending',
		`${mode}: unvalidated record exposed in handoff`);
	let result = wait(submit, 'get_yaml_update');
	let valid = mode == 'normalized' || mode == 'success';
	check(result.ok == valid && !!result.indeterminate == !valid,
		`${mode}: incorrect YAML terminal result`);
	if (mode == 'mismatch-full') {
		let used = int(readfile('/tmp/inodes-used'));
		check(used > 0 && used < 64, 'Private tmpfs never reached its inode limit');
		for (let i = 0; i < used; i++)
			unlink(`/var/run/fill${i}`);
		check(call('get_yaml_update', { token: submit.token }).indeterminate,
			'Stale success became visible after releasing space');
	}
	check(length(filter(lsdir('/mnt/adguardhome'), (name) => index(name, '.luci-') >= 0)) == 0,
		`${mode}: YAML callback left its staging file`);
	check(length(lsdir('/proc/self/fd')) == descriptors, `${mode}: callback leaked a descriptor`);
}
let uci = cursor();
uci.set('adguardhome', 'config', 'config_file', '/tmp/untrusted');
uci.commit('adguardhome');
uci.unload('adguardhome');
check(!!call('set_yaml', { content: yaml.content, sha256: yaml.sha256, verified_path: yaml.path }).error,
	'The public YAML method bypassed configured-path validation');
printf('RPC_LIFECYCLE_OK tasks=%d force=validated handoff=running records=bounded recovery=verified descriptors=stable\n', submissions);
