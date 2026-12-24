// SPDX-License-Identifier: Apache-2.0
// Called only during a core switch. Keep volume checks out of the status poll.
'use strict';
import { lstat, lsdir, open, readfile, realpath } from 'fs';
import { statvfs } from 'luci.core';
import { sha256 } from 'digest';

const base = '/etc/luci-app-adguardhome-core';
const bin = '/usr/libexec/agh-manager/AdGuardHome';

// A mount ID is meaningful only on this boot. Across boots require the
// filesystem identity, mount source/root, relative path and both inodes.
function anchor(wd, expected) {
	let w = lstat(wd), d = lstat(wd + '/data'), st = statvfs(wd);
	if (realpath(wd) !== wd || w?.type != 'directory' || d?.type != 'directory' ||
	    !st || w.dev.major != d.dev.major || w.dev.minor != d.dev.minor)
		exit(1);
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
	let sep = index(mount, '-'), boot = trim(readfile('/proc/sys/kernel/random/boot_id', 64) || '');
	if (sep < 6 || !mount[sep + 2] || !boot) exit(1);
	let id = sha256(sprintf('%J', [wd, where, mount[3], mount[sep+1], mount[sep+2],
		st.fsid, w.inode, d.inode]));
	let live = id + ':' + boot + ':' + mount[0];
	if (expected != null) {
		let old = split(expected, ':');
		if (expected !== live && (!st.fsid || length(old) != 3 || old[0] !== id || old[1] == boot))
			exit(1);
	}
	print(live, '\n');
}

// The existing tree validator also excludes hardlinks, symlinks and child
// mounts. Bind the file list and empty directories as well as file contents.
let count = 0, digest = '', bytes = 0, largest = 0;
function scan(path, depth, block) {
	if (depth > 32) exit(1);
	let files = lsdir(path);
	if (files == null) exit(1);
	for (let name in sort(files)) {
		let file = path + '/' + name, s = lstat(file);
		if (++count > 100000 || !s ||
		    (s.type != 'directory' && (s.type != 'file' || s.nlink != 1)))
			exit(1);
		if (block) {
			let size = s.type == 'directory' ? block : ((s.size + block - 1) / block) * block;
			bytes += size;
			largest = max(largest, size);
		}
		else {
			digest = sha256(digest + sprintf('%J', [file, s.type, s.uid, s.gid, s.mode]));
		}
		if (s.type == 'directory') scan(file, depth + 1, block);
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
	let dst = volume(base), work = volume(wd), executable = volume(bin);
	let core = lstat(bin).size;
	scan(source, 0, dst.block);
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
}

switch (ARGV[0]) {
case 'anchor':
	anchor(ARGV[1], ARGV[2]);
	break;
case 'membership':
	scan('data', 0, 0);
	print(sha256(digest), '\n');
	break;
case 'space':
	space(ARGV[1], ARGV[2], ARGV[3] == 'rollback');
	break;
default:
	exit(1);
}
