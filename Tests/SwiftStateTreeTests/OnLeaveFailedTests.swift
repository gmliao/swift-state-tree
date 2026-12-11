// Tests/SwiftStateTreeTests/OnLeaveFailedTests.swift
//
// #1326: a leave whose OnLeave resolvers fail (a throw, or the resolver deadline) still applies.
// `OnLeaveFailed` runs instead of OnLeave when the land declares it; otherwise OnLeave runs with
// no resolver outputs and `ctx.resolverFailure` set. The leave's reply is a separate decision
// (plan `2026-12-12-f4-leave-onto-the-flow.md` §3.1 item 7), so these rows read the state, not
// the reply. A stuck resolver waits on a `TestGate`, never on timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct LeaveFailState: StateNodeProtocol {
    /// "join:<player>", "leave:<player>:<output>:<code>" and "failed:<player>:<code>:<description>"
    /// in the order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct LeaveFailOutput: ResolverOutput {
    let value: Int
}

private struct LeaveFailProfileError: Error, CustomStringConvertible {
    var description: String { "the profile store refused" }
}

/// What a land's OnLeave resolver does, by land ID: throw, or wait on the gate.
private final class LeaveFailBox: @unchecked Sendable {
    let gate = TestGate()
    private let lock = NSLock()
    private var stuck = false

    var waitsOnGate: Bool { get { lock.withLock { stuck } } set { lock.withLock { stuck = newValue } } }
}

private enum LeaveFailBoxes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: LeaveFailBox] = [:]

    static func box(for landID: String) -> LeaveFailBox {
        lock.withLock {
            if let box = boxes[landID] { return box }
            let box = LeaveFailBox()
            boxes[landID] = box
            return box
        }
    }
}

struct LeaveFailResolver: ContextResolver {
    typealias Output = LeaveFailOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveFailOutput {
        let box = LeaveFailBoxes.box(for: ctx.landID)
        if box.waitsOnGate {
            await box.gate.arrive()
            return LeaveFailOutput(value: 1)
        }
        throw LeaveFailProfileError()
    }
}

/// A tickless land whose OnLeave resolver fails, with or without `OnLeaveFailed`.
private func leaveFailDefinition(declaresFailed: Bool) -> LandDefinition<LeaveFailState> {
    Land("leave-fail-test", using: LeaveFailState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
            OnLeave(resolvers: LeaveFailResolver.self) { state, output, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue):\(output?.value ?? -1):\(ctx.resolverFailure?.code ?? "-")")
            }
            if declaresFailed {
                OnLeaveFailed { state, failure, ctx in
                    state.log.append("failed:\(ctx.playerID.rawValue):\(failure.code):\(failure.description)")
                }
            }
        }
    }
}

/// The land through the harness, after p1 joined and left with `metrics`; the leave's reply is
/// ignored (see the file's header).
private func joinedAndLeft(declaresFailed: Bool, metrics: ResolverDeadlineMetrics = ResolverDeadlineMetrics()) async throws -> KeeperTestHarness<LeaveFailState> {
    let land = try await KeeperTestHarness(leaveFailDefinition(declaresFailed: declaresFailed), initialState: LeaveFailState(),
                                           landID: "leave-fail:\(UUID().uuidString)")
    _ = try await land.join("p1", client: "c1")
    await ResolverDeadline.$metricsForTesting.withValue(metrics) {
        _ = try? await land.leave("p1", client: "c1")
    }
    return land
}

/// A raw keeper, for the timeout rows: the harness turns the resolver deadline off, and these
/// rows need it on. p1 joins, then leaves with a 20 ms deadline; the reply is ignored.
private func leftPastTheDeadline(declaresFailed: Bool, _ box: (LeaveFailBox) -> Void) async throws -> LandKeeper<LeaveFailState> {
    let landID = "leave-fail:\(UUID().uuidString)"
    box(LeaveFailBoxes.box(for: landID))
    let keeper = LandKeeper<LeaveFailState>( // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
        definition: leaveFailDefinition(declaresFailed: declaresFailed),
        initialState: LeaveFailState(),
        autoStartLoops: false,
        landID: landID
    )
    try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
    await ResolverDeadline.$overrideForTesting.withValue(.milliseconds(20)) {
        _ = try? await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
    }
    return keeper
}

@Suite("OnLeaveFailed (#1326)", .timeLimit(.minutes(1)))
struct OnLeaveFailedTests {
    @Test("A throwing OnLeave resolver with OnLeaveFailed declared: OnLeaveFailed runs with code \"threw\" and the error's description, and OnLeave doesn't")
    func throwRunsOnLeaveFailed() async throws {
        let land = try await joinedAndLeft(declaresFailed: true)
        #expect(await land.keeper.playerCount() == 0)
        #expect(try await land.state.log == ["join:p1", "failed:p1:threw:the profile store refused"])
    }

    @Test("A throwing OnLeave resolver without OnLeaveFailed: OnLeave runs with no output and ctx.resolverFailure set")
    func throwRunsOnLeaveWithTheFailure() async throws {
        let land = try await joinedAndLeft(declaresFailed: false)
        #expect(await land.keeper.playerCount() == 0)
        #expect(try await land.state.log == ["join:p1", "leave:p1:-1:threw"])
    }

    @Test("An OnLeave resolver past the deadline is handled as a throw, with code \"timeout\" and the fixed description", arguments: [true, false])
    func timeoutRunsTheFailureHandler(declaresFailed: Bool) async throws {
        var gate: TestGate?
        defer { gate?.open() }
        let keeper = try await leftPastTheDeadline(declaresFailed: declaresFailed) { box in
            box.waitsOnGate = true
            gate = box.gate
        }
        let expected = declaresFailed ? "failed:p1:timeout:the resolver deadline passed" : "leave:p1:-1:timeout"
        #expect(await keeper.currentState().log == ["join:p1", expected])
    }

    @Test("Counters: a failed leave counts in onLeaveResolverFailures, not in onLeaveDropped")
    func aFailedLeaveIsCountedAsAFailureNotADrop() async throws {
        let metrics = ResolverDeadlineMetrics()
        _ = try await joinedAndLeft(declaresFailed: true, metrics: metrics)
        #expect(metrics.snapshot.onLeaveResolverFailures == 1)
        #expect(metrics.snapshot.onLeaveDropped == 0)
    }

    @Test("OnLeaveFailed is declared once per land: a second declaration is refused, as OnLeave's is (#796)")
    func onLeaveFailedOncePerLand() {
        let definition = Land("leave-fail-twice", using: LeaveFailState.self) {
            Rules {
                OnLeaveFailed { _, _, _ in }
                OnLeaveFailed { _, _, _ in }
            }
        }
        #expect(definition.duplicateHandlers.contains { $0.kind == "node" && $0.typeName == "OnLeaveFailed" }, "\(definition.duplicateHandlers)")
    }
}
