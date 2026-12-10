// Probe P-B3-3 (#546 B3 plan rev 2): run once as a throwaway test in SwiftStateTurnsTests
// (`ZZB3LaneProbe.swift`), then deleted; the `.out` says where and how.
// A lane as an instance-owned lock with no engine change (Code-1's shape, 2026-12-10):
// - the lane link (`.validate`, `acquires: "lane"`) takes the lane or joins its FIFO queue;
// - a gate re-checks `owner == me` and parks on the instance's own key (`lane#<ticket>`);
// - every exit's `flowReleaseAcquired` writes plain data (owner cleared, `freed += 1`, or the
//   ticket leaves the queue): an outbox, no turn;
// - the host drains it after every engine entry, sequentially, with the turn it holds: the
//   oldest waiter becomes the owner before its key is released (`flowRelease(where:)`).
// Cases: (A) contend and park; (B) the exit frees, the oldest waiter is handed the lane and
// resumes; (C) a queued waiter cancelled while parked leaves the queue through its acquire's
// release; (D) a stale wake re-parks; (E) the join's waits (lane, flip) all come before the
// commit link and the flow builds.

import Foundation
import SwiftStateTurns
import Testing

final class B3LaneFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Set<InputID> = []
    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }
    func isCancelled(_ caller: InputID) -> Bool { lock.withLock { cancelled.contains(caller) } }
}

struct B3LaneWork: Sendable {
    let seam: FlowSeam
    let ticket: Int
}

@PlainData
@TurnMachine
struct B3LaneProbe: FlowHost {
    enum Input: Sendable {
        case begin(ticket: Int)
        case result(FlowSeam, Int)
        case resume(FlowInstanceID)
        case timer(FlowInstanceID, at: TurnInstant)
        case wake(InputID)
        /// The flip's event for `ticket` (stands in for the keeper's flip): releases `flip#t`.
        case flip(Int)
        /// A wake of `lane#t` with no handoff: a stale wake.
        case spurious(Int)
        case end
    }

    typealias Effect = B3LaneWork
    typealias Output = Never
    typealias Key = String
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = B3LaneFlags

    var flows: FlowTable<B3LaneProbe> = FlowTable()
    var owner: Int? = nil
    var queue: [Int] = []
    /// Instance → ticket: a link can't name its instance, so the begin binds it.
    var ticketOf: [UInt64: Int] = [:]
    /// The outbox: lanes freed by exits, not yet drained.
    var freed: Int = 0
    var drains: Int = 0
    var log: [String] = []

