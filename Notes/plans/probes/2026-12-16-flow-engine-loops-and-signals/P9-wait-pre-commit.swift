// Control: a pre-commit step and gate (`Waits == FlowCallerWaits<M>`) spell `.wait` (compiles).
import SwiftStateTurns
func pre<M: FlowHost>(_ key: M.BarrierKey) -> FlowStepTo<M, Int, Int, FlowCallerWaits<M>> { .wait(key) }
func preGate<M: FlowHost>(_ key: M.BarrierKey) -> FlowGate<M, Never, Never, Int, FlowCallerWaits<M>> { .wait(key) }
func preGateUntil<M: FlowHost>(_ key: M.BarrierKey, _ t: TurnInstant) -> FlowGate<M, Never, Never, Int, FlowCallerWaits<M>> { .wait(key, until: t) }
