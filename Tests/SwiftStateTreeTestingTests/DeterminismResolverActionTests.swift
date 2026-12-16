// Tests/SwiftStateTreeTestingTests/DeterminismResolverActionTests.swift
//
// An action with resolvers in the determinism check (#854): its job delivers the action when its
// resolvers end, and a tick land applies it at the next tick after that. The check must neither
// await the job's result (it comes after a tick, so the driver would hang) nor step a keeper
// before its job delivered (one keeper's slower job would move its action a tick later).

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting

@Payload
struct DetFetched: ActionPayload {
    typealias Response = DetAck
    let tag: String
}

@PlainData
struct DetFetchOutput: ResolverOutput, Equatable {
    let value: Int
}

@PlainData
struct DetFetch: Resolver {
    typealias Dependencies = NoServices
    func resolve(_ deps: NoServices) async throws -> DetFetchOutput { DetFetchOutput(value: 7) }
}

struct DetFetchFailed: Error {}

@PlainData
struct DetFailingFetch: Resolver {
    typealias Dependencies = NoServices
    func resolve(_ deps: NoServices) async throws -> DetFetchOutput { throw DetFetchFailed() }
}

/// A gate whose wait ends on its own: when opened, or after `testHangBound`. A hold that waits
/// on it can't hang the run when a regression never opens it; the test fails on the result
/// instead. (`TestGate.arrive` ignores cancellation, so a suite's time limit reports such a
/// hang but doesn't end it.)
final class DetBoundedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextID = 0

    func open() {
        let resumed: [CheckedContinuation<Bool, Never>] = lock.withLock {
            isOpen = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        resumed.forEach { $0.resume(returning: true) }
    }

    /// True when opened; false when the bound ran out first.
    func wait() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let id: Int? = lock.withLock {
                if isOpen { return nil }
                defer { nextID += 1 }
                waiters[nextID] = continuation
                return nextID
            }
            guard let id else {
                continuation.resume(returning: true)
                return
            }
            Task {
                try? await safeTaskSleep(for: testHangBound)
                self.lock.withLock { self.waiters.removeValue(forKey: id) }?.resume(returning: false)
            }
        }
    }
}

/// Notes the tick each keeper's fetched action applied at. A sink: the check's keepers are live.
final class DetAppliedTicks: LandSinkService, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: [Int64] = []
    func note(_ tick: Int64) { lock.withLock { ticks.append(tick) } }
    var all: [Int64] { lock.withLock { ticks } }
}

func detResolverLand() -> LandDefinition<DetState> {
    Land("determinism-resolver", using: DetState.self) {
        Rules {
            HandleAction(DetFetched.self).prepare { _, _, _ in DetFetch() } apply: { state, action, fetched, ctx in
                ctx.services.get(DetAppliedTicks.self)?.note(ctx.tickId ?? -1)
                state.log.append("\(action.tag):\(fetched?.value ?? -1)@\(ctx.tickId ?? -1)")
                return DetAck(count: state.counter, at: 0)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

@Suite("DeterminismCheck resolver actions", .timeLimit(.minutes(2)))
struct DeterminismResolverActionTests {
    @Test("A's job completes only once the driver waits for it: it still applies at tick 0")
    func jobCompletesInsideTheWait() async throws {
        let applied = DetAppliedTicks()
        var services = LandServices()
        services.register(applied, as: DetAppliedTicks.self)
        let definition = detResolverLand()
        let gate = DetBoundedGate()
        let openedInTime = Mutex<Bool?>(nil)
        var made = 0
        try await DeterminismCheck.check(
            definition, script: [.join("p1"), .action("p1", DetFetched(tag: "f")), .ticks(2)], ticks: 2,
            sessions: 1, trace: nil, environment: [:]
        ) { landID in
            made += 1
            let keeper = LandKeeper(
                definition: definition, initialState: DetState(), services: services,
                autoStartLoops: false, enableLoopPhaseOffset: false, landID: landID
            )
            if made == 1 {
                // A: the job's completion waits until the driver's wait for it starts. Without
                // that wait (or its hold), the gate opens only when its bound runs out, and the
                // test fails on `openedInTime` instead of hanging.
                await keeper.installHolds { point in
                    switch point {
                    case .waitForActionJobs: gate.open()
                    case .actionComplete:
                        let opened = await gate.wait()
                        openedInTime.withLock { $0 = opened }
                    default: break
                    }
                }
            }
            return keeper
        }
        #expect(made == 3)
        #expect(openedInTime.withLock { $0 } == true, "the driver's wait opened A's gate")
        // The tick after the script's join: on the join flow the join took tick 0.
        #expect(applied.all == Array(repeating: detJoinTicks, count: 3))
    }

    @Test("A land destroyed during the script fails the check instead of comparing its last state")
    func destroyedLandFails() async throws {
        let definition = Land("determinism-destroyed", using: DetState.self) {
            Rules {
                HandleAction(DetBump.self) { state, _, _ in DetAck(count: state.counter, at: 0) }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
                DestroyWhenEmpty(after: .milliseconds(1))
            }
        }
        do {
            // The action after the leave gives the driver a wait before the tick. Each keeper's
            // destroy timer is held until that wait, so the action's intake runs before the
            // destruction on both keepers; the wait then holds until the destruction started.
            try await DeterminismCheck.check(
                definition, script: [.join("p1"), .leave("p1"), .action("p1", DetBump(tag: "late")), .ticks(1)],
                ticks: 1, sessions: 1, trace: nil, environment: [:]
            ) { landID in
                let clock = HeldTurnClock()
                let keeper = KeeperTurnClock.$forNewKeepers.withValue(clock) {
                    LandKeeper(
                        definition: definition, initialState: DetState(),
                        autoStartLoops: false, enableLoopPhaseOffset: false, landID: landID
                    )
                }
                await keeper.installHolds { [weak keeper] point in
                    guard point == .waitForActionJobs, let keeper else { return }
                    guard let deadline = await keeper.destroyDeadlineForTesting() else {
                        Issue.record("The scripted leave did not arm destruction")
                        return
                    }
                    clock.advance(to: deadline)
                    await keeper.waitUntilDrainStartedForTesting()
                }
                return keeper
            }
            Issue.record("expected landFailed")
        } catch let DeterminismFailure.landFailed(run, reason) {
            #expect(run == "A")
            #expect(reason.hasPrefix("the land was destroyed"))
        }
    }

    @Test("A's job is held until B's has completed: both still apply at tick 0, and nothing hangs")
    func slowerJobOnOneKeeper() async throws {
        let applied = DetAppliedTicks()
        var services = LandServices()
        services.register(applied, as: DetAppliedTicks.self)
        let definition = detResolverLand()
        let gate = TestGate()
        var made = 0
        try await DeterminismCheck.check(
            definition, script: [.join("p1"), .action("p1", DetFetched(tag: "f")), .ticks(2)], ticks: 2,
            sessions: 1, trace: nil, environment: [:]
        ) { landID in
            made += 1
            let keeper = LandKeeper(
                definition: definition, initialState: DetState(), services: services,
                autoStartLoops: false, enableLoopPhaseOffset: false, landID: landID
            )
            switch made {
            case 1:
                // A: the job's completion waits until B's has started.
                await keeper.installHolds { point in
                    if point == .actionComplete { await gate.arrive() }
                }
            case 2:
                // B: its completion lets A's through.
                await keeper.installHolds { point in
                    if point == .actionComplete { gate.open() }
                }
            default:
                break
            }
            return keeper
        }
        #expect(made == 3)
        #expect(applied.all == Array(repeating: detJoinTicks, count: 3))
    }
}
