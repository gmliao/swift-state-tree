#!/usr/bin/env bash
# P23 (rev 0.5.17): compiles each case of P23-frame-drain-access.swift under -emit-sil (Swift 6) at
# -Onone and -O, prints rc and the first error, then builds and runs the cases expected to compile.
# Run from the repository root: bash Notes/plans/probes/2026-12-05-chain-api/P23-frame-drain-access.sh
set -uo pipefail
src=Notes/plans/probes/2026-12-05-chain-api/P23-frame-drain-access.swift
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
strip() { sed -E $'s/\x1b\\[[0-9;]*m//g'; }
for case in A B C D D2 E; do
    for opt in -Onone -O; do
        out="$(swiftc -swift-version 6 -parse-as-library "$opt" -D "CASE_$case" -emit-sil "$src" -o /dev/null 2>&1)"
        rc=$?
        errors="$(strip <<<"$out" | grep -c 'error:')"
        first="$(strip <<<"$out" | grep 'error:' | sed -n '1p' | sed 's/.*error: //')"
        echo "case $case $opt -emit-sil rc=$rc errors=$errors ${first:-(compiles)}"
    done
done
for case in B C D D2; do
    if swiftc -swift-version 6 -parse-as-library -O -D "CASE_$case" "$src" -o "$work/p23-$case" >/dev/null 2>&1; then
        "$work/p23-$case"
        echo "case $case exit $?"
    else
        echo "case $case build failed"
    fi
done
