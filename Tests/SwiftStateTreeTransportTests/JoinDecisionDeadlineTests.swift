// P11 (#1625 PR C): a join's decision, taken from the keeper's answer at the adapter's own
// entry (PR B), keeps the deadline the admission armed. The answer arrives while the session is
// still joining; its receipt arms and cancels nothing, so the timeout fires at the original
// instant and wins over a later flip, and a flip before it cancels the one arm and wins.
// The stale timeout delivered after a flip is pinned elsewhere (TransportAdapterJoinFlipTests,
// RoutedJoinSupersededTests: a captured `flipTimeoutForTesting` run after the flip does nothing),
// and a decision inside a keeper borrow is caught by the standing check (NestedEntryRetirementTests,
// `noNestedEntryEmitsAnOutput`).

#if DEBUG  // the adapter's trace (`adapterTraceForTesting`) exists in debug builds only
import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting
@testable import SwiftStateTurns
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// A tickless land on an adapter driven by a held clock, the flip held, and the join's answer
/// held before its post (`.joinAnswerStep`), so the test places the answer's receipt, the flip
/// and the deadline on one clock.
private struct DecisionDeadlineFixture {
    static let flipTimeout: Duration = .seconds(20)

    let harness: AdapterTestHarness<FlipTimeoutClockState>
    let transport: UntypedPayloadTransport
    let clock: HeldTurnClock
    let answer: TestGate
    let trace: BorrowTrace
    var keeper: LandKeeper<FlipTimeoutClockState> { harness.land.keeper }
    var adapter: TransportAdapter { harness.adapter }

    init() async throws {
        let definition = Land("join-decision-deadline", using: FlipTimeoutClockState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let clock = HeldTurnClock()
        let transport = UntypedPayloadTransport()
        let answer = TestGate()
        self.answer = answer
        trace = BorrowTrace()
        self.clock = clock
        self.transport = transport
        harness = try await AdapterTestHarness(
            definition, initialState: FlipTimeoutClockState(), transport: transport,
            adapterOptions: AdapterTestOptions(clock: clock)
        ) { adapter in
            await adapter.setJoinFlipHeldForTesting(true)
            await adapter.setJoinFlipLimitsForTesting(timeout: Self.flipTimeout, budget: nil)
            await adapter.installHolds(
                HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await answer.arrive() }.hook
            )
        }
        await adapter.traceBorrows(trace)
    }

    func settle() async -> Bool {
        if case .settled = await FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter)).settle() { return true }
        return false
    }

    /// What the transport sent from `index` on, in order: "joinResponse", "firstSync", "diff",
    /// "noChange", "event" or "other" (json encoding; one session).
    func kinds(from index: Int) async -> [String] {
        let decoder = JSONDecoder()
        return await transport.sent.dropFirst(index).map { data in
            if let message = try? decoder.decode(TransportMessage.self, from: data) {
                switch message.kind {
                case .joinResponse: return "joinResponse"
                case .event: return "event"
                default: return "other"
                }
            }
            if let update = try? decoder.decode(StateUpdate.self, from: data) {
                switch update {
                case .noChange: return "noChange"
                case .firstSync: return "firstSync"
                case .diff: return "diff"
                }
            }
            return "other"
        }
    }

    /// The decisions of the keeper's answers the adapter delivered: on its own entries, and inside
    /// another member's borrow.
    var decisions: (own: Int, nested: Int) {
        (trace.delivered("decideJoinAnswer", nested: false), trace.delivered("decideJoinAnswer", nested: true))
    }
}

@Suite("P11: a join's decision keeps the deadline its admission armed (#1625 PR C)")
struct JoinDecisionDeadlineTests {
    /// Arm at `start` (due `start + 20`). The answer is held until `start + 6`, then received and
    /// decided at the adapter's own entry while the session is still joining: no arm, no cancel.
    /// `timeoutFirst`: the clock reaches the due instant (the timeout fails the join), and the
    /// flip released at `start + 21` sends nothing. Otherwise the flip at `start + 9` cancels the
    /// one arm and wins, and the due instant fires nothing.
    /// Mutant: re-arm the waiter's timeout at the decision (a new arm due `start + 26`): the trace
    /// shows the second arm, and in `timeoutFirst` the due instant fails nothing.
    @Test("the answer's receipt keeps the armed deadline; timeout and flip each win in their order", .callsOnly("the decideJoinAnswer trace, a calls-only function; by mail: MailedBudgetTests › budgetRunsOut"), arguments: [true, false])
    func theReceiptKeepsTheDeadline(timeoutFirst: Bool) async throws {
        let f = try await DecisionDeadlineFixture()
        defer { f.answer.open() }
        let start = f.clock.now
        let due = start + DecisionDeadlineFixture.flipTimeout
        let join = f.harness.begin(join: "p1", session: "s1")
        guard await f.clock.waitForSleep(until: due) else {
            Issue.record("no flip timeout was armed due 20 after the admission")
            await f.keeper.forceShutdown()
            return
        }
        try #require(await f.answer.waitForArrivals(1, within: testHangBound), "the answer never reached its hold")
        guard f.trace.flipTimers.count == 1, let arm = f.trace.flipTimers.first?.arm else {
            Issue.record("expected one arm at the admission: \(f.trace.flipTimers)")
            await f.keeper.forceShutdown()
            return
        }
        #expect(f.trace.flipTimers == [.init(arm: arm, due: due)])
        #expect(f.decisions == (0, 0), "a decision before the answer's post")

        // The answer's receipt, still joining, before the deadline.
        f.clock.move(to: start + .seconds(6))
        f.answer.open()
        try #require(await f.settle(), "the answer's decision never settled")
        #expect(f.decisions == (1, 0), "one decision, on the adapter's own entry: \(f.decisions)")
        #expect(await f.adapter.isJoiningInTurn(SessionID("s1")), "the decision ended the join before its flip")
        #expect(f.trace.flipTimers == [.init(arm: arm, due: due)], "the answer's receipt moved the deadline: \(f.trace.flipTimers)")
        #expect(await f.adapter.pendingWork(.timers) == 1)
        let sendsBeforeFlip = await f.transport.sends

        if timeoutFirst {
            f.clock.advance(to: due)
            guard await withinHangBound({ _ = try? await join.reply }) else {
                Issue.record("the join never ended at its deadline (the timeout was re-armed later)")
                await f.keeper.forceShutdown()
                return
            }
            await #expect(throws: JoinFlipError.timeout) { try await join.reply }
            #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1)
            f.clock.move(to: start + .seconds(21))
            await f.adapter.setJoinFlipHeldForTesting(false)
            try #require(await f.settle(), "the late flip never settled")
            let late = await f.kinds(from: sendsBeforeFlip)
            #expect(!late.contains("joinResponse") && !late.contains("firstSync"), "a timed-out join got its success pair: \(late)")
        } else {
            f.clock.move(to: start + .seconds(9))
            await f.adapter.setJoinFlipHeldForTesting(false)
            _ = try await join.reply
            #expect(f.trace.flipTimers == [.init(arm: arm, due: due), .init(arm: arm, due: nil)], "the flip didn't cancel the one arm: \(f.trace.flipTimers)")
            let pair = await f.kinds(from: sendsBeforeFlip)
            #expect(Array(pair.prefix(2)) == ["joinResponse", "firstSync"], "the flip's success pair: \(pair)")
            #expect(pair.filter { $0 == "joinResponse" }.count == 1, "\(pair)")
            f.clock.advance(to: due)
            try #require(await f.settle())
            #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil, "the deadline fired after the flip won")
        }
        await f.keeper.forceShutdown()
    }
}
#endif
