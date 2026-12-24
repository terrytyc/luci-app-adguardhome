#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Collect only the pinned, solver-tested extra packages and official archive.
set -euo pipefail
runtime=$1
out=$2
mkdir -m 0755 "$out"
for file in "$runtime"/{digest,flock,rsync,libacl,libattr,libpopt0}.apk "$runtime"/extra/*.apk "$runtime/core.tar.gz"; do
	cp "$file" "$out/"
	chmod 0644 "$out/${file##*/}"
done
