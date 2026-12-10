// Probe P-B3-4 (#546 B3 plan rev 3): run once as a throwaway test in SwiftStateTurnsTests
// (`ZZB3EpilogueProbe.swift`), then deleted; the `.out` says where and how.
// Review's round 2 MF1 on #1249: rev 2 drained freed lanes after a listed set of engine
// entries, and the list missed `flowAbandoned` (a request's deadline). This probe is P-B3-3's
// lock with a 5 s deadline on the join's request and one switch:
// - `epilogue: false` (rev 2): the drain runs at the end of `handle` and `handleWaitEnded` only;
// - `epilogue: true` (rev 3): the drain runs at the end of every machine hook that has a turn
//   (`handle`, `handleAbandoned`, `handleLateResult`, `handleWaitEnded`, `handleMail`), and
//   loops until nothing is freed.
// Case: t1 owns the lane and its join request passes its deadline; t2 is queued behind it. With
// no other input, rev 2 leaves the lane freed and t2 parked (a lost wakeup); rev 3 hands the
// lane to t2, which resumes.

import Foundation
import SwiftStateTurns
import Testing

final class B3EpiFlags: @unchecked Sendable {
    let epilogue: Bool
    init(epilogue: Bool) { self.epilogue = epilogue }
    private let lock = NSLock()
    private var cancelled: Set<InputID> = []
    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }
    func isCancelled(_ caller: InputID) -> Bool { lock.withLock { cancelled.contains(caller) } }
}

struct B3EpiWork: Sendable {
    let seam: FlowSeam
    let ticket: Int
}

@PlainData
@TurnMachine
struct B3EpiProbe: FlowHost {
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

    typealias Effect = B3EpiWork
    typealias Output = Never
    typealias Key = String
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = B3EpiFlags

    var flows: FlowTable<B3EpiProbe> = FlowTable()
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

    mutating func handle(_ input: Input, _ turn: inout Turn<B3EpiProbe>) {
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

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<B3EpiProbe>) {
        let owned = flowAbandoned(request, why, &turn)
        log.append("abandoned \(why) (flow's: \(owned))")
        if turn.behavior.epilogue { drain(&turn) }
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<B3EpiProbe>) {
        if case .result(let seam, _) = input { flowLateResult(seam) }
        log.append("late result")
        if turn.behavior.epilogue { drain(&turn) }
    }

    /// The host's drain after an engine entry: sequential, not nested in the exit.
    mutating func drain(_ turn: inout Turn<B3EpiProbe>) {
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

    mutating func handleWaitEnded(_ ended: ReleasedWait<B3EpiProbe>, _ why: WaitEnd, _ turn: inout Turn<B3EpiProbe>) {
        _ = flowWaitEnded(ended, why, &turn)
        drain(&turn)
    }

    static let definitions: [FlowDefinition<B3EpiProbe>] = [
        B3EpiProbe.flow("b3join", call: Int.self)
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
            .prepare("join", resolving: Int.self, yields: Int.self, commits: .cancelContract, deadline: .seconds(5)) { _, gated in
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

    static func flowDefinitions(_: B3EpiFlags) -> [FlowDefinition<B3EpiProbe>] { definitions }
    static func flowKey(_ instance: FlowInstanceID) -> String { "\(instance)" }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> B3EpiWork { B3EpiWork(seam: seam, ticket: call.ask as! Int) }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: B3EpiFlags) -> Bool { false }
    func flowCallerFlag(_ caller: InputID, _ flags: B3EpiFlags) -> Bool { flags.isCancelled(caller) }
    func flowFinalCheck(_: B3EpiFlags) -> String? { nil }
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

actor B3EpiActor: TurnActor {
    let core: TurnCore<B3EpiProbe>
    nonisolated let fixture: Fixture
    nonisolated let flags: B3EpiFlags
    nonisolated let clock: TestClock

    init(epilogue: Bool) {
        let fixture = Fixture()
        let flags = B3EpiFlags(epilogue: epilogue)
        self.fixture = fixture
        self.flags = flags
        let clock = TestClock(fixture: fixture)
        self.clock = clock
        core = TurnCore(machine: B3EpiProbe(), behavior: flags, queueLimit: 64, maxReleasesPerBatch: 16,
                        clock: clock)
        core.onDiagnostic = { fixture.observe($0) }
    }

    @concurrent nonisolated func perform(_ work: B3EpiWork) async -> B3EpiProbe.Input? {
        fixture.open("filed t\(work.ticket)")
        await fixture.wait("work t\(work.ticket)")
        return .result(work.seam, work.ticket)
    }

    func flush(_: consuming [Never]) {}

    var state: String { core.read { "owner=\($0.owner.map { "t\($0)" } ?? "nil") queue=\($0.queue) freed=\($0.freed) drains=\($0.drains) records=\($0.flows.records.count)" } }
    var log: [String] { core.read { $0.log } }
    var handedToT2: Bool { core.read { $0.owner == 2 && $0.freed == 0 } }
    func caller(of ticket: Int) -> InputID? {
        core.read { m in m.flows.records.first { m.ticketOf[$0.key.raw] == ticket }?.value.caller }
    }
}

@Suite("ZZ P-B3-4 drain epilogue probe", .timeLimit(.minutes(1)))
struct ZZB3EpilogueProbe {
    @Test("A request deadline frees the lane; a queued waiter resumes only if the drain is the epilogue", arguments: [false, true])
    func deadlineFreesLane(epilogue: Bool) async throws {
        let actor = B3EpiActor(epilogue: epilogue)
        let mode = epilogue ? "rev3 epilogue" : "rev2 listed entries"
        func say(_ s: String) async { print("P-B3-4 [\(mode)] \(s) | \(await actor.state)") }

        let t1 = Task { try await actor.sendAndWait(.begin(ticket: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }      // t1 on flip#1
        let t2 = Task { try await actor.sendAndWait(.begin(ticket: 2), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #2") else { return }      // t2 queued on lane#2
        await actor.send(.flip(1))
        guard await actor.fixture.reach("filed t1") else { return }             // t1's join request, held
        await say("t1 owns the lane, its join request held; t2 queued")

        // t1's request passes its 5 s deadline: the core abandons it (`handleAbandoned`), the
        // instance exits, and its forward frees the lane. No other input follows.
        actor.clock.advance(to: 5)
        let r1 = await t1.result
        await say("t1 ended by its deadline: \(r1)")
        // Read right after t1's answer, which leaves the core after the step that ended it: no
        // timing. Rev 3 handed the lane over in that step; rev 2 left it in the outbox.
        let handed = await actor.handedToT2
        await say("after the deadline's step: lane handed to t2 = \(handed)")
        let resumed = handed ? await actor.fixture.reach("barrier wait #3") : false
        if resumed { await say("t2 resumed and parked on its flip") }

        // The held worker returns late (its result retires), then t2 is let through.
        actor.fixture.open("work t1")
        if resumed {
            await actor.send(.flip(2))
            guard await actor.fixture.reach("filed t2") else { return }
            actor.fixture.open("work t2")
            let r2 = try await t2.value
            await say("t2 done (\(r2))")
        } else {
            await say("t2 still parked: a lost wakeup")
        }
        for line in await actor.log { print("P-B3-4 [\(mode)] log: \(line)") }
        await actor.send(.end)
        _ = await t2.result
    }
}
