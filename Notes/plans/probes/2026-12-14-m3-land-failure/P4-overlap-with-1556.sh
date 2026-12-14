#!/usr/bin/env bash
# P4 (M3 plan rev 0): what #1556 (#1522's attachTransport, head 471499d4b) changes on the
# failure path, read at its head and at main. M3 depends on it only for the port that is told.
# Run from the repository root after: git fetch origin pull/1556/head
set -uo pipefail
head=471499d4be4707860098278a9900c65486779d7d
echo "== files #1556 touches on the failure path (diff against main, names only)"
git diff --stat origin/main...$head -- Sources/SwiftStateTree/Runtime | cat
echo "== landDidFail, failureClosedPort and teardownPort at main"
git grep -n "landDidFail\|failureClosedPort\|teardownPort" origin/main -- Sources/SwiftStateTree | grep -v "///" | cut -c1-170
echo "== the same at #1556's head"
git grep -n "landDidFail\|failureClosedPort\|teardownPort" $head -- Sources/SwiftStateTree | grep -v "///" | cut -c1-170
echo "== does #1556 touch the adapter's landDidFail or closeSessionsForLandFailure?"
git diff origin/main...$head -- Sources/SwiftStateTreeTransport | grep -n "landDidFail\|closeSessionsForLandFailure\|landFailureHook" || echo "no"
