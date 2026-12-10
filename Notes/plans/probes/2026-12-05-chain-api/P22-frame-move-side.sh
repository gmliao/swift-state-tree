#!/usr/bin/env bash
# P22 (rev 0.5.12): compiles P22-frame-move-side.swift under -typecheck and -emit-sil (Swift 6,
# -O), then builds and runs it.
# Run from the repository root: bash Notes/plans/probes/2026-12-05-chain-api/P22-frame-move-side.sh
set -uo pipefail
src=Notes/plans/probes/2026-12-05-chain-api/P22-frame-move-side.swift
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
strip() { sed -E $'s/\x1b\\[[0-9;]*m//g'; }
# Case 1: the explicit reinit on each exit, a reinitializing defer (-D DEFER_REINIT), and a missing
# reinit (-D MISSING_REINIT), each under -typecheck and -emit-sil: the consume checks are SIL diagnostics.
for variant in explicit-reinit defer-reinit missing-reinit; do
    flags=()
    [ "$variant" = defer-reinit ] && flags=(-D DEFER_REINIT)
    [ "$variant" = missing-reinit ] && flags=(-D MISSING_REINIT)
    for mode in -typecheck -emit-sil; do
        out="$(swiftc -swift-version 6 -O -parse-as-library ${flags[@]+"${flags[@]}"} "$mode" "$src" -o /dev/null 2>&1)"
        rc=$?
        errors="$(strip <<<"$out" | grep -c 'error:')"
        warnings="$(strip <<<"$out" | grep -c 'warning:')"
        echo "$variant $mode rc=$rc errors=$errors warnings=$warnings"
        strip <<<"$out" | grep -E 'error:|warning:' | sed 's/^[^:]*:[0-9]*:[0-9]*: /  /' | sed -n '1,5p'
    done
done
# Case 2 in SIL: in -O SIL the step closures are inlined into `withFlowFrame` and
# `withFlowFrameEarlyExit`; count the copy and retain instructions in those two functions.
swiftc -swift-version 6 -O -parse-as-library -emit-sil "$src" -o "$work/p22.sil" 2>/dev/null
for fn in withFlowFrame withFlowFrameEarlyExit; do
    body="$(awk -v fn="// $fn(" 'index($0, fn) == 1 {on=1} on {print} on && /^} \/\/ end sil function/ {on=0}' "$work/p22.sil")"
    echo "-O SIL $fn: copy_value $(grep -c 'copy_value' <<<"$body"), copy_addr $(grep -c 'copy_addr' <<<"$body"), retain_value $(grep -c 'retain_value' <<<"$body"), strong_retain $(grep -c 'strong_retain' <<<"$body"), lines $(grep -c '' <<<"$body")"
done
# Cases 2 and 3 at run time: -O, then a debug build (-Onone: the dynamic exclusivity checks are on).
for opt in -O -Onone; do
    if swiftc -swift-version 6 "$opt" -parse-as-library "$src" -o "$work/p22$opt" >/dev/null 2>&1; then
        echo "run $opt:"
        "$work/p22$opt"
        echo "exit $?"
    else
        echo "build $opt failed"
    fi
done
