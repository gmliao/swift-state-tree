#!/usr/bin/env bash
# P22 (rev 0.5.12): compiles P22-frame-move-side.swift under -typecheck and -emit-sil (Swift 6,
# -O), then builds and runs it.
# Run from the repository root: bash Notes/plans/probes/2026-12-05-chain-api/P22-frame-move-side.sh
set -uo pipefail
src=Notes/plans/probes/2026-12-05-chain-api/P22-frame-move-side.swift
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
for mode in -typecheck -emit-sil; do
    out="$(swiftc -swift-version 6 -O -parse-as-library "$mode" "$src" -o /dev/null 2>&1)"
    rc=$?
    errors="$(grep -c 'error:' <<<"$out")"
    warnings="$(grep -c 'warning:' <<<"$out")"
    echo "$mode rc=$rc errors=$errors warnings=$warnings"
    grep -E 'error:|warning:' <<<"$out" | sed 's/^[^:]*:[0-9]*:[0-9]*: /  /' | sed -n '1,5p'
done
if swiftc -swift-version 6 -O -parse-as-library "$src" -o "$work/p22" >/dev/null 2>&1; then
    "$work/p22"
else
    echo "build failed"
fi
