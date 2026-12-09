import Foundation
import SwiftStateTurns

struct FollowUpSnapshot: Sendable {
    var log: [String]
    var ran: Int
    var abandoned: Int
    var stats: TurnStats
    var armedIDs: [RequestID]
}

actor FollowUpActor: TurnActor {
    let core: TurnCore<FollowUpMachine>
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock

    let maxReleases: Int
    /// Where each continuation job started, as a count of the machine's log lines.
    nonisolated let jobs = JobLog()

    init(fixture: Fixture = Fixture(), maxReleasesPerBatch: Int = 64) {
        let clock = TestClock(fixture: fixture)
        self.fixture = fixture
        self.clock = clock
        self.maxReleases = maxReleasesPerBatch
        let core = Self.makeCore(fixture, clock, maxReleasesPerBatch)
        let jobs = self.jobs
        // Between steps (the job starts before its segment), so the read is allowed. It opens
        // "job #n" too, so a test can wait for a job without polling.
        core.hooks.onContinuationJobForTesting = { [unowned core] in
            jobs.mark(core.read { $0.log.count })
            fixture.openCounted("job")
        }
        self.core = core
    }

    /// Two entries in one actor turn, so no job runs between them.
    func sendBoth(_ first: FollowUpMachine.Input, _ second: FollowUpMachine.Input) {
        send(first)
        send(second)
    }

    /// The machine's log, cut where each continuation job started: element 0 is what came
    /// before the first job, element n what job n logged (up to the next job, or the end).
    func logByJob() -> [[String]] {
        let log = core.read { $0.log }
        var cuts = jobs.marks
        cuts.append(log.count)
        var parts = [Array(log[0 ..< cuts[0]])]
        for index in 0 ..< cuts.count - 1 { parts.append(Array(log[cuts[index] ..< cuts[index + 1]])) }
        return parts
    }

    static func makeCore(_ fixture: Fixture, _ clock: TestClock, _ maxReleases: Int) -> TurnCore<FollowUpMachine> {
        let core = TurnCore(FollowUpMachine(), queueLimit: 64, maxReleasesPerBatch: maxReleases, clock: clock)
        core.onDiagnostic = { event in fixture.observe(event) }
        // A quiescence wait opens "registered #n" when it stores its waiter, in the segment that
        // stores it, so a later call into the actor sees the waiter registered.
        core.hooks.onQuiescenceRegistrationForTesting = { fixture.openCounted("registered") }
        return core
    }


    @concurrent nonisolated func perform(_ effect: FollowUpMachine.Effect) async -> FollowUpMachine.Input? {
        switch effect {
        case .gate(let label, let result):
            fixture.open("at gate \(label)")
            await fixture.wait("gate \(label)")
            return result ? .gateResult(label) : nil
        case .work(let label):
            await fixture.wait("gate \(label)")
            return .released(label)
        }
    }

    func flush(_ outputs: consuming [Never]) {}

    func snapshot() -> FollowUpSnapshot {
        let (log, ran, abandoned, ids) = core.read { machine in (machine.log, machine.ran, machine.abandoned, machine.armedIDs) }
        return FollowUpSnapshot(log: log, ran: ran, abandoned: abandoned, stats: core.stats, armedIDs: ids)
    }

    func gateLaunches() -> Int {
        core.gateLaunchesForTesting
    }

    /// Debug builds: the core's effect counts by input case.
    func effectsByInput() -> [String: Int] {
        core.effectsByInput
    }

    /// `n` times: arm a follow-up, then wait for it, from inside this actor; true when every
    /// wait returned after its run.
    func armAndWait(_ n: Int) async -> Bool {
        for i in 0 ..< n {
            send(.script([.arm("A\(i)")]))
            guard await waitForQuiescence() else { return false }
            if core.read({ $0.ran }) != i + 1 { return false }
        }
        return true
    }

    /// The quiescence waiters registered now.
    func waiterCount() -> Int {
        core.quiescenceWaitersForTesting
    }

    /// Cancels `task` and consumes the pending follow-up of `slot` and `key` in one segment, so
    /// the cancellation's hop to the actor runs after the settle that answers the waiter.
    func cancelThenConsume(_ task: Task<Bool, Never>, _ slot: Slot = .a, key: Int = 1) {
        task.cancel()
        send(.script([.consume(slot, key: key)]))
    }

    /// Live entries in the core's deadline heap.
    func liveDeadlines() -> Int {
        core.liveDeadlinesForTesting
    }

    /// Entries in the core's deadline heap, stale ones included.
    func deadlineEntries() -> Int {
        core.deadlineEntriesForTesting
    }
}

/// A serial executor whose jobs run on one dispatch queue, which a test can ask, without
/// trapping, whether the current code runs on it (that is, isolated to the actor it backs).
final class QueueExecutor: SerialExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "turns-test-queue-executor")
    private let key = DispatchSpecificKey<Bool>()

    init() {
        queue.setSpecific(key: key, value: true)
    }

    /// The calling code runs on this executor's queue.
    var isCurrent: Bool {
        DispatchQueue.getSpecific(key: key) == true
    }

    func enqueue(_ job: UnownedJob) {
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

/// `FollowUpMachine` on an actor backed by a `QueueExecutor`, so a test sees where the core's
/// registration of a quiescence wait runs (case 39).
actor QueueFollowUpActor: TurnActor {
    let core: TurnCore<FollowUpMachine>
    nonisolated let fixture: Fixture
    nonisolated let executor = QueueExecutor()

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    init(fixture: Fixture) {
        self.fixture = fixture
        self.core = FollowUpActor.makeCore(fixture, TestClock(fixture: fixture), 64)
    }

    @concurrent nonisolated func perform(_ effect: FollowUpMachine.Effect) async -> FollowUpMachine.Input? {
        switch effect {
        case .gate(let label, let result):
            fixture.open("at gate \(label)")
            await fixture.wait("gate \(label)")
            return result ? .gateResult(label) : nil
        case .work(let label):
            await fixture.wait("gate \(label)")
            return .released(label)
        }
    }

    func flush(_ outputs: consuming [Never]) {}

    /// Records, at each registration, whether it ran on this actor's executor, then opens
    /// "registering".
    func watchRegistrations(_ onActor: RegistrationLog) {
        let executor = self.executor
        let fixture = self.fixture
        core.hooks.onQuiescenceRegistrationForTesting = {
            onActor.append(executor.isCurrent)
            fixture.open("registering")
        }
    }
}

/// Where each registration ran (true: on the actor's executor).
final class RegistrationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Bool] = []

    func append(_ onActor: Bool) {
        lock.lock()
        entries.append(onActor)
        lock.unlock()
    }

    var all: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// Where each continuation job started, written by the core's job hook.
final class JobLog: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [Int] = []

    func mark(_ logCount: Int) {
        lock.lock()
        starts.append(logCount)
        lock.unlock()
    }

    var marks: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }
}
