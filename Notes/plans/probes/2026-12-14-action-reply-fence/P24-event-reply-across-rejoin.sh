#!/usr/bin/env bash
# P24 (#1312 M2 step 2, plan rev 6.1 §5.4): today's client-event error reply across a leave and
# a rejoin, run as it is, three times, at the commit checked out (no source change).
# JoinPendingInboundTests' clientEventErrorReplyAcrossRejoin (both arguments): the keeper refuses
# an unregistered event, and its error reply is held at `.clientEventErrorReply` after
# `handleClientEvent`'s await. With rejoins: false the session gets the reply; with rejoins: true
# it leaves and joins again under the same session ID as another player while the reply is held,
# and the reply is dropped: it is sent only while the session is still the membership the event
# came in under (#1039). Step 2 keeps events off the core, so this check stays where it is.
set -uo pipefail
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
for i in 1 2 3; do
  echo "== run $i"
  timeout 300 swift test --skip-build --filter 'JoinPendingInboundTests/clientEventErrorReplyAcrossRejoin' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) (Test|Suite)|Test run with' | cut -c1-220
done
