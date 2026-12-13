#!/usr/bin/env bash
# P1 (D0 plan): can an escaping Task closure consume a ~Copyable credit, and what does
# `discard` require? Each file is type-checked to SIL (region isolation and ownership run
# there; -typecheck alone can pass what SIL rejects).
set -u
cd "$(dirname "$0")" || exit 1
for f in P1a-task-capture P1b-async-carry P1c-capture-list P1d-class-credit P1e-discard-strong-ref; do
    echo "== $f.swift: swiftc -swift-version 6 -emit-sil"
    swiftc -swift-version 6 -emit-sil -o /dev/null "$f.swift" > /tmp/p1-$$.err 2>&1
    echo "exit=$?"
    grep -E "error:" /tmp/p1-$$.err | grep -v '^ *|' | sort -u
done
rm -f /tmp/p1-$$.err
