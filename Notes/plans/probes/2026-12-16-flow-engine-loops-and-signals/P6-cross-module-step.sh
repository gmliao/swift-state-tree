#!/bin/bash
# P6 (#1637 rev 0.3): a step body in ANOTHER module (every real host is), -emit-sil. Standalone
# files: each library is built as its own module, each use file compiled against it.
cd "$(dirname "$0")" || exit 1
echo "# commit $(git rev-parse HEAD 2>/dev/null || echo none) · $(swift --version 2>&1 | grep -m1 -i 'swift version')"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ext=so; [ "$(uname)" = Darwin ] && ext=dylib
lib() { swiftc -swift-version 6 -emit-module -emit-library -module-name "$1" -package-name P "$2" -emit-module-path "$T/$1.swiftmodule" -o "$T/lib$1.$ext" 2>&1 | grep error | head -1; }
use() { swiftc -swift-version 6 -emit-sil -module-name U -package-name P -I "$T" -L "$T" -l"$1" "$2" -o /dev/null 2>&1 | grep error | head -1; }
lib Lib P6-frozen-lib.swift; lib Lib3 P6-generic-lib.swift; lib Lib4 P6-params-lib.swift
for f in P6-frozen-use P6-plain-use; do r=$(use Lib "$f.swift"); echo "$f: ${r:-compiles (SIL)}"; done
for v in W1 W2 W4 W5; do r=$(use Lib3 "P6-generic-$v.swift"); echo "generic-$v: ${r:-compiles (SIL)}"; done
for v in X1 X2 X3; do r=$(use Lib4 "P6-params-$v.swift"); echo "params-$v: ${r:-compiles (SIL)}"; done
for v in a-captured-var b-captured-box c-model d-frame; do r=$(use Lib4 "P6-escape-$v.swift"); echo "escape-$v: ${r:-compiles (SIL)}"; done
