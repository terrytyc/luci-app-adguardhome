// SPDX-License-Identifier: Apache-2.0
// Run by core-release.sh in a fresh private directory.
'use strict';
import * as fs from 'fs';

const repo = 'AdguardTeam/AdGuardHome';
const archive = 'AdGuardHome_linux_amd64.tar.gz';
const key = '/usr/share/luci-app-adguardhome/adguardhome-release.asc';
// https://github.com/AdguardTeam/AdGuardHome/wiki/Verify-Releases
const fingerprint = '28645AC9776EC4C00BCE2AFC0FE641E7235E2EC6';
const limit = 96 * 1024 * 1024;

function require_valid(ok) {
	if (!ok)
		die('signature');
}

function space(bytes) {
	let df = fs.popen('df -Pk .', 'r');
	let fields = split(trim(split(df.read('all'), '\n')[1] || ''), /\s+/);
	if (df.close() !== 0 || !match(fields[3] || '', /^[0-9]+$/) ||
	    +fields[3] * 1024 < bytes + 4 * 1024 * 1024)
		die('space');
}

// The initial URL is always constructed locally. Follow only GitHub's single
// HTTPS release-asset redirect. Do not expose signed CDN URLs in diagnostics.
function fetch(url, file, size, seconds, asset) {
	for (let i = 0; i < 2; i++) {
		// The initial GitHub response is normally just the redirect.
		let timeout = asset && !i ? min(seconds, 20) : seconds;
		let rc = system(['/bin/sh', '-c', 'exec /usr/bin/curl "$@" >http', 'curl',
			'-q', '-fs', '--proto', '=https', '--connect-timeout', '10',
			'--max-time', '' + timeout, '--max-filesize', '' + size,
			'--write-out', '%{http_code} %{redirect_url}', '--output', file,
			'--', url], (timeout + 2) * 1000);
		if (rc === 23)
			die('space');
		if (rc === 63)
			die('signature');
		if (rc !== 0)
			die('network');
		let status = fs.readfile('http', 8192);
		if (status === '200 ')
			return;
		if (!asset || i || !match(status, /^30[1278] https:\/\/release-assets\.githubusercontent\.com\/github-production-release-asset\/[!-~]+$/))
			die('network');
		url = substr(status, 4);
	}
}

function asset(release, name, max_size) {
	let files = filter(release.assets, item => item?.name === name);
	let item = files[0];
	let url = 'https://github.com/' + repo + '/releases/download/' + release.tag_name + '/' + name;
	require_valid(length(files) === 1 && item.state === 'uploaded' &&
		item.browser_download_url === url && type(item.size) === 'int' &&
		item.size > 0 && item.size <= max_size && type(item.digest) === 'string' &&
		length(item.digest) === 71 && match(item.digest, /^sha256:[0-9a-f]{64}$/));
	return { name, url, size: item.size, sha: substr(item.digest, 7) };
}

function download(item, seconds) {
	space(item.size);
	fetch(item.url, item.name, item.size, seconds, true);
	let line = item.sha + '  ' + item.name + '\n';
	require_valid(fs.lstat(item.name)?.size === item.size &&
		fs.writefile('digest', line) === length(line) &&
		system('exec sha256sum -c digest >/dev/null 2>&1', 30000) === 0);
}

function octal(field) {
	require_valid(match(field, /^[0-7]+$/));
	return int(field, 8);
}