    func inputPolicy(for input: Input) -> InputPolicy<String> {
        switch input {
        case .begin: .normal(waitsFor: nil, belongsTo: nil)
        default: .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<B3LaneProbe>) {
        switch input {
        case .begin(let ticket):
            let predicted = flows.nextInstance + 1
            ticketOf[predicted] = ticket
            flowBegin(0, caller: turn.input, value: ticket, &turn)
            log.append("begin t\(ticket) as f\(predicted) (nextInstance now \(flows.nextInstance))")
        case .result(let seam, let value): flowResult(seam, .success(value), &turn)
        case .resume(let id): flowResume(id, &turn)
        case .timer(let id, let at): flowTimer(id, at: at, &turn)
        case .wake(let caller): flowCallerWake(caller, &turn)
        case .flip(let ticket): flowRelease(where: { $0 == "flip#\(ticket)" }, &turn)
        case .spurious(let ticket):
            log.append("spurious wake t\(ticket)")
            flowRelease(where: { $0 == "lane#\(ticket)" }, &turn)
        case .end: flowEndAll(&turn)
        }
        drain(&turn)
    }

    /// The host's drain after an engine entry: sequential, not nested in the exit.
    mutating func drain(_ turn: inout Turn<B3LaneProbe>) {
        while freed > 0 {
            freed -= 1
            drains += 1
            guard owner == nil, !queue.isEmpty else { log.append("drain: lane free, no waiter"); continue }
            let next = queue.removeFirst()
            owner = next
            log.append("drain: hand lane to t\(next), release lane#\(next)")
            flowRelease(where: { $0 == "lane#\(next)" }, &turn)
        }
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<B3LaneProbe>, _ why: WaitEnd, _ turn: inout Turn<B3LaneProbe>) {
        _ = flowWaitEnded(ended, why, &turn)
        drain(&turn)
    }

    static let definitions: [FlowDefinition<B3LaneProbe>] = [
        B3LaneProbe.flow("b3join", call: Int.self)
            .validate("lane", yields: Int.self, acquires: "lane") { model, _ -> FlowVerdict<Bool> in
                .accept(model.owner == nil)
            } apply: { model, ticket, free in
                if free { model.owner = ticket } else { model.queue.append(ticket) }
                model.log.append("lane link t\(ticket): \(free ? "owner" : "queued \(model.queue)")")
                return ticket
            }
            .gate("laneWait", yields: Int.self, maxRuns: 4) { model, ticket, wake in
                model.owner == ticket ? .open(ticket) : .wait("lane#\(ticket)")
            }
            .gate("flip", yields: Int.self, maxRuns: 2) { _, gated, wake in
                wake.isFirst ? .wait("flip#\(gated.value)") : .open(gated.value)
            }
            .prepare("join", resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, gated in
                gated.value
            } run: { ticket, _ in ticket } validate: { _, _ -> FlowVerdict<Void> in
                .accept(())
            } apply: { model, ticket, _ in
                model.log.append("joined t\(ticket)")
                return ticket
            }
            .onDrain { _, _ in .refused(CancellationError()) }
            .onSuperseded { _, _ in .refused(CancellationError()) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .acquires("lane")
            .end().definition,
    ]

    static func flowDefinitions(_: B3LaneFlags) -> [FlowDefinition<B3LaneProbe>] { definitions }
    static func flowKey(_ instance: FlowInstanceID) -> String { "\(instance)" }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> B3LaneWork { B3LaneWork(seam: seam, ticket: call.ask as! Int) }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: B3LaneFlags) -> Bool { false }
    func flowCallerFlag(_ caller: InputID, _ flags: B3LaneFlags) -> Bool { flags.isCancelled(caller) }
    func flowFinalCheck(_: B3LaneFlags) -> String? { nil }
    mutating func flowReleaseAcquired(_ hold: String, of instance: FlowInstanceID) {
        let ticket = ticketOf[instance.raw] ?? -1
        if owner == ticket {
            owner = nil
            freed += 1
            log.append("release \(hold) of t\(ticket): owner cleared, freed=\(freed)")
        } else {
            queue.removeAll { $0 == ticket }
            log.append("release \(hold) of t\(ticket): left the queue \(queue)")
        }
    }
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}

actor B3LaneActor: TurnActor {
    let core: TurnCore<B3LaneProbe>
    nonisolated let fixture: Fixture
    nonisolated let flags: B3LaneFlags

    init() {
        let fixture = Fixture()
        let flags = B3LaneFlags()
        self.fixture = fixture
        self.flags = flags
        core = TurnCore(machine: B3LaneProbe(), behavior: flags, queueLimit: 64, maxReleasesPerBatch: 16,
                        clock: TestClock(fixture: fixture))
        core.onDiagnostic = { fixture.observe($0) }
    }

    @concurrent nonisolated func perform(_ work: B3LaneWork) async -> B3LaneProbe.Input? {
        fixture.open("filed t\(work.ticket)")
        await fixture.wait("work t\(work.ticket)")
        return .result(work.seam, work.ticket)
    }

    func flush(_: consuming [Never]) {}

    var state: String { core.read { "owner=\($0.owner.map { "t\($0)" } ?? "nil") queue=\($0.queue) freed=\($0.freed) drains=\($0.drains) records=\($0.flows.records.count)" } }
    var log: [String] { core.read { $0.log } }
    func caller(of ticket: Int) -> InputID? {
        core.read { m in m.flows.records.first { m.ticketOf[$0.key.raw] == ticket }?.value.caller }
    }
}

@Suite("ZZ P-B3-3 lane lock probe", .timeLimit(.minutes(1)))
struct ZZB3LaneProbe {
    @Test("A-D: contend, exit frees, FIFO handoff, cancelled waiter leaves, stale wake re-parks")
    func laneLock() async throws {
        let actor = B3LaneActor()
        func say(_ s: String) async { print("P-B3-3 \(s) | \(await actor.state)") }

        // (A) Three joins contend for one lane.
        let t1 = Task { try await actor.sendAndWait(.begin(ticket: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }   // t1 parks on flip#1
        await say("A t1 took the lane, parked on its flip")
        let t2 = Task { try await actor.sendAndWait(.begin(ticket: 2), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        let t3 = Task { try await actor.sendAndWait(.begin(ticket: 3), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #3") else { return }
        await say("A t2, t3 queued and parked on lane#2, lane#3")

        // (D) A stale wake of t3: the gate re-checks owner == t3, false, and re-parks.
        await actor.send(.spurious(3))
        guard await actor.fixture.reach("barrier wait #4") else { return }
        await say("D stale wake of t3 re-parked")

        // t1's flip, then its join request returns: t1 commits and exits, freeing the lane.
        await actor.send(.flip(1))
        guard await actor.fixture.reach("filed t1") else { return }
        actor.fixture.open("work t1")
        let r1 = try await t1.value
        guard await actor.fixture.reach("barrier wait #5") else { return }   // t2 woke, parked on flip#2
        await say("B t1 done (\(r1)); oldest waiter t2 handed the lane, resumed, parked on its flip")

        // (C) t3, still queued, is cancelled while parked: it ends before the commit link, and
        // its acquire's release takes it out of the queue.
        let c3 = try #require(await actor.caller(of: 3))
        actor.flags.cancel(c3)
        await actor.send(.wake(c3))
        let r3 = await t3.result
        await say("C t3 cancelled while queued: \(r3)")

        // t2 finishes: the lane frees with nobody waiting.
        await actor.send(.flip(2))
        guard await actor.fixture.reach("filed t2") else { return }
        actor.fixture.open("work t2")
        let r2 = try await t2.value
        await say("B' t2 done (\(r2)); lane free, queue empty")
        for line in await actor.log { print("P-B3-3 log: \(line)") }
        await actor.send(.end)
    }
}
