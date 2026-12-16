#!/usr/bin/env bash
# Q1 (#1622 plan rev 0.1): the pieces a relist reuses, at #1623's head (default 798120917) and at
# main: where the sink reports `recovered`, the keeper's mail and its standing credits, the
# keeper's entry generations, the adapter's retire output, the own-leave marks, the deferred
# retires, the segment-end hook P4 used, and the lost-notice row that pins today's outcome.
# Doc-comment lines are left out. No build. Usage: Q1-reach.sh [<commit>]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ref="${1:-798120917}"
echo "# commit $(git rev-parse "$ref") · $(swift --version 2>/dev/null | head -1)"
grep_at() {
  git grep -n -E "$1" "$ref" -- "${@:2}" | sed "s|^$ref:||" | grep -v -E '^[^:]+:[0-9]+:\s*///' | cut -c1-200 || true
}
for s in 'report\?\(\.recovered\)|case \.recovered' 'func recoverAfterMailboxTake' 'enum KeeperMail' 'case joinVoided' 'voidCredit = |func (arm|take|post)Void|credit\.post\(\.joinVoided\)' \
         'func playerServiceGenerationsForTesting' \
         'case retireSessionsOfEntry|\.retireSessionsOfEntry\(' 'ownEntryLeaves\.(insert|remove|contains)' 'deferredRetires' \
         'onBeforeCloseCheckForTesting' 'func lostRemovalNoticeRetiresNothing' 'Known limit'; do
  echo "== $s"
  grep_at "$s" Sources Tests docs
done
# The keeper's entry map: its writes in the keeper's runtime only (the land state's `players` is
# another map).
echo "== keeper entry writes (Runtime)"
grep_at 'players\[[a-zA-Z.]+\] = |players\.removeValue|players\.removeAll' Sources/SwiftStateTree/Runtime
