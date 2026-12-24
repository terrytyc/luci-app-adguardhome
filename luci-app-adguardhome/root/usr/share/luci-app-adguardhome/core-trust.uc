// SPDX-License-Identifier: Apache-2.0
// A firmware build or verified release creates the root-only receipt.
// Never run an unknown executable to discover its version.
'use strict';
import * as fs from 'fs';
const bin = '/usr/libexec/agh-manager/AdGuardHome';
const dir = '/etc/luci-app-adguardhome-core';
const file = dir + '/active';
const run = '/var/run/luci-app-adguardhome-core';
const cache = run + '/identity';
function privatePath(path, kind) {
	let st = fs.lstat(path);
	return st && st.uid === 0 && st.gid === 0 && st.type === kind &&
		(kind === 'directory' ? st.mode === 0700 : (st.mode === 0600 && st.nlink === 1));
}
function identity() {
	let parent = fs.dirname(bin), d = fs.lstat(parent);
	if (d?.type !== 'directory' || d.uid || d.gid || (d.mode & 0022) || fs.realpath(parent) !== parent)
		exit(1);
	let s = fs.lstat(bin);
	if (!s || s.type !== 'file' || s.uid || s.gid || s.mode !== 0755 || s.nlink !== 1 ||
	    !s.size || !privatePath(dir, 'directory') || !privatePath(file, 'file'))
		exit(1);
	let raw = fs.readfile(file, 128);
	let parts = raw && match(raw, /^([a-f0-9]{64}) ([0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9})\n$/);
	if (!parts || length(raw) != fs.lstat(file).size)
		exit(1);
	return { key: sprintf('%J', [ s.dev.major, s.dev.minor, s.inode, s.size,
			s.ctime, s.mtime, raw ]), hash: parts[1], version: parts[2], stable: s.ctime < time() };
}
let before = identity();
let safe = before.stable && privatePath(run, 'directory');
if (!safe || !privatePath(cache, 'file') || fs.readfile(cache, 384) !== before.key) {
	let input = fs.popen('exec sha256sum /usr/libexec/agh-manager/AdGuardHome', 'r');
	if (!input) exit(1);
	let line = input.read(128);
	if (input.close() !== 0 || !line || substr(line, 0, 64) !== before.hash ||
	    identity().key !== before.key)
		exit(1);
	if (safe && (!fs.lstat(cache) || privatePath(cache, 'file')))
		fs.writefile(cache, before.key, 0600);
}
print(before.version, '\n');
