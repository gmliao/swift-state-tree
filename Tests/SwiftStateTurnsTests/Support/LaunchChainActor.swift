import SwiftStateTurns

/// Runs `LaunchChainMachine` on the system clock; its effect returns its result at once.
actor LaunchChainActor: TurnActor {
    let core: TurnCore<LaunchChainMachine>

    init() {
        core = TurnCore(LaunchChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: LaunchChainMachine.Effect) async -> LaunchChainMachine.Input? {
        .stepped
    }

    func flush(_ outputs: consuming [Int]) {}

    var steps: Int { core.read { $0.steps } }
    var stopped: LaunchChainMachine.StopCause? { core.read { $0.stopped } }
    var launchYields: Int { core.launchYieldsForTesting }
}
