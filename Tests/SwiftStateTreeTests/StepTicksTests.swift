// Tests/SwiftStateTreeTests/StepTicksTests.swift
//
// #954 5c: `LandKeeper.stepTicks(until:maxTicks:)`, the way to await a call that needs a tick on
// a land whose loops are off. A join on a tick land commits at the land's next tick, so awaited
// alone it never returns there; `stepTicks` steps that tick, and past its limit throws instead of
// hanging.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct StepTicksState: StateNodeProtocol {
    @Sync(.broadcast) var joined: [String] = []
    @Sync(.broadcast) var ticks: Int = 0
    @Sync(.broadcast) var left: [String] = []
}

private func stepTicksLand(tick: Bool) -> LandDefinition<StepTicksState> {
    if tick {
        return Land("step-ticks", using: StepTicksState.self) {
            Rules {
                OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) }
                OnLeave { state, ctx in state.left.append(ctx.playerID.rawValue) }
            }
            Lifetime { Tick(every: .seconds(3600)) { state, _ in state.ticks += 1 } }
        }
    }
    return Land("step-ticks", using: StepTicksState.self) {
        Rules {
            OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) }
        }
    }
}

private func stepTicksKeeper(tick: Bool) async -> LandKeeper<StepTicksState> {
    let keeper = LandKeeper<StepTicksState>(
        definition: stepTicksLand(tick: tick), initialState: StepTicksState(),
        autoStartLoops: false, landID: "step-ticks:\(UUID().uuidString)"
    )
    await keeper.awaitInitialization()
    return keeper
}

@Suite("stepTicks drives a manually stepped land's calls that need a tick (#954 5c)", .timeLimit(.minutes(2)))
struct StepTicksTests {
    @Test("the premise: on a tick land with loops off, a join awaited alone isn't answered")
    func joinAloneWaitsForATick() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        let join = Task { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the join never reached its tick")
        #expect(await keeper.playerCount() == 0, "the join committed without a tick")
        await keeper.stepTickOnce()
        try await join.value
        #expect(await keeper.playerCount() == 1)
        await keeper.forceShutdown()
    }

