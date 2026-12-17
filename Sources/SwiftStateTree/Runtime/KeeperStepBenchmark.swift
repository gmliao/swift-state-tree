#if KEEPER_STEP_BENCH
import SwiftStateTurns

// Only this bridge can access the live core. No benchmark data enters the model.
extension LandKeeper {
    package nonisolated func beginStepBenchmark(emit: Bool) async -> KeeperAttachment {
        await liveTurns!.beginStepBenchmark(emit: emit)
    }

    package nonisolated func endStepBenchmark() async -> BenchmarkStepCounts {
        await liveTurns!.endStepBenchmark()
    }
}

private extension LiveLandTurns {
    func beginStepBenchmark(emit: Bool) -> KeeperAttachment {
        precondition(core.benchmarkCounts == nil)
        // LiveLandTurns.flush(_:) only acts on .failureTeardown and .drainStarting.
        // With no test hooks installed, .services reaches neither path and needs no consumer.
        if emit { core.benchmarkAnswerOutput = (.services(PlayerID("bench"), Epoch(rawValue: 1), nil), .land) }
        core.benchmarkCounts = BenchmarkStepCounts()
        return attachmentForTesting()!
    }

    func endStepBenchmark() -> BenchmarkStepCounts {
        defer {
            core.benchmarkCounts = nil
            core.benchmarkAnswerOutput = nil
        }
        return core.benchmarkCounts!
    }
}
#endif
