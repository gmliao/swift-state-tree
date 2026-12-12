#!/usr/bin/env bash
# Where KeeperModel is declared and extended, and which files write a `membership.` field
# (an assignment, or insert/remove/append on one). Read-only; run from the repository root.
set -euo pipefail
echo "KeeperModel declaration and extensions, by file:"
grep -rlE '^(struct KeeperModel\b|extension KeeperModel\b)' Sources | sort | sed 's/^/  /'
echo "Files that write a membership field (lines):"
grep -rl 'membership\.' Sources/SwiftStateTree | sort | while IFS= read -r f; do
  n=$(grep -cE 'membership\.[A-Za-z_]+(\[[^]]*\])?(\??\.[A-Za-z_]+)?[[:space:]]*(=[^=]|\+=|-=)|membership\.[A-Za-z_]+(\[[^]]*\](, default: \[\]\])?)?\.(insert|remove|removeValue|removeAll|append|next)\(' "$f" || true)
  if [ "$n" -gt 0 ]; then echo "  $f $n"; fi
done
echo "Writes from the LandKeeper actor itself (self.model./model. outside a KeeperModel method):"
grep -nE '(self\.)?model\.membership\.[A-Za-z_]+[^=]*(=[^=]|\.removeAll\()' Sources/SwiftStateTree/Runtime/LandKeeper.swift Sources/SwiftStateTree/Runtime/LandKeeper+ReplayLegacy.swift | sed -E 's/^([^:]+:[0-9]+):[[:space:]]*/  \1  /' | cut -c1-140
