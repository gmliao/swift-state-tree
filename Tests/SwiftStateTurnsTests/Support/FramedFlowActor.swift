import SwiftStateTurns

actor FramedFlowActor: TurnActor {
    let core: TurnCore<FramedFlowMachine>
    nonisolated let fixture: Fixture

    /// `mutations`: the flow engine's mutation run, `FLOW_PROBE_MUTANT` by default (#1746 w8).
    init(mutations: FlowMutations = FlowProbeActor.mutationsFromEnvironment) {
        let fixture = Fixture()
        self.fixture = fixture
        var machine = FramedFlowMachine()
        // The engine's mutation switches are debug only (`FlowTable`); a release run has none.
        #if DEBUG
        machine.flows.mutations = mutations
        #endif
        core = TurnCore(machine: machine, behavior: FramedBehavior(), queueLimit: 16, maxReleasesPerBatch: 4,
                        clock: TestClock(fixture: fixture))
    }

    /// The request's result waits for the test to open it, so the test can step in between.
    @concurrent nonisolated func perform(_ effect: FramedCall) async -> FramedFlowMachine.Input? {
        fixture.open("framed request")
        await fixture.wait("framed result")
        return effect.ask < 0 ? .resultFailed(effect.seam) : .result(effect.seam, effect.ask)
    }

    func flush(_: consuming [Never]) {}
    /// #1746 §6.2: the replies the engine owed to conversations, in hand-off order.
    private(set) var owed: [String] = []
    func runOwed(_ commands: [String]) { owed += commands }
    var frame: FramedFrame { core.read { $0.hostFrame } }
    var settledEntries: [String] { core.read { $0.settledEntries } }
    var handedOff: [Int] { core.read { $0.handedOff } }
    var conversed: [String] { core.read { $0.conversed } }
    var doubleAnswersRefused: Int { core.read { $0.flows.doubleAnswersRefused } }
    var doubleAnswers: Int { core.read { $0.doubleAnswers } }
    var stepSettled: Bool { core.read { $0.flows.stepSettled } }
}
