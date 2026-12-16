#!/bin/bash
# P4 (#1637 rev 0.3, Review's pin 2): the answer token beside the wake in one ~Copyable step
# (SE-0429 partial consumption), with -emit-sil. Standalone files, no package build.
cd "$(dirname "$0")" || exit 1
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
sil() { swiftc -swift-version 6 -emit-sil -wmo -parse-as-library -module-name P -o /dev/null P4-token-common.swift "$1" 2>&1 | grep -E 'error' | head -1; }
for f in c1-wake-then-token c2-token-some-cases c3-consume-field n1-reply-twice n2-token-escape x-take-c1-wake-then-token; do
  r=$(sil "P4-token-$f.swift"); echo "$f: ${r:-compiles (SIL)}"
done
for f in c1-wake-then-token c2-token-some-cases c3-consume-field; do
  out="${TMPDIR:-/tmp}/p4-$f.$$"
  if swiftc -swift-version 6 -parse-as-library -module-name P P4-token-common.swift "P4-token-$f.swift" P4-token-main.swift -o "$out" >/dev/null 2>&1; then echo "run $f: $("$out")"; else echo "run $f: build failed"; fi
  rm -f "$out"
done