// Parse the plain tar records directly. A tar extractor would interpret paths,
// links and extension records before we could check the contents. Keep memory
// bounded to one chunk, including on deliberately oversized gzip streams.
function extract() {
	let stream = fs.popen('zcat ' + archive + ' 2>/dev/null', 'r');
	let seen = {}, extra = 0, zeros = 0;
	for (;;) {
		let h = stream.read(512);
		if (!length(h))
			break;
		require_valid(length(h) === 512);
		if (!length(rtrim(h, '\0'))) {
			require_valid(++zeros <= 128);
			continue;
		}
		let sum = 8 * 32;
		for (let i = 0; i < 512; i++)
			if (i < 148 || i >= 156)
				sum += ord(h, i);
		require_valid(!zeros && sum === octal(rtrim(substr(h, 148, 8), '\0 ')) &&
			substr(h, 257, 5) === 'ustar' && !length(rtrim(substr(h, 345), '\0')));

		let path = replace(rtrim(substr(h, 0, 100), '\0'), /^\.\//, '');
		let size = octal(rtrim(substr(h, 124, 12), '\0 '));
		let kind = substr(h, 156, 1);
		require_valid(!seen[path]);
		seen[path] = true;
		if (path === 'AdGuardHome/') {
			require_valid(kind === '5' && !size);
			continue;
		}

		let name = substr(path, length('AdGuardHome/'));
		require_valid((kind === '0' || kind === '\0') && size > 0 && path === 'AdGuardHome/' + name &&
			index(['AdGuardHome', 'AdGuardHome.sig', 'LICENSE.txt', 'README.md', 'CHANGELOG.md'], name) >= 0);
		let keep = name === 'AdGuardHome' || name === 'AdGuardHome.sig';
		if (keep) {
			require_valid(size <= (name === 'AdGuardHome' ? limit : 65536));
			space(size);
		} else {
			extra += size;
			require_valid(extra <= 2 * 1024 * 1024);
		}
		let out = keep ? fs.open(name, 'w') : null;
		if (keep && !out)
			die('space');
		for (let left = size; left > 0;) {
			let n = min(left, 65536), data = stream.read(n);
			require_valid(length(data) === n);
			if (out && out.write(data) !== n)
				die('space');
			left -= n;
		}
		if (out && (!out.close() || fs.lstat(name)?.size !== size))
			die('space');
		let pad = (512 - size % 512) % 512;
		if (pad)
			require_valid(length(stream.read(pad)) === pad);
	}
	require_valid(zeros >= 2 && !stream.error() && stream.close() === 0 &&
		seen['AdGuardHome/AdGuardHome'] && seen['AdGuardHome/AdGuardHome.sig']);
}

function verify(tag) {
	let armor = replace(fs.readfile(key), /\r/g, '');
	let public_key = b64dec(replace(split(split(armor, '\n\n')[1], '\n=')[0], /\n/g, ''));
	require_valid(length(public_key) && fs.writefile('release.gpg', public_key) === length(public_key));
	require_valid(system('exec /usr/bin/gpgv2 --keyring ./release.gpg --status-fd 1 ' +
		'AdGuardHome.sig AdGuardHome >status 2>/dev/null', 30000) === 0);
	let status = filter(split(fs.readfile('status'), '\n'), line => index(line, '[GNUPG:] VALIDSIG ') === 0);
	require_valid(length(status) === 1 && split(status[0], ' ')[2] === fingerprint);

	// Require a static ELF64 x86-64 executable with the normal Go header table.
	let file = fs.open('AdGuardHome', 'r'), h = file.read(64);
	require_valid(length(h) === 64 && substr(h, 0, 7) === '\x7fELF\x02\x01\x01' &&
		hexenc(substr(h, 16, 4)) === '02003e00' && hexenc(substr(h, 32, 8)) === '4000000000000000' &&
		hexenc(substr(h, 54, 2)) === '3800' && !ord(h, 57) && ord(h, 56) > 0);
	for (let i = 0; i < ord(h, 56); i++) {
		let ph = file.read(56);
		require_valid(length(ph) === 56 && ord(ph, 0) !== 2 && ord(ph, 0) !== 3);
	}
	require_valid(file.close() && fs.chmod('AdGuardHome', 0700) &&
		system('exec ./AdGuardHome --version >version 2>&1', 10000) === 0 &&
		trim(fs.readfile('version')) === 'AdGuard Home, version ' + tag);
	if (fs.writefile('test.yaml', '{}\n') !== 3 ||
	    system('exec ./AdGuardHome --config test.yaml --work-dir . --check-config --no-check-update >/dev/null 2>&1', 20000) !== 0)
		die('config');
}

// Keep offline imports on the same archive parser, signing key and self-test.
// Pin the bootstrap version independently of the caller and the outer bundle.
function offline() {
	const tag = 'v1.0.3', size = 12940616;
	const hash = 'a0c599480f511178abec1fe1c05a7a7656a9772611618f1968243bd62ccabd2e';
	let src = ARGV[2], st = src && fs.lstat(src);
	require_valid(ARGV[1] === tag && substr(src, 0, 1) === '/' && st?.type === 'file' && st.size === size);
	space(size);
	let input = fs.open(src, 'r'), output = fs.open(archive, 'w');
	if (!input || !output)
		die('space');
	for (let left = size; left > 0;) {
		let n = min(left, 65536), data = input.read(n);
		require_valid(length(data) === n);
		if (output.write(data) !== n)
			die('space');
		left -= n;
	}
	require_valid(input.close() && output.close() && fs.lstat(archive)?.size === size &&
		fs.writefile('digest', hash + '  ' + archive + '\n') &&
		system('exec sha256sum -c digest >/dev/null 2>&1', 30000) === 0);
	return tag;
}

function download_release() {
	fetch('https://api.github.com/repos/' + repo + '/releases/latest', 'release.json', 1048576, 20, false);
	let info = json(fs.readfile('release.json'));
	let tag = info?.tag_name;
	require_valid(info?.draft === false && info.prerelease === false && type(info.published_at) === 'string' &&
		length(info.published_at) && type(info.assets) === 'array' && type(tag) === 'string' &&
		match(tag, /^v(0|[1-9][0-9]{0,6})\.(0|[1-9][0-9]{0,6})\.(0|[1-9][0-9]{0,6})$/)?.[0] === tag);
	let pkg = asset(info, archive, limit), sums = asset(info, 'checksums.txt', 1048576);
	if (ARGV[0] === 'check')
		return tag;
	if (ARGV[0] !== 'stage' || tag !== ARGV[1])
		die('stale');

	download(sums, 30);
	let lines = split(replace(fs.readfile(sums.name), /\r\n/g, '\n'), '\n');
	let checks = filter(lines, line => match(line, /^[0-9a-f]{64} +(\.\/)?AdGuardHome_linux_amd64\.tar\.gz$/));
	require_valid(length(checks) === 1 && substr(checks[0], 0, 64) === pkg.sha);
	download(pkg, 180);
	return tag;
}

function release() {
	let tag = ARGV[0] === 'offline' ? offline() : download_release();
	if (ARGV[0] === 'check')
		return tag;
	extract();
	verify(tag);
	if (fs.lstat('../AdGuardHome') || !fs.chmod('AdGuardHome', 0755) ||
	    !fs.rename('AdGuardHome', '../AdGuardHome'))
		die('failed');
	return tag;
}

try {
	print(release(), '\n');
} catch (e) {
	warn(match(e.message, /^(network|signature|stale|space|config)$/) ? e.message : 'failed', '\n');
	exit(1);
}
