#!/usr/bin/env bash
# B3-3d plan rev 4 (Main's "B3-3d rev 2"), probe P6: the entry rule, the mailboxes, the
# admission's writes and the join end's undo paths, git grep only, no build.
# Usage: bash P6-rev4.sh [commit]
set -euo pipefail
C="${1:-5b00f8604}"
g() { git grep -n "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
A=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## E1 the adapter's machine holds no keeper: no 'keeper' outside comments in AdapterMachine*.swift (count)"
git grep -h "keeper" "$C" -- 'Sources/SwiftStateTreeTransport/AdapterMachine*.swift' | grep -v '^\s*//' | grep -c 'keeper' || true
echo "## E2 the adapter core's effects run after the step, async; its one output is the lag pass"
g 'package nonisolated func perform(_ effect: AdapterMachine.Effect) async' Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
g "case .lagViewNeeded(let epoch): runSyncLagTimerPass" Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
echo "## E3 every synchronous keeper call in the adapter (assumeIsolated or nonisolated)"
g 'keeper.assumeIsolated' $A
g 'keeper.hasPeriodicSync\|keeper.notePendingFailure\|keeper.installEntryNoticeSink\|keeper.makeJoin' $A
echo "## E4 the two that step the keeper are a flow worker's acts"
f 'in the adapter'"'"'s segment: a flow worker'"'"'s act' $A
g 'keeperSyncTurnNow(\|keeperSyncTurnTicket(' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift Sources/SwiftStateTreeTransport/AdapterFlows*.swift
echo "## E5 the refusal enters no keeper core: it notes and closes the gate"
g 'func refuseNestedQuery(through entry: String, closing gate: any LandKeeperTransport) ->' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
g 'let reported = sentinel.noteRefusal(through: entry)' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
g 'sentinel.closeGate(gate, for: reported)' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
echo "## E6 the guard: a query stops only in a step or a read of the adapter's own core"
g 'case .query: stops = core.isStepping || core.isReading' $A
echo "## E7 a keeper step already queries the idle adapter core: the in-turn sync's lag commit"
g 'lagQuery("applySyncLag\|\.lagCommit(' $A
g 'lagQuery("endSyncLag", .lagEnd' $A
echo "## E8 submitSyncStream steps the keeper core; the player's last-session clear submits one outside a turn"
f 'sendNoted(.syncStreamDraft(drafts, outsideTurn: outsideTurn))' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
f 'recordSyncStreamClear(playerID, outsideTurn: true)' $A
f 'clearPlayerStateIfLastSession(' $A
echo "## M1 the mailboxes: the adapter's capacity, the keeper's default, refusal when full"
g 'mailboxCapacity: LandTurnCoreLimits.queueLimit' $A
g 'mailboxCapacity: Int = 8' Sources/SwiftStateTurns/TurnCore.swift
g 'refusals += 1' Sources/SwiftStateTurns/TurnMailbox.swift
g 'guard let needsWake = mailbox.append(mail) else { return false }' Sources/SwiftStateTurns/TurnActor.swift
g 'core.mailBudget = mailbox.capacity' Sources/SwiftStateTurns/TurnActor.swift
g '_ = liveTurns.post(.landFailure(failure))' Sources/SwiftStateTree/Runtime/LandKeeper.swift
g 'Every mail is a land failure' Sources/SwiftStateTree/Runtime/LandKeeper.swift
echo "## A1 the in-step admission: a live started attempt, else .notAdmitted before any write"
g 'guard let expected = joinAttempts\[sessionID\], expected.state == .started, expected.isLive else { return .notAdmitted }' $A
g 'joinAttempts\[sessionID\]?.state = .admitted(entryGeneration)' $A
echo "## A2 the join end's bind writes after the admission's (registerPlayer again, client, connection generation)"
g 'membershipCoordinator.registerClient(sessionID: sessionID, clientID: pending.clientID)' $A
g 'if let generation = plan.acceptedByTransport { connectionGenerations\[sessionID\] = generation }' $A
echo "## U1 the closed-connection undo and its post-leave clear; the session end's lag query"
g 'func joinEndUndoClosed\|func joinEndClearPlayer\|func endSessionOwnState' $A
g '_ = lagQuery("endSyncLag", .lagEnd(sessionID))' $A
g 'return JoinEndFollowUp(undoMapping: mapped, undoClosed: true)' $A
echo "## U2 abandonJoining keeps the connection and doesn't clear memberJoinAttempts"
g 'private func abandonJoining(sessionID: SessionID)' $A
g 'memberJoinAttempts.removeValue(forKey: sessionID)' $A
echo "## T1 the transport mapping today: the end chain's transport link and undo"
g 'let mapping = await webSocketTransport.mapSession' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
g 'await webSocketTransport.unregisterSession' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "## K1 makeJoin's parameters"
g 'nonisolated func makeJoin(' Sources/SwiftStateTree/Runtime/AdapterKeeperPort.swift
g 'attemptEnded: (@Sendable () -> Bool)?,' Sources/SwiftStateTree/Runtime/AdapterKeeperPort.swift
