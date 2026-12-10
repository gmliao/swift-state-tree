#!/usr/bin/env bash
# P17 (rev 0.5.4, D64): a worker's act gets a non-Sendable access value; each escape the
# must-not-compile flows set names is refused, with SIL diagnostics on, against the built engine.
# Run from the repository root after `swift build`: bash Notes/plans/probes/2026-12-05-chain-api/P17-act-access.sh
set -uo pipefail
bin="$(swift build --show-bin-path)"
name="$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -c 'A-Za-z0-9_\n' '_')"
dir=scripts/must-not-compile/flows
for snippet in "$dir"/act-*.swift; do
    out="$(xcrun swiftc -swift-version 6 -emit-sil -wmo -module-name FlowSnippet -package-name "$name" -I "$bin" \
        "$dir/Prelude.swift" "$snippet" -o /dev/null 2>&1)"
    rc=$?
    first="$(sed -E $'s/\x1b\\[[0-9;]*m//g' <<<"$out" | grep 'error:' | head -1 | sed 's/.*error: //')"
    echo "$(basename "$snippet") rc=$rc ${first:-(no error)}"
done
