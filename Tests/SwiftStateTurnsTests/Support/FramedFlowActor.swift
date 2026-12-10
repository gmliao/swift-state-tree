import SwiftStateTurns

actor FramedFlowActor: TurnActor {
    let core: TurnCore<FramedFlowMachine>
    nonisolated let fixture: Fixture

    init() {
        let fixture = Fixture()
        self.fixture = fixture
        core = TurnCore(machine: FramedFlowMachine(), behavior: FramedBehavior(), queueLimit: 16, maxReleasesPerBatch: 4,
                        clock: TestClock(fixture: fixture))
    }

    /// The request's result waits for the test to open it, so the test can step in between.
    @concurrent nonisolated func perform(_ effect: FramedCall) async -> FramedFlowMachine.Input? {
        fixture.open("framed request")
        await fixture.wait("framed result")
        return effect.ask < 0 ? .resultFailed(effect.seam) : .result(effect.seam, effect.ask)
    }

    func flush(_: consuming [Never]) {}
    var frame: FramedFrame { core.read { $0.hostFrame } }
    var settledEntries: [String] { core.read { $0.settledEntries } }
    var handedOff: [Int] { core.read { $0.handedOff } }
    var doubleAnswers: Int { core.read { $0.doubleAnswers } }
    var stepSettled: Bool { core.read { $0.flows.stepSettled } }
}