    @Test("a join on a tick land is answered after the tick it needs; the land ran that one tick")
    func joinIsAnsweredAfterItsTick() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        try await keeper.stepTicks {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
        }
        let state = await keeper.currentState()
        #expect(state.joined == ["p1"])
        #expect(state.ticks == 1, "one tick for the join, got \(state.ticks)")
        await keeper.forceShutdown()
    }

    @Test("stepTicks answers only after its own wait for a join was withdrawn: a read right after it finds no waiter", arguments: [false, true])
    func answersAfterItsWaitWasWithdrawn(tick: Bool) async throws {
        // A wait the stepper left behind is withdrawn by a cancel hop that races the read, so one
        // call shows it only sometimes (a few calls in a hundred when the stepper answered before
        // withdrawing it): a thousand calls, each read at once, showed it on 5 runs of 5 (fifty and a hundred, on 4). Only the
        // waiter is read: a cancel's flag lives until its hop runs, as on every `.cancelsCall` call.
        // The row's subject is the withdrawn wait, not the tick count, so each call is bounded by
        // its answer (the hang bound is only a backstop), not by `stepTicks`' 16-tick default,
        // which one call of a thousand ran out of once under full-suite load (#1502; unloaded,
        // a call steps at most one tick, none on the tickless land).
        let keeper = await stepTicksKeeper(tick: tick)
        var left: [String] = []
        for n in 1...1000 {
            try await keeper.stepTicks(until: { // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#954 F2)
                try await keeper.join(playerID: PlayerID("p\(n)"), clientID: ClientID("c\(n)"), sessionID: SessionID("s\(n)")) // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#954 F2)
            }, maxTicks: .max, within: testHangBound)
            let tables = await keeper.testPort.barrierTables()
            if tables.waiters != 0 { left.append("join \(n): \(tables.waiters) waiters") }
        }
        #expect(left.isEmpty, "the stepper's wait was left: \(left.prefix(5))")
        await keeper.forceShutdown()
    }

    @Test("a takeover is answered: the kicked session's leave waits for a tick, and the join parked behind it counts as a join that waits for one")
    func takeoverIsAnswered() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        try await keeper.stepTicks {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#954 F2)
        }
        try await keeper.stepTicks(until: { // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#954 F2)
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c2"), sessionID: SessionID("s2")) // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#954 F2)
        }, within: .seconds(10))
        let state = await keeper.currentState()
        #expect(state.left == ["p1"], "the kicked session's OnLeave: \(state.left)")
        #expect(state.joined == ["p1", "p1"], "\(state.joined)")
        await keeper.forceShutdown()
    }

    @Test("joins awaited one after another each take their own tick")
    func sequentialJoinsTakeATickEach() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        try await keeper.stepTicks {
            for n in 1...3 {
                try await keeper.join(playerID: PlayerID("p\(n)"), clientID: ClientID("c\(n)"), sessionID: SessionID("s\(n)"))
            }
        }
        let state = await keeper.currentState()
        #expect(state.joined == ["p1", "p2", "p3"])
        #expect(state.ticks == 3, "a tick per join, got \(state.ticks)")
        await keeper.forceShutdown()
    }

    @Test("a join on a tickless land is answered in its own step: nothing is stepped")
    func ticklessJoinStepsNothing() async throws {
        let keeper = await stepTicksKeeper(tick: false)
        try await keeper.stepTicks {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
        }
        #expect(await keeper.currentState().joined == ["p1"])
        await keeper.forceShutdown()
    }

    /// The deadline's own act is the observed event: the operation is cancelled (its handler
    /// ran), not waited for. No elapsed check (#1602: a `< 10 s` bound on a 200 ms deadline
    /// measured 20.8 s on a loaded runner): a stepper that ignores the deadline never returns,
    /// which the suite's time limit reports; one that throws without cancelling fails at the count.
    @Test("an operation that never waits for a tick throws notAnswered at its deadline, steps no tick, and is cancelled")
    func neverAnsweredThrowsAtTheDeadline() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        let gate = TestGate()
        defer { gate.open() }
        let cancels = StepTicksCancelCount()
        await #expect(throws: ManualTickError.notAnswered(afterTicks: 0)) {
            try await keeper.stepTicks(until: {
                try await withTaskCancellationHandler {
                    await gate.arrive()
                    try Task.checkCancellation()
                } onCancel: {
                    cancels.note()
                    gate.open()
                }
            }, within: .milliseconds(200))
        }
        // The operation reached its gate, inside its handler: a cancel sent before then ran the
        // handler at its install, so the count is settled here.
        #expect(await gate.waitForArrivals(1), "the operation never started")
        #expect(cancels.count == 1, "the deadline threw without cancelling the operation")
        #expect(await keeper.currentState().ticks == 0, "a tick was stepped with no join waiting")
        await keeper.forceShutdown()
    }

    /// #1333 (Review nit on #1314 r5): the caller's cancel is seen at once, not when the race
    /// between the call and a join waiting for a tick ends (the call, or the rest of `within:`).
    /// Unfixed, the cancel waits out the 30 s deadline, whose path throws `notAnswered`, not
    /// `CancellationError`: the row fails at its throw check, inside the suite's limit. The error's
    /// kind names who cancelled; no elapsed check (#1602).
    @Test("cancelling the caller with no join pending returns promptly with CancellationError")
    func cancelledCallerReturnsPromptly() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        let gate = TestGate()
        defer { gate.open() }
        let cancels = StepTicksCancelCount()
        let caller = Task {
            try await keeper.stepTicks(until: { // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#1333)
                try await withTaskCancellationHandler {
                    await gate.arrive()
                    try Task.checkCancellation()
                } onCancel: {
                    cancels.note()
                    gate.open()
                }
            }, within: .seconds(30))
        }
        #expect(await gate.waitForArrivals(1), "the operation never started")
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        // The caller's cancel path awaits the call, so the handler has run by its answer.
        #expect(cancels.count == 1, "the caller's cancel didn't reach the operation")
        #expect(await keeper.currentState().ticks == 0, "a tick was stepped with no join waiting")
        await keeper.forceShutdown()
    }

    /// #1340 after F2: a cancelled caller's answer, like an answered one's, goes out only after
    /// the stepper's wait for a join was withdrawn. A wait left behind is withdrawn by a cancel
    /// hop that races the read, so one call shows it only sometimes: a thousand calls, each read
    /// at once, as in `answersAfterItsWaitWasWithdrawn` (a hundred showed it on 2 runs of 4).
    @Test("a cancelled stepTicks answers only after its own wait for a join was withdrawn: a read right after it finds no waiter")
    func cancelledCallerLeavesNoWait() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        var left: [String] = []
        for n in 1...1000 {
            let gate = TestGate()
            let caller = Task {
                try await keeper.stepTicks(until: { // keeper-entry: allow the row pins LandKeeper.stepTicks itself (#1333)
                    try await withTaskCancellationHandler {
                        await gate.arrive()
                        try Task.checkCancellation()
                    } onCancel: {
                        gate.open()
                    }
                }, within: .seconds(30))
            }
            #expect(await gate.waitForArrivals(1), "call \(n): the operation never started")
            caller.cancel()
            await #expect(throws: CancellationError.self) { try await caller.value }
            let tables = await keeper.testPort.barrierTables()
            if tables.waiters != 0 { left.append("call \(n): \(tables.waiters) waiters") }
            gate.open()
        }
        #expect(left.isEmpty, "the stepper's wait was left after a cancel: \(left.prefix(5))")
        await keeper.forceShutdown()
    }

    @Test("joins that need more ticks than maxTicks throw notAnswered after maxTicks ticks")
    func pastMaxTicksThrows() async throws {
        let keeper = await stepTicksKeeper(tick: true)
        await #expect(throws: ManualTickError.notAnswered(afterTicks: 2)) {
            try await keeper.stepTicks(until: {
                for n in 1...3 {
                    try await keeper.join(playerID: PlayerID("p\(n)"), clientID: ClientID("c\(n)"), sessionID: SessionID("s\(n)"))
                }
            }, maxTicks: 2)
        }
        #expect(await keeper.currentState().ticks == 2)
        await keeper.forceShutdown()
    }
}

/// Counts an operation's cancel handler runs, synchronously (a handler can't await).
private final class StepTicksCancelCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func note() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
