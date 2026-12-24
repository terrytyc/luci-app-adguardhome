#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
share=$repo/luci-app-adguardhome/root/usr/share/luci-app-adguardhome
busybox ash -n "$share/core-release.sh"
if [[ -z ${UCODE:-} || $EUID != 0 ]]; then
	printf 'SKIP core-release fixtures (need full target ucode and root)\n'
	exit 0
fi

# Only the copies in this isolated fixture have substitutes for target tools.
# The installed worker has no test switch, key override or user-selected URL.
python3 - "$share" <<'PY'
import hashlib, io, json, os, shlex, subprocess, sys, tarfile, tempfile
from pathlib import Path

source = Path(sys.argv[1])
tag = 'v1.0.3'
archive = 'AdGuardHome_linux_amd64.tar.gz'
base = 'https://github.com/AdguardTeam/AdGuardHome/releases/download/' + tag + '/'
sha = lambda data: hashlib.sha256(data).hexdigest()
with tempfile.TemporaryDirectory(prefix='agh-release-test.', dir='/tmp') as tmp:
    root = Path(tmp)
    stage = root / 'stage'
    stage.mkdir(mode=0o700)
    def tool(name, script):
        path = root / name
        path.write_text('#!/bin/sh\nset -eu\n' + script)
        path.chmod(0o700)
    tool('ucode', 'exec ' + shlex.join([
        os.environ['UCODE_LOADER'], '--library-path', os.environ['UCODE_LIBRARY_PATH'],
        os.environ['UCODE'], '-L', os.environ['ADGUARDHOME_TEST_UCI_ROOT'] + '/usr/lib/ucode',
    ]) + ' "$@"\n')
    tool('curl', f'''
        while [ "$1" != --output ]; do shift; done
        case "$4" in
            https://api.github.com/repos/AdguardTeam/AdGuardHome/releases/latest) ;;
            {base}checksums.txt|{base}{archive})
                if [ -e {tmp}/redirect ]; then
                    printf '302 https://other.invalid/file'
                    exit 0
                fi ;;
            *) touch {tmp}/unexpected; exit 1 ;;
        esac
        cp {tmp}/"$2" "$2"
        printf '200 '
    ''')
    tool('gpgv2', f'''
        test "$*" = '--keyring ./release.gpg --status-fd 1 AdGuardHome.sig AdGuardHome'
        test -s release.gpg && test -s AdGuardHome.sig && test -s AdGuardHome
        touch {tmp}/verified
        # A successful status for another key must fail fingerprint pinning.
        echo '[GNUPG:] VALIDSIG 0000000000000000000000000000000000000000 2026-01-01'
    ''')
    (root / 'adguardhome-release.asc').write_bytes((source / 'adguardhome-release.asc').read_bytes())
    for name in ('core-release.sh', 'core-release.uc'):
        text = (source / name).read_text().replace('/usr/share/luci-app-adguardhome', tmp)
        for prog in ('curl', 'gpgv2', 'ucode'):
            text = text.replace('/usr/bin/' + prog, tmp + '/' + prog)
        (root / name).write_text(text)

    def fixture(case):
        with tarfile.open(root / archive, 'w:gz', format=tarfile.GNU_FORMAT) as tar:
            names = ['AdGuardHome', 'AdGuardHome.sig']
            if case == 'missing': names.pop()
            if case == 'duplicate': names.append('AdGuardHome')
            if case == 'traversal': names.append('../../escape')
            for name in names:
                item = tarfile.TarInfo('./AdGuardHome/' + name)
                data = b'test'
                if case == 'symlink' and name.endswith('.sig'):
                    item.type, item.linkname, data = tarfile.SYMTYPE, '../../escape', b''
                if case == 'oversize-sig' and name.endswith('.sig'):
                    data = b'x' * 65537
                item.size = len(data)
                tar.addfile(item, io.BytesIO(data))
        digest = sha((root / archive).read_bytes()) if case != 'bad-sum' else '0' * 64
        line = f'{digest}  ./{archive}\n'
        (root / 'checksums.txt').write_text(line * (2 if case == 'duplicate-sum' else 1))
        assets = []
        for name in [archive, 'checksums.txt']:
            data = (root / name).read_bytes()
            assets.append(dict(name=name, state='uploaded', size=len(data),
                               browser_download_url=base + name, digest='sha256:' + sha(data)))
        if case == 'ambiguous': assets.append(assets[0])
        if case == 'oversize': assets[0]['size'] = 96 * 1024 ** 2 + 1
        if case == 'host': assets[0]['browser_download_url'] = 'https://other.invalid/file'
        if case == 'bad-digest': assets[1]['digest'] = 'sha256:' + '1' * 64
        info = dict(tag_name=tag, published_at='2026-01-01T00:00:00Z',
                    prerelease=case == 'prerelease', draft=False, assets=assets)
        (root / 'release.json').write_text(json.dumps(info))

    def run(case, expected='signature', args=('stage', tag, stage)):
        fixture(case)
        if case == 'redirect': (root / 'redirect').touch()
        proc = subprocess.run(['busybox', 'ash', root / 'core-release.sh', *args],
                              capture_output=True, text=True, timeout=10)
        if case == 'redirect': (root / 'redirect').unlink()
        if expected:
            assert proc.returncode != 0 and not proc.stdout and proc.stderr.strip() == expected, (case, proc)
        else:
            assert not proc.returncode and proc.stdout.strip() == tag, proc
        assert (root / 'verified').exists() == (case == 'wrong-key'), case
        assert not list(stage.iterdir()) and not (root / 'escape').exists(), case
        assert not (root / 'unexpected').exists(), case

    run('stable', None, ('check',))
    run('stale', 'stale', ('stage', 'v1.0.2', stage))
    run('redirect', 'network')
    for name in ('ambiguous', 'prerelease', 'host', 'oversize', 'bad-digest', 'bad-sum',
                 'duplicate-sum', 'missing', 'duplicate', 'symlink', 'traversal', 'oversize-sig', 'wrong-key'):
        run(name)
print('CORE_RELEASE_OK')
PY
