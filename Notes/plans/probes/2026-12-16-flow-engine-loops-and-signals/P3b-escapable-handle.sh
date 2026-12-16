#!/usr/bin/env bash
# P3b (#1637, plan rev 0.1 §3.1, after mini-2's X3): an engine-owned caller handle that is
# ~Copyable and ~Escapable. Four standalone files beside this script, -emit-sil:
# - once: answers by consuming the handle into the engine's staging (compiles, runs);
# - store: the handle stored in a captured Mutex, X3's escape (refused);
# - twice: two answers in one round (refused);
# - no-lifetimes: the same type without `@_lifetime` and without the experimental feature
#   (refused: a ~Escapable initializer needs a lifetime, so the shape needs `Lifetimes`).
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; T=$(mktemp -d)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
for f in once store twice; do
  echo "== P3b-handle-$f.swift (-enable-experimental-feature Lifetimes -emit-sil): exit $(swiftc -swift-version 6 -enable-experimental-feature Lifetimes -emit-sil "$DIR/P3b-handle-$f.swift" -o /dev/null > "$T/$f.log" 2>&1; echo $?)"
  sed 's/\x1b\[[0-9;]*m//g' "$T/$f.log" | grep -E '^/.*: error:' | sed "s|$DIR/||"
done
swiftc -swift-version 6 -enable-experimental-feature Lifetimes "$DIR/P3b-handle-once.swift" -o "$T/once" >/dev/null 2>&1 && echo "== once, built and run: $("$T/once")"
echo "== P3b-handle-no-lifetimes.swift (no experimental feature, -emit-sil): exit $(swiftc -swift-version 6 -emit-sil "$DIR/P3b-handle-no-lifetimes.swift" -o /dev/null > "$T/nl.log" 2>&1; echo $?)"
sed 's/\x1b\[[0-9;]*m//g' "$T/nl.log" | grep -E '^/.*: error:' | sed "s|$DIR/||"
