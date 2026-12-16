#!/usr/bin/env bash
# C9 (rev 1.5): who reads the keeper's entry notices and row c's machinery at a given commit
# (default: #1623's head), split into the retire (#1069) and the registration chain (D7).
# Doc-comment lines are left out. No build. Usage: C9-notice-readers-after-1623.sh [<commit>]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ref="${1:-11bf4d093}"
echo "# commit $(git rev-parse "$ref") · $(swift --version 2>/dev/null | head -1)"
grep_at() {
  git grep -n -E "$1" "$ref" -- "${@:2}" | sed "s|^$ref:||" | grep -v -E '^[^:]+:[0-9]+:\s*///' | awk -F: '{print $1":"$2}' || true
}
for s in 'KeeperEntryNoticeSink[^O]|KeeperEntryNoticeSink$' 'KeeperEntryNoticeSinkOwner' 'KeeperEntryNoticeSlot' \
         'installEntryNoticeSink|bindEntryNoticeSink' 'entryRead\(' \
         '\.inserted\(|case inserted' '\.removed\(|case removed' '\.takenOver\(|case takenOver' '\.cleared\b|case cleared' \
         'entryInserted' 'entryRemoved' 'entryTakenOver' 'entriesCleared\b' 'entriesClearedForGood' \
         'entryMarks' 'entryReadBinds' 'noteRegistrationMarks' 'noticeTicket' 'recoverAfterMailboxTake' \
         'retireSessionsOfEntry|retireSessions\(' 'ownEntryLeaves' 'keeperStepDepth' 'holdEntryNoticesForTesting|EntryNoticePark|EntryNoticeHold' \
         'refusedDeliveries' 'phase == \.live|\.overflowed|\.recovered' '\.unfenced = ticket' 'registerBind'; do
  echo "== $s"
  echo "-- Sources"; grep_at "$s" Sources
  echo "-- Tests"; grep_at "$s" Tests | awk -F: '{print $1}' | sort | uniq -c | sed 's/^ */   /'
done
# Rev 1.5 r1 (Review V1, V2): every deleted symbol in the test files W12 called unchanged, and
# who reads the sink's terminal phase and the takeover notice.
for f in KeeperOnlyLeaveRetireTests RoutedJoinSupersededTests JoinPendingInboundTests IntakeAdmittedMembershipTests LeaveByEntryGenerationTests; do
  echo "== W12 file $f"
  git show "$ref:Tests/SwiftStateTreeTransportTests/$f.swift" | grep -nE '\.ticket\b|isCurrent\(|noticeTicket|entryMarks|retiredThrough|entriesClearedForGood|entryInserted|\.cleared\b|entryRead\(|markTerminal|registerSession\(|takenOver' | grep -v -E '^[0-9]+:\s*///' | awk -F: '{print "   :"$1}' | tr '\n' ' ' || true; echo
done
echo "== markTerminal|terminal phase"; grep_at 'markTerminal|\.terminal\b|state\.cleared' Sources
echo "== takenOver|entryTakenOver (code lines)"; grep_at 'takenOver|entryTakenOver' Sources
