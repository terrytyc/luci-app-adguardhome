// SPDX-License-Identifier: Apache-2.0
// Called only during a core switch. Keep volume checks out of the status poll.
'use strict';
import { chown, lstat, lsdir, open, readfile, realpath, rename, unlink } from 'fs';
import { statvfs } from 'luci.core';
import { sha256 } from 'digest';

const base = '/etc/luci-app-adguardhome-core';
const bindir = '/usr/libexec/agh-manager';

// An unlinked directory's inode can be reassigned immediately. Create a
// generation only when starting a new switch, never when validating a copy
// or replaying a journal. RAM transfers exclude this disk-local identity.
function generation(wd, create) {
	let marker = wd + '/data/.agh-core-generation', s = lstat(marker);
	if (!s && create) {
		let id = readfile('/proc/sys/kernel/random/uuid', 40);
		if (!id || length(id) != 37) exit(1);
		let tmp = wd + '/data/.agh-new-' + trim(id);
		let out = open(tmp, 'wx', 0600);
		if (!out) exit(1);
		if (out.write(id) != length(id) || !out.close() ||
		    !chown(tmp, 853, 853) || lstat(marker) || !rename(tmp, marker)) {
			unlink(tmp);
			exit(1);
		}
		s = lstat(marker);
	}
	if (s?.type != 'file' || s.nlink != 1 || s.size != 37 || s.uid != 853 ||
	    s.gid != 853 || (s.mode & 0777) != 0600) exit(1);
	let id = readfile(marker, 40);
	if (!id || !match(id, /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\n$/)) exit(1);
	return { id, inode: s.inode };
}

function work_mount(wd) {
	let table = open('/proc/self/mountinfo', 'r'), mount, where = '';
	if (!table) exit(1);
	for (let line; (line = table.read('line')); ) {
		let fields = split(line, ' '), path = fields[4];
		if (!path || index(path, wd + '/') == 0) exit(1);
		if ((path == '/' || path == wd || index(wd, path + '/') == 0) &&
		    length(path) >= length(where)) {
			where = path;
			mount = fields;
		}
	}
	if (table.error() || !table.close() || !mount) exit(1);
	let sep = index(mount, '-');
	if (sep < 6 || !mount[sep + 2]) exit(1);
	return { id: mount[0], where, root: mount[3], fs: mount[sep+1], source: mount[sep+2] };
}

// OverlayFS can number directories in lookup order on each mount. Bind
// those numbers to this boot only and use the persistent marker's inode
// and UUID across boots. A legacy three-field receipt stays strict.
function anchor(wd, expected) {
	let w = lstat(wd), d = lstat(wd + '/data'), st = statvfs(wd);
	if (realpath(wd) !== wd || w?.type != 'directory' || d?.type != 'directory' ||
	    !st || w.dev.major != d.dev.major || w.dev.minor != d.dev.minor)
		exit(1);
	let mount = work_mount(wd), boot = trim(readfile('/proc/sys/kernel/random/boot_id', 64) || '');
	if (!boot) exit(1);
	let gen = generation(wd, expected == null), old = expected == null ? null : split(expected, ':');
	let disk = [wd, mount.where, mount.root, mount.fs, mount.source, st.fsid];
	let session = [boot, mount.id];
	if (mount.fs == 'overlay' && (!old || length(old) != 3)) {
		push(disk, gen.inode, gen.id);
		push(session, w.inode, d.inode);
	}
	else
		push(disk, w.inode, d.inode, gen.id);
	let id = sha256(sprintf('%J', disk)), live = id + ':' + join(':', session);
	if (old && expected !== live && (!st.fsid || length(old) != length(session) + 1 ||
	    old[0] !== id || old[1] == boot))
		exit(1);
	print(live, '\n');
}

