#!/bin/bash
# P5 (#1637 rev 0.3, D5): a ~Copyable payload in the step wake, through the erased link and a
# typed wrapper, with -emit-sil. Standalone files, no package build.
cd "$(dirname "$0")" || exit 1
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
sil() { swiftc -swift-version 6 -emit-sil -o /dev/null "$@" 2>&1 | grep -E 'error' | head -1; }
for f in shape shapeA shapeB shapeC multicase twice copyout; do
  r=$(sil "P5-wake-$f.swift"); echo "$f: ${r:-compiles (SIL)}"
done
r=$(swiftc -swift-version 6 -emit-sil -wmo -o /dev/null P5-wake-peekdef.swift P5-wake-peekuse.swift 2>&1 | grep error | head -1); echo "peek: ${r:-compiles (SIL)}"
for f in shapeA shapeB shapeC; do
  out="${TMPDIR:-/tmp}/p5-$f.$$"
  swiftc -swift-version 6 "P5-wake-$f.swift" -o "$out" >/dev/null 2>&1 && echo "run $f: $("$out")"; rm -f "$out"
done
