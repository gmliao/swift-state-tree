#!/bin/bash
# P9 (#1637 1b): `onSignal`'s return type, `FlowStepTo<…, FlowNoWaits>`, can't spell `.wait`, once
# `FlowStepTo.wait` moves into `extension FlowStepTo where Waits == FlowCallerWaits<M>`
# and `FlowGate.wait` likewise (P9-wait-before-commit.patch). Applies the patch, builds the whole package (debug: no current
# user of the moved static may break), compiles host-module files against the BUILT
# SwiftStateTurns module with -emit-sil (as P7), then reverts the patch. Needs the build slot. The
# package name is the clone directory's, as SwiftPM derives it.
# After the revert the next build recompiles the reverted sources; never run tests with
# --skip-build right after this script.
cd "$(dirname "$0")" || exit 1
root=$(git rev-parse --show-toplevel)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | grep -m1 -i 'swift version')"
echo "# + P9-wait-before-commit.patch"
git -C "$root" apply "$PWD/P9-wait-before-commit.patch" || exit 1
trap 'git -C "$root" apply -R "$PWD/P9-wait-before-commit.patch"' EXIT
log=$(mktemp)
if (cd "$root" && swift build --build-tests >"$log" 2>&1); then echo "package build (with tests): succeeds"
else echo "package build (with tests): FAILS"; grep error: "$log" | sort -u | head -5; fi
pkg=$(basename "$root" | tr '-' '_')
mods="$root/.build/debug"
for f in P9-wait-pre-commit P9-wait-no-waits P9-wait-generic-waits P9-gate-no-waits P9-gate-generic-waits; do
  r=$(swiftc -swift-version 6 -emit-sil -module-name Host -package-name "$pkg" -I "$mods" "$f.swift" -o /dev/null 2>&1 | grep error: | sed "s|^.*error: |error: |" | sort -u | head -1)
  # Matched on meaning (Codex C6): a refusal must name `wait` and a wait policy.
  if [ -n "$r" ]; then echo "$r" | grep -q "wait" && echo "$r" | grep -qE "FlowNoWaits|FlowCallerWaits" && m="refused for its wait policy" || m="refused for ANOTHER reason"; echo "$f: $m — $r"
  else echo "$f: compiles (SIL)"; fi
done
