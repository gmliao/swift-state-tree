#!/usr/bin/env bash
# Q2 (#1622 plan rev 0.2, Review M1 and S1): are entry generations keeper-global and monotone
# (one counter, minted only by `next()`, never reset or assigned), so a snapshot can carry the
# last one issued as its mark? And does a keeper mail take count against the step's mail budget,
# and is it recorded (who installs `onMailTaken`)? Doc-comment lines left out. No build.
# Usage: Q2-generation-mark.sh [<commit>]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ref="${1:-798120917}"
echo "# commit $(git rev-parse "$ref") · $(swift --version 2>/dev/null | head -1)"
grep_at() {
  git grep -n -E "$1" "$ref" -- "${@:2}" | sed "s|^$ref:||" | grep -v -E '^[^:]+:[0-9]+:\s*///' | cut -c1-200 || true
}
echo "== EpochCounter: its only write is next()"; git show "$ref:Sources/SwiftStateTurns/Generations.swift" | grep -n -E 'struct EpochCounter|private var last|last \+= 1|var lastIssued' || true
echo "== every use of the keeper's entryGenerations"; grep_at 'entryGenerations' Sources
echo "== any assignment or reset of it (expect none but the declaration)"; grep_at 'entryGenerations\s*=[^=]|entryGenerations = EpochCounter' Sources
echo "== who sets onMailTaken (the mail-take record hook)"; grep_at 'onMailTaken\s*=' Sources
echo "== the mail budget per step"; grep_at 'mailBudget' Sources/SwiftStateTurns
echo "== the in-step admission's mailbox-taking query after its bind (Review M1)"; git show "$ref:Sources/SwiftStateTreeTransport/TransportAdapter.swift" | grep -n -E 'func admitJoining\b|func admitJoining\(|registerPlayer\(|endInboundQueue\(sessionID\)|func endInboundQueue|lagQuery\("endSyncLag"' || true
