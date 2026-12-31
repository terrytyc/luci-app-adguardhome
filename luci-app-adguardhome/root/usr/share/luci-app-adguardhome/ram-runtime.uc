// SPDX-License-Identifier: Apache-2.0
'use strict';
import { access, lstat, open, opendir, realpath, stat } from 'fs';

const runtime = '/tmp/luci-app-adguardhome-memory';
const work = runtime + '/work';
const ram = work + '/data';

function identity(s) {
	if (s?.type != 'directory')
		return null;
	let major = s.dev.major, minor = s.dev.minor;
	return sprintf('%u:%u', minor % 256 + major % 4096 * 256 +
		(minor - minor % 256) * 4096 + (major - major % 4096) * 4294967296, s.inode);
}

function owned(s, user, mode) {
	return s?.type == 'directory' && s.uid == user && s.gid == 853 &&
		(s.mode & 07777) == mode && s.nlink >= 2;
}

// One fresh mount snapshot per boundary. Never reuse a snapshot across a
// copy, stop or removal. A same-device bind is invisible to stat alone.
function layout(backing) {
	let disk = backing + '/data';
	if (realpath(backing) !== backing || realpath(runtime) !== runtime)
		return false;
	let mounts = open('/proc/self/mountinfo', 'r');
	if (!mounts)
		return false;
	let fs = '', longest = 0, tmpfs = false;
	for (let line; (line = mounts.read('line')); ) {
		let fields = split(line, ' '), path = fields[4];
		let sep = index(fields, '-');
		if (!path || sep < 6 || !fields[sep + 1])
			return false;
		if (path == '/tmp')
			tmpfs = fields[sep + 1] == 'tmpfs';
		if (path == disk || index(path, disk + '/') == 0 ||
		    path == runtime || path == work || index(path, work + '/') == 0)
			return false;
		if ((path == '/' || path == backing || index(backing, path + '/') == 0) &&
		    length(path) >= longest) {
			longest = length(path);
			fs = fields[sep + 1];
		}
	}
	if (mounts.error() || !mounts.close() || !tmpfs || !fs ||
	    match(fs, /^(tmpfs|ramfs|rootfs|devtmpfs|proc|sysfs|cgroup2?)$/))
		return false;

	let parent = lstat(runtime), root = lstat(work), data = lstat(ram);
	if (!owned(parent, 0, 0710) || !owned(root, 853, 0700) || !owned(data, 853, 0700))
		return false;
	let dir = opendir(work), found = false;
	if (!dir)
		return false;
	for (let leaf; (leaf = dir.read()) != null; ) {
		if (leaf == '.' || leaf == '..')
			continue;
		if (leaf != 'data' || found)
			return false;
		found = true;
	}
	if (!found || dir.error() || !dir.close())
		return false;
	let stored = identity(lstat(disk)), active = identity(data);
	return stored !== active && identity(lstat(backing)) === ARGV[2] + ':' + ARGV[3] &&
		stored === ARGV[4] + ':' + ARGV[5] && active === ARGV[6] + ':' + ARGV[7];
}

function same_node(now, before) {
	return now && now.type == before.type && now.inode == before.inode &&
		now.dev.major == before.dev.major && now.dev.minor == before.dev.minor;
}

function opened(handle, before) {
	return handle && same_node(stat('/proc/self/fd/' + handle.fileno()), before);
}

function unchanged(path, before) {
	let now = lstat(path);
	return same_node(now, before) && now.size == before.size &&
		now.mode == before.mode && now.uid == before.uid &&
		now.gid == before.gid && now.nlink == before.nlink &&
		now.ctime == before.ctime && now.mtime == before.mtime;
}

// A workdir itself can be an external volume. Nothing inside it may be
// another mount, including same-device binds. Hash the stream for root
// walks: sha256_file() uses st_size, which is zero for this proc file.
function mount_state(tree, mode, root) {
	let mounts = open('/proc/self/mountinfo', 'r'), stamp = '';
	let device = root.dev.major + ':' + root.dev.minor, overlay = false;
	let hash = mode == 'writable' ? null : require('digest').sha256;
	if (!mounts)
		return null;
	for (let line; (line = mounts.read('line')); ) {
		let fields = split(line, ' '), path = fields[4];
		if (!path || (path == tree && mode != 'official') || index(path, tree + '/') == 0)
			return null;
		if (fields[2] == device && (path == '/' || path == tree || index(tree, path + '/') == 0)) {
			let sep = index(fields, '-');
			overlay = sep >= 6 && fields[sep + 1] == 'overlay';
		}
		stamp = hash ? hash(stamp + line) : true;
	}
	return mounts.error() || !mounts.close() || !stamp ? null : { stamp, overlay };
}

