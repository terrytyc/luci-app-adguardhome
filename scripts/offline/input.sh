#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Preserve the tested indexes for offline verification in the signing job.
set -euo pipefail
runtime=$1
out=$2
mkdir -m 0755 "$out"
install -m 0644 "$runtime"/{core.tar.gz,rootfs.tar.gz,apk-tools-static.apk} "$out/"
for repo in base packages; do
	mkdir -m 0755 "$out/$repo"
	install -m 0644 "$runtime/deps/$repo"/{packages.adb,*.apk} "$out/$repo/"
done
