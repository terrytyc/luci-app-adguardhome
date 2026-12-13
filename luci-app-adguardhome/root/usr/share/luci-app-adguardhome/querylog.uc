// SPDX-License-Identifier: Apache-2.0
// Run as the core account, including in emergencies when /tmp cannot
// accommodate a snapshot, watchdog marker or a second copy of the log.
'use strict';
import { lstat, readfile, popen, unlink } from 'fs';

const FILES = [ 'querylog.json.1', 'querylog.json' ];

function directory(path) {
	if (!match(path, /^\/[A-Za-z0-9_.+@%:,=\/-]+$/))
		return false;
	let prefix = '';
	for (let name in split(substr(path, 1), '/')) {
		if (!name || name == '.' || name == '..')
			return false;
		prefix += '/' + name;
		if (lstat(prefix)?.type != 'directory')
			return false;
	}
	return true;
}

// Only trust the canonical, unambiguous scalar emitted by the core. An
// unrecognized custom path must never redirect cleanup to the default path.
function log_directory(work) {
	let path = work + '/AdGuardHome.yaml', st = lstat(path);
	if (st?.type != 'file' || st.nlink != 1 || st.size > 524288)
		return null;
	let yaml = readfile(path, 524289);
	if (!yaml || length(yaml) != st.size || lstat(path)?.inode != st.inode)
		return null;
	let section = false, seen = false, dir = null;
	for (let line in split(yaml, '\n')) {
		if (match(line, /^\s*(#|$)/))
			continue;
		if (match(line, /^\S/)) {
			section = !!match(line, /^querylog:\s*(#.*)?$/);
			if (section && seen)
				return null;
			seen ||= section;
		}
		else if (section && match(line, /^\s+dir_path:/)) {
			let value = match(line, /^\s+dir_path:\s*("([^"]*)"|'([^']*)'|(\/[^[:space:]]*))\s*(#.*)?$/);
			if (!value || dir != null)
				return null;
			dir = value[2] || value[3] || value[4] || '';
		}
	}
	if (!seen || dir == null)
		return null;
	return dir ? replace(dir, /\/+$/, '') : work + '/data';
}

function space(path) {
	// directory() has already validated every component, including quotes.
	let f = popen("/bin/df -Pk '" + path + "' 2>/dev/null", 'r');
	if (!f)
		return null;
	let row = split(trim(f.read(4096) || ''), '\n');
	if (f.close() != 0 || length(row) != 2)
		return null;
	let fields = match(row[1], /^\S+\s+(\d+)\s+\d+\s+(\d+)\s+\d+%/);
	if (!fields || !int(fields[1]))
		return null;
	// Reserve 5% of the actual filesystem, between 1 and 64 MiB.
	let reserve = int(fields[1]) / 20;
	return int(fields[2]) - (reserve < 1024 ? 1024 : reserve > 65536 ? 65536 : reserve);
}

function memory_headroom() {
	let data = readfile('/proc/meminfo', 8192) || '';
	let total = match(data, /MemTotal:\s+(\d+)/);
	let avail = match(data, /MemAvailable:\s+(\d+)/);
	if (!total || !avail)
		return null;
	let reserve = int(total[1]) / 10;
	return int(avail[1]) - (reserve > 32768 ? 32768 : reserve);
}

function memory_volume(dir) {
	let dev = lstat(dir)?.dev;
	if (!dev)
		return false;
	let id = dev.major + ':' + dev.minor;
	for (let line in split(readfile('/proc/self/mountinfo', 65536) || '', '\n')) {
		if (split(line, ' ')[2] == id)
			return !!match(line, / - (tmpfs|ramfs) /);
	}
	return false;
}

function log_stat(dir, name) {
	let st = lstat(dir + '/' + name);
	if (st && (st.type != 'file' || st.uid != 853 || st.nlink != 1))
		die('Unsafe query log metadata\n');
	return st;
}

function growth(from, dest, first) {
	let bytes = 0;
	if (from) {
		for (let i = first; i < length(FILES); i++) {
			let delta = (log_stat(from, FILES[i])?.size || 0) -
				(log_stat(dest, FILES[i])?.size || 0);
			if (delta > 0)
				bytes += delta;
		}
	}
	return (bytes + 1023) / 1024;
}

function protect(dir, memory, from, fallback) {
	let volume = dir;
	if (!directory(dir)) {
		// A missing destination has no files of its own to unlink. Estimate
		// growth on the backing filesystem, never remove its sibling logs.
		if (!from || lstat(dir) || !directory(fallback))
			return 0;
		volume = fallback;
	}
	if (!from && !lstat(dir + '/' + FILES[0]) && !lstat(dir + '/' + FILES[1]))
		return 0;
	let skip = 0;
	for (let i = 0; i < length(FILES); i++) {
		let disk = space(volume);
		let ram = memory ? memory_headroom() : null;
		if (disk == null)
			die('Unable to check query log filesystem\n');
		if (disk >= growth(from, dir, i) && (ram == null || ram >= 0))
			break;
		// Never refill the volume from RAM in this same pass, even if
		// freeing the rotated copy was sufficient.
		skip = i + 1;
		let name = FILES[i], file = dir + '/' + name;
		if (volume == dir && log_stat(dir, name)) {
			if (!unlink(file))
				die('Unable to remove query log\n');
			warn('Low space: removed ' + file + '\n');
		}
	}
	return skip;
}

// If a hand-edited file is unreadable or ambiguous, do not guess which
// files may be removed. Permit a checkpoint only if even a full copy fits.
function check_unrecognized(work, backing) {
	let source = work + '/data';
	if (!directory(source) || !directory(backing))
		die('Cannot verify query log storage\n');
	let free = space(backing);
	let f = popen("/usr/bin/du -sk '" + source + "' 2>/dev/null", 'r');
	let size = f && match(f.read(4096) || '', /^(\d+)\s/);
	if (!f || f.close() != 0 || !size || free == null || free < int(size[1]))
		die('Cannot safely write back data with an unknown query log directory\n');
}

function main(mode, work, backing) {
	if (!directory(work)) {
		if (mode == 'save')
			die('Invalid query log work directory\n');
		return;
	}
	let path = log_directory(work);
	if (!path || !match(path, /^\/[A-Za-z0-9_.+@%:,=\/-]+$/) ||
	    match(path, /\/(\.{1,2}(\/|$)|\/)/)) {
		if (mode == 'save')
			check_unrecognized(work, backing);
		return;
	}
	let data = work + '/data';
	let internal = path == data || index(path, data + '/') == 0;
	if (mode != 'save' && directory(path) &&
	    (lstat(path + '/' + FILES[0]) || lstat(path + '/' + FILES[1])))
		protect(path, (mode == 'ram' && internal) || memory_volume(path), null);
	if (mode == 'disk' || !internal || !directory(path))
		return;
	let relative = substr(path, length(data));
	let target = backing + relative;
	let skip = protect(target, false, mode == 'save' ? path : null, backing);
	if (skip && mode == 'save')
		print((relative ? substr(relative, 1) : '.') + ' ' + skip + '\n');
}

main(ARGV[0], ARGV[1], ARGV[2]);
