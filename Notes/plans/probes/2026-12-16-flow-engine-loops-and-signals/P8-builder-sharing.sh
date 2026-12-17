#!/bin/bash
# P8 (#1637 1b): one generic builder for `flow` and `signalFlow` (a sixth policy parameter,
# `Signals`), with `onSignal` returning a type that has no `wait`. The mirror library is built as
# its own module and each use file is compiled against it with -emit-sil, as every real host is
# another module (P6). Standalone files, no package build. u1 also checks that a body switch with
# no `.signal` case (its payload `Never`) is exhaustive.
cd "$(dirname "$0")" || exit 1
echo "# commit $(git rev-parse HEAD 2>/dev/null || echo none) · $(swift --version 2>&1 | grep -m1 -i 'swift version')"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ext=so; [ "$(uname)" = Darwin ] && ext=dylib
r=$(swiftc -swift-version 6 -emit-module -emit-library -module-name P8Lib -package-name P P8-signals-lib.swift \
    -emit-module-path "$T/P8Lib.swiftmodule" -o "$T/libP8Lib.$ext" 2>&1 | grep error | head -1)
echo "lib: ${r:-builds}"
for f in P8-u1-shared P8-u2-signal-step-without-onsignal P8-u3-plain-step-with-onsignal P8-u4-wait-in-onsignal P8-u4b-wait-in-signal-step-body \
         P8-u5-wait-post-commit P8-u6-generic-helper P8-u7-wrong-signal-type P8-u8-onsignal-answers-twice \
         P8-u9-end-typed P8-u10-plain-end-as-signal \
         P8-u11-add-start-signal P8-u12-signal-wrong-type P8-u13-signal-to-plain-start; do
    r=$(swiftc -swift-version 6 -emit-sil -module-name U -package-name P -I "$T" -L "$T" -lP8Lib "$f.swift" -o /dev/null 2>&1 | grep error: | sed 's|^.*error: |error: |' | sort -u | head -2 | paste -sd'|' -)
    echo "$f: ${r:-compiles (SIL)}"
done
