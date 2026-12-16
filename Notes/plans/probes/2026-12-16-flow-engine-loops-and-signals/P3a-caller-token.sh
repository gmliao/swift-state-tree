#!/usr/bin/env bash
# P3a (#1637, plan rev 0 §3.1, Q2): a noncopyable caller token makes a second answer
# unrepresentable. Two standalone files beside this script, compiled with -emit-sil (the
# region and ownership checks run there): the once file compiles (and runs), the twice file is
# refused. No repository code.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; T=$(mktemp -d)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
echo "== P3a-caller-token-once.swift (-emit-sil): exit $(swiftc -swift-version 6 -emit-sil "$DIR/P3a-caller-token-once.swift" -o /dev/null >/dev/null 2>&1; echo $?)"
swiftc -swift-version 6 "$DIR/P3a-caller-token-once.swift" -o "$T/once" >/dev/null 2>&1 && echo "== built and run: $("$T/once")"
echo "== P3a-caller-token-twice.swift (-emit-sil):"
swiftc -swift-version 6 -emit-sil "$DIR/P3a-caller-token-twice.swift" -o /dev/null 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E '^/.*error:' | sed "s|$DIR/||"
