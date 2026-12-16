#!/bin/bash
# P7 (#1637 rev 0.3, Review's F2a and F3 on #1650): host-module code against the BUILT
# SwiftStateTurns module, -emit-sil. Needs `swift build` first (debug). The package name is the
# clone directory's, as SwiftPM derives it.
cd "$(dirname "$0")" || exit 1
root=$(git rev-parse --show-toplevel)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
pkg=$(basename "$root" | tr '-' '_')
mods="$root/.build/debug"
for f in P7-wait-answer P7-typed-wait-answer P7-wait-control P7-token-init P7-harness-call; do
  r=$(swiftc -swift-version 6 -emit-sil -module-name Host -package-name "$pkg" -I "$mods" "$f.swift" -o /dev/null 2>&1 | grep error | head -1 | sed "s|$PWD/||")
  echo "$f: ${r:-compiles (SIL)}"
done
