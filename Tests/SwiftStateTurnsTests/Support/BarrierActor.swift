import SwiftStateTurns

/// Runs `BarrierMachine` on a test clock. The core's diagnostics go to the fixture (a
/// registration opens "barrier wait #n"); the work waits at its gate after opening "at <gate>";
/// each flushed output opens "out <value> #n", and a flush can cancel a task the test hands in.
actor BarrierActor: TurnActor {
    let core: TurnCore<BarrierMachine>
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    /// Cancelled, once, by the next flush: a cancellation that lands between two steps of one
    /// segment, before the second one reads it.
    private var cancelOnFlush: Task<Int, any Error>?

    init(fixture: Fixture) {
        let clock = TestClock(fixture: fixture)
        self.fixture = fixture
        self.clock = clock
        let core = TurnCore(BarrierMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: clock)
        core.onDiagnostic = { event in fixture.observe(event) }
        // Each resume, from inside the segment: which payload's caller, and the machine's last
        // log line then (so a check sees whether its hook had stepped).
        core.hooks.onResumeForTesting = { [unowned core] id in
            let (payload, last) = core.read { m in (m.callers.first { $0.value == id }?.key ?? -1, m.log.last ?? "") }
            fixture.record("resume \(payload) after \(last)")
        }
        self.core = core
    }

    @concurrent nonisolated func perform(_ effect: BarrierMachine.Effect) async -> BarrierMachine.Input? {
        switch effect {
        case .work(let gate):
            fixture.open("at " + gate)
            await fixture.wait(gate)
            return .finished
        }
    }

    func flush(_ outputs: consuming [Int]) {
        let outputs = Array(outputs)
        fixture.record("flush \(outputs)")
        for value in outputs { fixture.openCounted("out \(value)") }
        if let task = cancelOnFlush {
            cancelOnFlush = nil
            task.cancel()
        }
    }

    func cancel(onNextFlush task: Task<Int, any Error>) { cancelOnFlush = task }

    var log: [String] { core.read { $0.log } }
    /// Whether the caller that waited holding `payload` still has its continuation: false once
    /// it was answered. Read before a bounded result read, so a dropped answer fails at once
    /// instead of at the hang bound.
    func holds(_ payload: Int) -> Bool { core.read { $0.callers[payload] }.map(core.hasWaiterForTesting) ?? false }
    var stats: TurnStats { core.stats }
    /// The entries in the barrier table, and the cancellation flags still set.
    var table: [Int] { [core.barrierWaitersForTesting, core.cancelledCallersForTesting] }
    /// The deadline heap's live entries.
    var liveDeadlines: Int { core.liveDeadlinesForTesting }
    var staleDeadlines: Int { core.staleDeadlinesForTesting }
    /// The deadline heap's entries, live or stale, and the core's timer's starts and target.
    var heap: (entries: Int, sleeperStarts: Int, target: TurnInstant?) {
        (core.deadlineEntriesForTesting, core.sleeperStartsForTesting, core.sleeperTargetForTesting)
    }
}
