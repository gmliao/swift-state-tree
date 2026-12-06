import SwiftStateTree
import SwiftStateTurns

/// `TransportAdapter` on the turn core (#546 B1; plan
/// `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3): a `TurnActor` with an empty
/// machine, on the keeper's executor, as the keeper's own core is (`LiveLandTurns`). Its machine
/// has no effect and no output, so `perform` and `flush` have nothing to do. B2 gives them work.
extension TransportAdapter: TurnActor {
    package typealias M = AdapterMachine

    @concurrent package nonisolated func perform(_ effect: AdapterMachine.Effect) async -> AdapterMachine.Input? {
        switch effect {}
    }

    package func flush(_ outputs: consuming [AdapterMachine.Output]) {
        for output in outputs {
            switch output {}
        }
    }
}
