#!/usr/bin/env bash
# The patterns are literal Swift source, `$0` included: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 6, probe P8: the keeper's teardown site, the adapter's core after teardown,
# the disconnect's ticket end and #1451's two windows, git grep only, no build.
# Usage: bash P8-rev6.sh [commit]
set -euo pipefail
C="${1:-b3b3c4f9c}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
A=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## K1 the keeper's last step: the drain flow's end drops its ports in turn"
f '.apply("end", yields: KeeperDrainProgress.self) { m, frame, progress in' Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
f 'frame.side.teardownPort = nil' Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
echo "## K2 the adapter's teardown ends tickets and the writer; nothing closes its core"
f 'public func onLandDestroyed() async {' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
f 'endSessionTicketsForTeardown()' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
f 'await outboundWriter.finish(timeout: Self.outboundTeardownTimeout)' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
echo "## (count) lines that close a TurnCore or its mailbox in SwiftStateTurns and the adapter"
{ git grep -nE 'func (close|shutdown|stop)(Core|Mailbox|Turns)' "$C" -- Sources/SwiftStateTurns Sources/SwiftStateTreeTransport || true; } | wc -l | tr -d ' '
echo "## D1 a disconnect ends the session's own state, its ticket among it"
f 'private func endSessionOwnState(_ sessionID: SessionID) {' $A
f 'sessionTickets.end(SessionLifeKey(sessionID))' $A
echo "## W1 #1451: the supersede prebuilds JOIN_DENIED only for an unresolved waiter"
f 'let answer = joinWaiters[old].flatMap { $0.result == nil ? $0.attemptEnd?.supersededAnswer : nil }' $A
f 'endedSessions.insert(old)' $A
echo "## W2 the router's two hops: forget the waiter, then answer the failure"
f 'await pending.adapter.forgetFlipWaiter(sessionID, attemptEnd: end)' Sources/SwiftStateTreeTransport/LandRouter.swift
f 'await answerFlipFailure(failure, requestID: pending.requestID, adapter: pending.adapter, sessionID: sessionID, clientID: clientID)' Sources/SwiftStateTreeTransport/LandRouter.swift
f 'await holds.at(.flipFailed)' Sources/SwiftStateTreeTransport/LandRouter.swift
f 'guard let waiter = joinWaiters[sessionID], waiter.attemptEnd === attemptEnd, waiter.result != nil else { return }' $A
echo "## B1 the only parked-join wake is the .joinCallerCancelled INPUT's flowCallerWake; the in-step take is static"
f 'case .joinCallerCancelled:' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
f 'for caller in flagged { flowCallerWake(caller, &turn) }' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
f 'static func takeFailureMail(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
f 'case let .landFailureSubmitted(failure): _ = turn.queue(.landFailure(failure), behind: .land)' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "## B4 a send inside a segment is queued; a query steps at once and returns its answer"
f 'if core.borrows < 0 || core.inSegment {' Sources/SwiftStateTurns/TurnActor.swift
f 'core.queued.push((input, caller, core.scopeEndClock))' Sources/SwiftStateTurns/TurnActor.swift
f '@inlinable public func query(_ query: M.Query) -> M.Answer {' Sources/SwiftStateTurns/TurnActor.swift
f 'let answer = core.stepAnswer(query)' Sources/SwiftStateTurns/TurnActor.swift
echo "## B6c the admission's isLive reads left and closed, not the attempt end's ended flag"
f 'var isLive: Bool { !left && !closed }' $A
f 'var isEnded: Bool { lock.withLock { ended } }' Sources/SwiftStateTreeTransport/JoinTimeout.swift
echo "## B6a the keeper's insert callback carries no player or generation"
f 'inserted: (@Sendable () -> Void)? = nil' Sources/SwiftStateTree/Runtime/LandKeeper.swift
echo "## B7b the generation-guarded close compares the connection generation"
f 'if let generation, sessionQueues[sessionID]?.generation != generation { return }' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
