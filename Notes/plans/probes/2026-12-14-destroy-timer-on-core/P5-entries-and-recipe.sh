#!/usr/bin/env bash
# P5 (rev 1): the keeper core's entries and which end with `endOfStep`; endOfStep's two
# teardown requests and the re-arm between them; where a flow instance resumes; the drain's
# claim and start; the waits a row needs; the turn's cached `now`; the test inventory.
set -euo pipefail
R=Sources/SwiftStateTree/Runtime
KM=$R/KeeperMachine.swift
echo "== the core's entries"
grep -n "    mutating func handle(_ input\|    mutating func handleMail(\|    mutating func handleAbandoned(\|    mutating func handleLateResult(\|    mutating func handleWaitEnded(" "$KM"
echo "== endOfStep's callers, and the entries that end through runEntryEndingFailedStep"
grep -n "endOfStep(behavior, store, &turn, since: stepBaseline)\|runEntryEndingFailedStep(&turn)" "$KM"
echo "== endOfStep: the two teardown requests and the re-arm between them"
start=$(grep -n "    mutating func endOfStep(" "$KM" | cut -d: -f1)
awk -v s="$start" 'NR>=s && NR<s+60 && /startFailureTeardownIfNeeded\(behavior, store, &turn\)|rearmDestroyAfterIgnoredFiring\(behavior/ { sub(/^[ \t]+/, ""); print NR": "$0 }' "$KM"
echo "== a released flow instance resumes in a later step (the wait-ended entry)"
grep -n "each released\|if flowWaitEnded(ended, why, &turn) { return }" "$KM"
echo "== the teardown returns at once once the drain was requested"
grep -n "    mutating func startFailureTeardownIfNeeded" "$KM"
t=$(grep -n "    mutating func startFailureTeardownIfNeeded" "$KM" | cut -d: -f1)
sed -n "$((t+1))p" "$KM" | awk -v n="$((t+1))" '{ print n": "$0 }'
echo "== the drain's claim (.drainStart's first step) and its cancel of the timer (drainFlowStart)"
grep -n "        case .drainStart:\|    mutating func drainFlowStart\|            side.cancelDestroy()" "$KM"
echo "== .awaitDrained answers at once while no drain is requested"
grep -n "if !drainRequested || drainPhase == .finished || !turn.isLive(.land) {" "$KM"
echo "== the waits a row uses, and the held clock"
grep -n "public func waitUntilDrained() async\|package func waitUntilDrainStartedForTesting() async" $R/LandKeeper.swift
grep -n "package final class HeldTurnClock" Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift
echo "== the turn's now: read once per batch"
grep -n "read at most once per batch" Sources/SwiftStateTurns/Turn.swift
echo "== test lines: destroyTimerForTesting() calls; lines naming destroyTicket or destroyTimer"
grep -rn "destroyTimerForTesting()" Tests | wc -l | tr -d ' '
grep -rn "destroyTicket\|destroyTimer\|DestroyTicket" Tests | wc -l | tr -d ' '
echo "== the differential's ticket witnesses and its fire input"
grep -n "holdsDestroyTicket\|\.destroyTimerFired(" Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift
