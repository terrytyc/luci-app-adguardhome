// SPDX-License-Identifier: Apache-2.0
'use strict';
import { lstat, open, opendir, realpath, stat } from 'fs';

const runtime = '/tmp/luci-app-adguardhome-memory';
const work = runtime + '/work';
const ram = work + '/data';

function identity(s) {
	if (s?.type != 'directory')
		return null;
	let major = s.dev.major, minor = s.dev.minor;
	return sprintf('%d:%d', minor % 256 + major % 4096 * 256 +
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

// APK handoff only, under uid 853 with both writers stopped. Stream bytes
// instead of trusting a timestamp or constructing an in-memory manifest.
function unchanged(path, before) {
	let now = lstat(path);
	return now && now.type == before.type && now.inode == before.inode &&
		now.dev.major == before.dev.major && now.dev.minor == before.dev.minor &&
		now.size == before.size && now.ctime == before.ctime && now.mtime == before.mtime;
}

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
		if (!a || !b)
			return false;
		for (let name; (name = a.read()) != null; ) {
			if (name == '.' || name == '..')
				continue;
			if (!same(src + '/' + name, dst + '/' + name, depth + 1))
				return false;
			count++;
		}
		for (let name; (name = b.read()) != null; ) {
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
		if (!a || !b || stat('/proc/self/fd/' + a.fileno())?.inode != x.inode ||
		    stat('/proc/self/fd/' + b.fileno())?.inode != y.inode)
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
if (ARGV[0] == 'same' && length(ARGV) == 2)
	exit(same(ram, ARGV[1] + '/data', 0) ? 0 : 1);
exit(2);
