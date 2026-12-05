import SwiftStateTree
import SwiftStateTurns

/// The transport adapter's turn machine (#546 B1, plan
/// `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3). Empty in B1: the adapter
/// conforms to `TurnActor` and owns a core that nothing steps yet. B2 (with #954's chain API)
/// moves the adapter's sync and lag state here, and its first query starts `Key.land`.
///
/// Generic over the land's `State`, as the keeper's `KeeperModel<State>` is, so B2's queries can
/// carry `State`-typed values without erasure (plan §3, probe P8). Its file holds the machine
/// only: the turn rules lint (`machine-file`) refuses tasks and unchecked sharing here.
@PlainData
package struct AdapterMachine<State: StateNodeProtocol>: TurnMachine {
    /// No inputs in B1.
    package enum Input: Sendable {}
    /// No effects in B1.
    package enum Effect: Sendable {}
    /// The land's lifetime key: B2's first query starts it, B5 ends it.
    @PlainData
    package enum Key: Hashable, Sendable {
        case land
    }
    /// No outputs in B1.
    package enum Output {}
    package typealias Reply = Never

    package init() {}

    /// `Input` has no cases, so this is never called.
    package mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {}
}
