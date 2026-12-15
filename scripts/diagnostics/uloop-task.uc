// SPDX-License-Identifier: Apache-2.0
// Run as a standalone ucode process on a test device. No rpcd imports or
// configuration access. At most one outstanding operation and one timer.
'use strict';

import * as uloop from 'uloop';
import { readfile, glob } from 'fs';

const mode = ARGV[0];
const limit = int(ARGV[1] || '1000');
const delay = int(ARGV[2] || '50');
if (!(mode in { timer: true, task: true }) || !(limit >= 100 && limit <= 10000) ||
    !(delay >= 1 && delay <= 1000))
	die('Usage: ucode uloop-task.uc timer|task [100..10000] [1..1000 ms]\n');

let completed = 0, timer, worker;

function sample() {
	gc('collect');
	let status = readfile('/proc/self/status');
	let rss = match(status, /VmRSS:\s+(\d+)/);
	let data = match(status, /VmData:\s+(\d+)/);
	if (!data || !rss)
		die('Missing /proc memory counters\n');
	printf('%s completed=%d VmData_KiB=%d VmRSS_KiB=%d fds=%d\n',
		mode, completed, int(data[1]), int(rss[1]), length(glob('/proc/self/fd/*')));
}

function done(reply) {
	if (reply !== true)
		die('Unexpected task reply\n');
	completed++;
	timer.set(delay);
}

function step() {
	if (completed % 250 == 0 || completed == limit)
		sample();
	if (completed == limit) {
		timer.cancel();
		uloop.end();
		return;
	}
	if (mode == 'timer')
		return done(true);
	// Register both callbacks, including the unused input handler for
	// older runtimes whose task cleanup otherwise leaves an open pipe.
	worker = uloop.task(() => true, done, () => null);
	if (!worker)
		die('Unable to create test worker\n');
}

uloop.init();
timer = uloop.timer(delay, step);
if (!timer)
	die('Unable to create test timer\n');
uloop.run();
