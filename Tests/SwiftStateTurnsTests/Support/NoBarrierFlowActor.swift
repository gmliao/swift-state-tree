import SwiftStateTurns

actor NoBarrierFlowActor: TurnActor {
    let core: TurnCore<NoBarrierFlowMachine>
    nonisolated let fixture: Fixture

    init() {
        let fixture = Fixture()
        self.fixture = fixture
        // The begin's step cancels its own call: the task stepping it is the caller's.
        let behavior = NoBarrierBehavior(cancelTheCall: { withUnsafeCurrentTask { $0?.cancel() } })
        core = TurnCore(machine: NoBarrierFlowMachine(), behavior: behavior, queueLimit: 16, maxReleasesPerBatch: 4,
                        clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: FlowSeam) async -> NoBarrierFlowMachine.Input? {
        fixture.open("no-barrier request")
        await fixture.wait("no-barrier result")
        return .result(effect)
    }

    func flush(_: consuming [Never]) {}
    var effects: Int { core.read { $0.effects } }
    var refusals: Int { core.staleActsRefused }

    /// Cancels the call and acts in one actor segment, so the cancel's hop can't land between.
    func cancelAndAttemptAct(_ task: Task<Int, any Error>) -> Bool? {
        guard let seam = core.read({ $0.flows.inFlight.values.first }) else { return nil }
        task.cancel()
        return flowAct(seam) { fixture.open("no-barrier act body") }
    }
}