// Pin each directory and inspect one child at a time. Never open a regular
// file as root. Neither chown nor in-place rsync may affect a second name.
function scan(tree, mode, page) {
	let root = lstat(tree), stack = [], writable = mode == 'writable';
	if (root?.type != 'directory' || realpath(tree) !== tree ||
	    (writable && !access(tree, 'rwx')))
		return false;
	let before = mount_state(tree, mode, root), blocks = 0, logical = 0;
	if (!before)
		return false;
	function enter(path, s, filters) {
		if (writable && (s.uid != 853 || s.gid != 853 || (s.mode & 0700) != 0700))
			return false;
		let dir = opendir(path);
		if (!opened(dir, s))
			return false;
		blocks += s.blocks;
		push(stack, { dir, path, s, filters, base: '/proc/self/fd/' + dir.fileno() + '/' });
		return true;
	}
	if (!enter(tree, root, false))
		return false;
	while (length(stack)) {
		let p = stack[length(stack) - 1], name = p.dir.read();
		if (name == null) {
			if (p.dir.error() || !p.dir.close() || !unchanged(p.path, p.s))
				return false;
			pop(stack);
			continue;
		}
		if (name == '.' || name == '..')
			continue;
		let path = p.base + name, s = lstat(path);
		// OverlayFS directories use the overlay device. A regular file can
		// report its layer's device, even after copy-up (xino off/overflow).
		if (!s || ((s.dev.major != root.dev.major || s.dev.minor != root.dev.minor) &&
		           !(before.overlay && s.type == 'file')))
			return false;
		if (s.type == 'directory') {
			if (!enter(path, s, length(stack) == 1 && name == 'filters'))
				return false;
		}
		else if (s.type != 'file' || s.nlink != 1 ||
		         (writable && (s.uid != 853 || s.gid != 853 || (s.mode & 0600) != 0600)))
			return false;
		else if (page && !(p.filters && match(name, /^\.[0-9]+\.txt[0-9]+$/))) {
			blocks += s.blocks;
			logical += ((s.size + page - 1) / page) * (page / 1024);
		}
	}
	let after = mount_state(tree, mode, root);
	if (!after || before.stamp !== after.stamp || before.overlay != after.overlay)
		return false;
	if (page)
		printf('%d\n', max((blocks + 1) / 2, logical));
	return true;
}

// APK handoff only, under uid 853 with both writers stopped. Stream bytes
// instead of trusting a timestamp or constructing an in-memory manifest.
let budget = 100000;
function same(src, dst, depth) {
	if (depth > 24 || --budget < 0)
		return false;
	let x = lstat(src), y = lstat(dst);
	if (!x || !y || x.mode != y.mode || x.type != y.type ||
	    x.uid != 853 || y.uid != 853 || x.gid != 853 || y.gid != 853)
		return false;
	if (x.type == 'directory') {
		let a = opendir(src), b = opendir(dst), count = 0;
		if (!opened(a, x) || !opened(b, y))
			return false;
		let from = '/proc/self/fd/' + a.fileno() + '/', to = '/proc/self/fd/' + b.fileno() + '/';
		for (let name; (name = a.read()) != null; ) {
			if (name == '.' || name == '..')
				continue;
			if (!same(from + name, to + name, depth + 1))
				return false;
			count++;
		}
		for (let name; (name = b.read()) != null; ) {
			// The persistent core-switch generation is deliberately absent in RAM.
			if (!depth && name == '.agh-core-generation')
				continue;
			if (name != '.' && name != '..' && --count < 0)
				return false;
		}
		if (count || a.error() || b.error() || !a.close() || !b.close())
			return false;
	}
	else {
		if (x.type != 'file' || x.nlink != 1 || y.nlink != 1 || x.size != y.size)
			return false;
		let a = open(src, 'r'), b = open(dst, 'r');
		if (!opened(a, x) || !opened(b, y))
			return false;
		for (let left = x.size; left > 0; left -= 65536) {
			let size = min(left, 65536), bytes = a.read(size);
			if (length(bytes) != size || b.read(size) !== bytes)
				return false;
		}
		if (a.read(1) !== '' || b.read(1) !== '' || a.error() || b.error() ||
		    !a.close() || !b.close())
			return false;
	}
	return unchanged(src, x) && unchanged(dst, y);
}

if (ARGV[0] == 'layout' && length(ARGV) == 8)
	exit(layout(ARGV[1]) ? 0 : 1);
if ((ARGV[0] == 'writable' || ARGV[0] == 'official') && length(ARGV) == 2)
	exit(scan(ARGV[1], ARGV[0], 0) ? 0 : 1);
if (ARGV[0] == 'size' && length(ARGV) == 3 && match(ARGV[2], /^(4|8|16|32|64)$/))
	exit(scan(ARGV[1], 'size', +ARGV[2] * 1024) ? 0 : 1);
if (ARGV[0] == 'same' && length(ARGV) == 2)
	exit(same(ram, ARGV[1] + '/data', 0) ? 0 : 1);
exit(2);
