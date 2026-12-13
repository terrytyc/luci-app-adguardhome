// SPDX-License-Identifier: Apache-2.0
// Run as the core account, including in emergencies when /tmp cannot
// accommodate a snapshot, watchdog marker or a second copy of the log.
'use strict';
import { lstat, readfile, popen, stdin, unlink } from 'fs';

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

// In-place rsync cannot count on smaller files being transferred first.
// Round up new allocations and do not credit unallocated sparse blocks.
function file_growth(src, dst, block) {
	if (!src)
		return 0;
	if (src.type == 'directory')
		return dst ? 0 : block;
	let size = ((src.size + block - 1) / block) * block;
	let used = dst ? ((dst.size + block - 1) / block) * block : 0;
	if (dst && dst.blocks * 512 < used)
		used = dst.blocks * 512;
	return size > used ? size - used : 0;
}

function growth(from, dest, first, block) {
	let bytes = 0;
	if (from) {
		for (let i = first; i < length(FILES); i++)
			bytes += file_growth(log_stat(from, FILES[i]), log_stat(dest, FILES[i]), block);
	}
	return (bytes + 1023) / 1024;
}

// Consume the existing walk's NUL stream. Only the managed log pair is
// accounted for separately. A slash cannot be a relative filename.
function plan(source, backing, key, block) {
	let bytes = 0, name, conflict = false;
	let prefix = key == '.' ? '' : key + '/';
	while ((name = stdin.read('\u0000')) != null) {
		if (substr(name, -1) != '\u0000')
			die('Incomplete RAM file list\n');
		name = substr(name, 0, length(name) - 1);
		if (name == '/') {
			conflict = true;
			continue;
		}
		if (conflict || name == prefix + FILES[0] || name == prefix + FILES[1])
			continue;
		let src = lstat(source + '/' + name);
		let dst = lstat(backing + '/' + name);
		if (!src || (src.type != 'file' && src.type != 'directory') ||
		    (dst && dst.type != src.type))
			die('RAM data changed during write-back preflight\n');
		bytes += file_growth(src, dst, block);
	}
	print(conflict ? 'conflict' : ((bytes + 1023) / 1024) + ' ' + key, '\n');
}

function require_space(volume, required) {
	let free = space(volume);
	if (free == null)
		die('Unable to check RAM write-back filesystem\n');
	if (free < required) {
		warn('Insufficient space for RAM write-back: need ' + required +
			' KiB growth, ' + free + ' KiB available after reserve\n');
		exit(1);
	}
}

function protect(dir, memory, from, fallback, required, block) {
	let volume = dir;
	if (!directory(dir)) {
		// A missing destination has no files of its own to unlink. Estimate
		// growth on the backing filesystem, never remove its sibling logs.
		if (!from)
			return 0;
		if (lstat(dir) || !directory(fallback))
			die('Unsafe query log destination\n');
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
		if (disk >= required + growth(from, dir, i, block) && (ram == null || ram >= 0))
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
	if (from && skip == length(FILES))
		require_space(volume, required);
	return skip;
}

function main(mode, work, backing, arg) {
	let saving = mode == 'save' || mode == 'plan';
	if (!directory(work) || (saving && !directory(backing))) {
		if (saving)
			die('Invalid RAM write-back directory\n');
		return;
	}
	let path = log_directory(work);
	let data = work + '/data';
	let internal = path && (path == data || index(path, data + '/') == 0) && directory(path);
	// For ambiguous or external log paths, budget every file under data
	// as ordinary growth and never guess which files could be deleted.
	let key = internal ? (path == data ? '.' : substr(path, length(data) + 1)) : '/';
	let block = saving ? lstat(backing)?.blksize : 0;
	if (saving && !(block > 0))
		die('Unable to determine write-back block size\n');
	if (mode == 'plan') {
		plan(arg, backing, key, block);
		return;
	}
	let required = 0;
	if (mode == 'save') {
		let fields = match(arg || '', /^(\d+) (.+)$/);
		if (!fields || fields[2] != key)
			die('Missing RAM preflight or changed query log directory\n');
		required = int(fields[1]);
		if (!internal) {
			require_space(backing, required);
			return;
		}
	}
	else if (path && directory(path) &&
	         (lstat(path + '/' + FILES[0]) || lstat(path + '/' + FILES[1])))
		protect(path, (mode == 'ram' && internal) || memory_volume(path), null, null, 0, 0);
	if (mode == 'disk' || !internal)
		return;
	let target = backing + substr(path, length(data));
	let skip = protect(target, false, saving ? path : null, backing, required, block);
	if (skip && saving)
		print(key + ' ' + skip + '\n');
}

main(ARGV[0], ARGV[1], ARGV[2], ARGV[3]);
