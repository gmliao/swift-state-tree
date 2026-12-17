// expect-error: conform to 'FlowTakesSignals'
import SwiftStateTurns
// #1637 PR 1b: a plain flow takes no signals, so its step has no `onSignal`.
func plainStepWithOnSignal<M: FlowHost>(_: M.Type) {
    _ = M.flow("p", call: Int.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .keep() } onSignal: { _, _, _, _, _ in .keep() }
}
