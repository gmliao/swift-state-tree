#!/usr/bin/env bash
# P21 (rev 0.5.11): runs P21-frame-borrowing.swift in its three variants.
# Run from the repository root: bash Notes/plans/probes/2026-12-05-chain-api/P21-frame-borrowing.sh
set -uo pipefail
src=Notes/plans/probes/2026-12-05-chain-api/P21-frame-borrowing.swift
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
for variant in base WRITE_FRAME WRITE_BOX; do
    flags=()
    [ "$variant" = base ] || flags=(-D "$variant")
    out="$(swiftc -swift-version 6 -parse-as-library ${flags[@]+"${flags[@]}"} "$src" -o "$work/p21" 2>&1)"
    rc=$?
    first="$(sed -E $'s/\x1b\\[[0-9;]*m//g' <<<"$out" | grep 'error:' | sed -n '1p' | sed 's/.*error: //')"
    if [ "$rc" -eq 0 ]; then
        echo "$variant: compiles; run: $("$work/p21")"
    else
        echo "$variant: refused rc=$rc: $first"
    fi
done
