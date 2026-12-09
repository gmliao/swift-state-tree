import SwiftStateTurns

/// `TransportAdapter`'s turn machine (#546 B1; plan
/// `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3). Empty in B1: no input, effect,
/// output or query, and one key, `land`, that nothing starts yet. B2 moves the adapter's sync and
/// lag onto it, written on #954's chain API, and its first step starts `land`.
///
/// Non-generic: it holds no `State`-typed value. B2's `State`-typed reads go through the land's
/// one erasure point (`LandOps`, #1097), not through this type.
@PlainData
@TurnMachine
package struct AdapterMachine {
    package enum Input: Sendable {}
    package enum Effect: Sendable {}
    package enum Output {}
    @TurnKey
    package enum Key: Hashable, Sendable {
        /// The adapter's land: started by the machine's first step (B2), ended at the adapter's
        /// end (B5).
        case land
    }
    package typealias Reply = Never

    package init() {}

    package mutating func handle(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        switch input {}
    }
}