// The existing tree validator also excludes hardlinks, symlinks and child
// mounts. Bind the file list and empty directories as well as file contents.
let count = 0, digest = '', bytes = 0, largest = 0;
let growth = 0, created = 0, temporary = 0;
function allocation(s, block) {
	return s.type == 'directory' ? block : ((s.size + block - 1) / block) * block;
}
function scan(path, depth, block, backing, work) {
	if (depth > 32) exit(1);
	let files = lsdir(path);
	if (files == null) exit(1);
	for (let name in sort(files)) {
		let file = path + '/' + name, s = lstat(file);
		if (++count > 100000 || !s ||
		    (s.type != 'directory' && (s.type != 'file' || s.nlink != 1)))
			exit(1);
		if (block) {
			let size = allocation(s, block);
			bytes += size;
			largest = max(largest, size);
			if (work) {
				let old = lstat(backing + '/' + name);
				if (old && old.type != s.type) exit(1);
				let disk = allocation(s, work.block);
				// A replaced lower file frees no upper blocks or inodes.
				let reuse = old && !(work.overlay && s.type == 'file');
				let credit = reuse ? min(disk, allocation(old, work.block), old.blocks * 512) : 0;
				growth += disk - credit;
				if (!reuse) created++;
				else if (s.type == 'file') temporary = max(temporary, credit);
			}
		}
		else if (ARGV[0] == 'files') {
			if (s.type == 'file') print(file, '\0');
		}
		else {
			digest = sha256(digest + sprintf('%J', [file, s.type, s.uid, s.gid, s.mode]));
		}
		if (s.type == 'directory') scan(file, depth + 1, block, work ? backing + '/' + name : null, work);
	}
	// A stopped checkpoint leaves independent disk files intact. They
	// still occupy space in the persistent snapshot after write-back.
	if (work && lstat(backing)) {
		let extra = lsdir(backing);
		if (extra == null) exit(1);
		for (let name in extra) {
			if (lstat(path + '/' + name)) continue;
			let file = backing + '/' + name, s = lstat(file);
			if (++count > 100000 || !s || (s.type != 'directory' && s.type != 'file')) exit(1);
			bytes += allocation(s, block);
			if (s.type == 'directory') scan(file, depth + 1, block);
		}
	}
}

// Aggregate reservations when snapshot, workdir and executable share a disk.
// Charge holes at their logical size even though the copy preserves them.
let volumes = {};
function volume(path) {
	let s = lstat(path), v = statvfs(path);
	if (!s || !v || !v.blocks || !v.frsize || (v.flag & 1) || v.bavail > v.blocks)
		exit(1);
	let key = s.dev.major + ':' + s.dev.minor;
	if (!volumes[key]) volumes[key] = {
		block: v.frsize, free: v.bavail * v.frsize,
		inodes: v.files && v.favail <= v.files ? v.favail : null
	};
	return volumes[key];
}
function reserve(v, size, files) {
	v.free -= size;
	if (v.free < 0) exit(1);
	if (v.inodes != null) {
		v.inodes -= files;
		if (v.inodes < 0) exit(1);
	}
}
function space(source, wd, rollback) {
	// The replacement is staged beside the core. Its directory identifies
	// the writable volume even if OverlayFS reports a layer device for files.
	let dst = volume(base), work = volume(wd), executable = volume(bindir);
	let core = lstat(bindir + '/AdGuardHome').size;
	let backing = wd + '/data';
	if (source != backing)
		work.overlay = work_mount(wd).fs == 'overlay';
	scan(source, 0, dst.block, backing, source != backing ? work : null);
	// The checkpoint completes before capture. Its net growth survives
	// across all following phases but its temporary file does not.
	// OverlayFS charges each file in full, with no separate overlap. Hold
	// that estimate until all mandatory reservations on this volume are in.
	if (!work.overlay) {
		reserve(work, growth, created);
		if (work.free < temporary || (work.inodes != null && work.inodes < 1)) exit(1);
	}
	reserve(dst, bytes + core + 8192 * 1024 + count * 128, count + 18);
	reserve(executable, core, 1);
	// On rollback the restored generation may be larger and on another disk.
	if (rollback) {
		count = bytes = largest = 0;
		scan(base + '/previous/data', 0, work.block);
		reserve(work, bytes, count);
		reserve(executable, max(0, lstat(base + '/previous/core').size - core), 0);
	}
	reserve(work, max(largest, 524288) + 65536, 2);
	if (work.overlay) {
		let need = growth - work.free, entries = work.inodes == null ? 0 : created - work.inodes;
		// Only compare on a shortfall, once, as the unprivileged writer.
		if ((need > 0 || entries > 0) &&
		    system(['/sbin/start-stop-daemon', '-S', '-c', '853:853', '-n', 'AGHCoreBudget',
			'-x', '/usr/bin/ucode', '--', '/usr/share/luci-app-adguardhome/querylog.uc',
			'checkpoint', source, backing, '' + work.block, '' + need, '' + entries], 120000) !== 0)
			exit(1);
	}
}

switch (ARGV[0]) {
case 'anchor':
	anchor(ARGV[1], ARGV[2]);
	break;
case 'membership':
	scan('data', 0, 0);
	print(sha256(digest), '\n');
	break;
case 'files':
	scan('data', 0, 0);
	break;
case 'space':
	space(ARGV[1], ARGV[2], ARGV[3] == 'rollback');
	break;
default:
	exit(1);
}
