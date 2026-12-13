#!/usr/bin/env bash
# B3-3d plan rev 5, probe P7: the owed command's ends, the mapping API's isolation, the
# keeper's two mail consumers and the attempt's cleanup keys, git grep only, no build.
# Usage: bash P7-rev5.sh [commit]
set -euo pipefail
C="${1:-4cb8e094b}"
g() { git grep -n "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
A=Sources/SwiftStateTreeTransport/TransportAdapter.swift
W=Sources/SwiftStateTreeTransport/WebSocketTransport.swift
K=Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## T1 the teardown fails the join waiters; nothing answers a started attempt with no waiter"
f 'package func endSessionTicketsForTeardown()' $A
f 'for sessionID in Array(joinWaiters.keys) {' $A
f 'failInTurnJoin(sessionID: sessionID, reason: .landClosed)' $A
f 'coreSend("endSessionTicketsForTeardown", .membershipTeardown)' $A
echo "## T2 the mapping API is the transport actor's: no synchronous call from a keeper step"
f 'public actor WebSocketTransport: Transport {' $W
g 'package func mapSession(\|package func commitMapping(' $W
f 'public nonisolated func isLiveConnection(' $W
echo "## T3 the keeper's two mail consumers: handleMail, and the in-step take with no handleMail"
f 'mutating func handleMail(_ mail: KeeperMail, _ turn: inout MailTurn<KeeperModel>) {' $K
f 'static func takeFailureMail(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {' $K
f 'case let .landFailure(failure): reads.notedFailure.note(failure)' $K
f 'case let .landFailureSubmitted(failure): _ = turn.queue(.landFailure(failure), behind: .land)' $K
echo "## T4 a mail replay is set once and never cleared"
g 'mailReplay = ' Sources/SwiftStateTurns/
echo "## T5 the slot's exclusion is keyed by session, not attempt"
f 'private func releasePlayerSlotIfUnused(_ playerID: PlayerID, endingAttemptOf ending: SessionID? = nil) {' $A
f 'private func clearPlayerStateIfLastSession(_ playerID: PlayerID, endingAttemptOf ending: SessionID? = nil) -> Bool {' $A
echo "## T6 a close outside the lanes marks the attempt closed and nothing more"
g 'func markJoinAttemptClosed' $A
f 'record.closed = true' $A
f 'if record.state == .started { record.handle?.cancel() }' $A
echo "## T7 the adapter's mailbox and its queue limit"
f 'mailboxCapacity: LandTurnCoreLimits.queueLimit' $A
g 'static let queueLimit' Sources/
echo "## T8 the adapter's flush already queries its own core (the lag pass)"
g 'func lagQuery(' $A
g 'case .lagViewNeeded(let epoch): runSyncLagTimerPass' Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
echo "## T9 the admission's check reads a live started record, not a prior ticket"
f 'guard let expected = joinAttempts[sessionID], expected.state == .started, expected.isLive else { return .notAdmitted }' $A
f '/// Undoes an admission whose join then failed (the keeper' $A
