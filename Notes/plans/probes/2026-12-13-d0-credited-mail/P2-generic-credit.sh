#!/usr/bin/env bash
# P2 (D0 rev 1): the structural credit compiles, spent from an escaping Task (P2), and takes
# only its own mail type (P2b, expected to fail). Type-checked to SIL.
set -u
cd "$(dirname "$0")" || exit 1
for f in P2-generic-credit P2-generic-credit-mismatch; do
    echo "== $f.swift: swiftc -swift-version 6 -emit-sil"
    swiftc -swift-version 6 -emit-sil -o /dev/null "$f.swift" > /tmp/p2-$$.err 2>&1
    echo "exit=$?"
    grep -E "error:" /tmp/p2-$$.err | grep -v '^ *|' | sort -u
done
rm -f /tmp/p2-$$.err
