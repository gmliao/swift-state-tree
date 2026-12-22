#!/usr/bin/env bash
# Rev 0.4 header: rerun P6 and P8 at the PR 3 merge (5cb39bdcc) and map every cited anchor
# (W = 70a667ed0, B = c38d982bc, b94159e4d) to it. `changed` counts the cited lines whose text
# differs at the new SHA. Run from the repository root; needs all four commits.
set -euo pipefail
here=$(dirname "$0")
new=${1:-5cb39bdcc}
echo "# P6 at $new"; bash "$here/P6-migration.sh" "$new"
echo "# P8 at $new"; bash "$here/P8-terminal.sh" "$new"
echo "# anchors -> $new"
python3 -I "$here/P9-anchor-map.py" "$new" < "$here/P9-anchors.txt"
