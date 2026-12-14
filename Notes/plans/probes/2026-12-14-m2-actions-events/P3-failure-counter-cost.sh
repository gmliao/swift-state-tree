#!/usr/bin/env bash
# P3: an answer that doesn't encode, the answers-finished counter, and the calls a core path
# adds (Codex r1 on #1531: M9's encode failure, S6, S4).
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== an answer that doesn't encode: the gate closes and the failure is noted in the segment; the wake is awaited"
grep -n "    func closeAndNoteOutsideTurn(_ failure: LandFailure) {\|        keeper.notePendingFailure(failure)\|        await keeper.submitLandFailure(failure)" "$TA"
echo "== the answers-finished counter and its test wait"
grep -n "    private func noteActionResponseFinished() {\|    func waitForActionResponsesFinishedForTesting(_ count: Int" "$TA"
echo "== sendAndWait: a continuation per call"
grep -n "    @inlinable public func sendAndWait(_ input: M.Input, cancellation: CallerCancellation) async throws -> M.Reply {\|                core.waiters\[id\] = continuation" Sources/SwiftStateTurns/TurnActor.swift
echo "== perform hops off the adapter's executor"
grep -n "    @concurrent package nonisolated func perform(_ effect: AdapterMachine.Effect) async -> AdapterMachine.Input? {" Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
echo "== today's action path: the awaits before the handler returns"
grep -n "            switch try await keeper.submitAction(\|            await recordProfiling(startTime: handleStart, operation: .handle)" "$TA"
