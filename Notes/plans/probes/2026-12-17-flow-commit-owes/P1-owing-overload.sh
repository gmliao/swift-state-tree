#!/usr/bin/env bash
# P1: can the commit link's builder take an owing apply as an overload told apart by the
# closure's return type, with today's plain applies still picking the plain overload?
# P1-lib.swift mirrors the builder's apply overloads (plain, plain commit, owing commit);
# P1-use.swift calls each shape, single- and multi-statement closures included. P1-refused.swift
# owes on a link that isn't the commit and must not type-check. Builds in a temporary directory
# and prints which overload each call chose, then the negative's errors.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ROOT=$(git -C "$HERE" rev-parse --show-toplevel)
echo "# commit $(git -C "$ROOT" rev-parse HEAD) · $(swift --version 2>/dev/null | sed -n 1p)"
echo "# macOS · swiftc -swift-version 6, outside the package"
cd "$WORK" || exit 1
cp "$HERE/P1-lib.swift" lib.swift
cp "$HERE/P1-use.swift" use.swift
swiftc -swift-version 6 -emit-library -emit-module -module-name lib lib.swift -o liblib.dylib || exit 1
swiftc -swift-version 6 -I . -L . -llib use.swift -o use 2>&1 | grep -E "error|warning"
DYLD_LIBRARY_PATH=. LD_LIBRARY_PATH=. ./use
echo "# negative: an owing apply on a link that isn't the commit"
cp "$HERE/P1-refused.swift" refused.swift
if swiftc -swift-version 6 -I . -L . -llib -typecheck refused.swift > refused.log 2>&1; then
  echo "refused.swift compiled (unexpected)"
else
  echo "refused.swift rejected:"; sed -n 's/^.*error:/error:/p' refused.log
fi
