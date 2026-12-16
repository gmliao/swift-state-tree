#!/usr/bin/env bash
# P2 (#1069 rev 0.3): which application close codes are in use, on the server and in the SDK, and
# whether 4018 is used anywhere. `git grep` only, no build. Run at the repository root.
set -uo pipefail
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
echo "== SessionClose.Code (server)"
git grep -nE "public static let [a-zA-Z]+: UInt16 = 40[0-9]{2}|// 40[0-9]{2} is" -- Sources/SwiftStateTreeTransport/Transport.swift
echo "== SDK close-code constants"
git grep -nE "_CLOSE_CODE = 40[0-9]{2}" -- sdk/ts/src
echo "== 4018 anywhere"
git grep -n "4018" -- Sources Tests docs sdk Tools || echo "(no match)"
