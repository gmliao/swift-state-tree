#!/usr/bin/env bash
# P3 (Review S1): does adding the owing commit twins to the overload set make a long chained
# builder expression slow to type-check? Compiles P3-lib.swift without and with -D OWING, then
# type-checks a six-link chain (the commit mid-chain, multi-statement closures, framed and
# frameless) against each, with -warn-long-expression-type-checking=50 and
# -debug-time-function-bodies, three runs each, and runs the owing build to show the overloads chosen.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git -C "$HERE" rev-parse --show-toplevel)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
echo "# commit $(git -C "$ROOT" rev-parse HEAD) · $(swift --version 2>/dev/null | sed -n 1p)"
echo "# macOS · swiftc -swift-version 6, outside the package"
cd "$WORK" || exit 1
for variant in plain owing; do
  mkdir -p "$variant"
  flag=(); use="$HERE/P3-use-plain.swift"
  if [ "$variant" = owing ]; then flag=(-D OWING); use="$HERE/P3-use.swift"; fi
  swiftc -swift-version 6 ${flag[@]+"${flag[@]}"} -emit-library -emit-module -module-name lib "$HERE/P3-lib.swift" \
    -emit-module-path "$variant/lib.swiftmodule" -o "$variant/liblib.dylib" || exit 1
  for run in 1 2 3; do
    swiftc -swift-version 6 -I "$variant" -typecheck "$use" \
      -Xfrontend -warn-long-expression-type-checking=50 -Xfrontend -debug-time-function-bodies > "$variant/tc$run.log" 2>&1
    warns=$(grep -c "warning: expression took" "$variant/tc$run.log")
    bodies=$(grep -E "^[0-9.]+ms\t.*(framed|frameless)" "$variant/tc$run.log" | awk -F'\t' '{n = ($3 ~ /frameless/) ? "frameless" : "framed"; printf "%s %s; ", n, $1}')
    echo "$variant run $run: long-expression warnings=$warns; bodies: $bodies"
  done
done
swiftc -swift-version 6 -I owing -L owing -llib "$HERE/P3-use.swift" -o owing/use || exit 1
DYLD_LIBRARY_PATH=owing LD_LIBRARY_PATH=owing ./owing/use
