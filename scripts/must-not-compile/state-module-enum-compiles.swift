// expect: compiles
import SwiftStateTree

// A module-level `enum SwiftStateTurns` beside SwiftStateTree's macros: their expansions name the
// turn core as `SwiftStateTurns::PlainData` and `SwiftStateTurns::PlainDataCheck`, which reach the
// module past the enum (#776). @StateNodeBuilder writes the witness, @SnapshotConvertible beside
// it the conformance only, and @Payload and a lone @SnapshotConvertible the whole extension.
enum SwiftStateTurns {}

@StateNodeBuilder
@SnapshotConvertible
struct UnitState: StateNodeProtocol {
    @Sync(.broadcast)
    var hp: Int = 0

    init() {}
}

// Every stored property is a `var` with a default, so the generated `init(fromSnapshotValue:)`
// has the `init()` it calls.
@SnapshotConvertible
struct Loadout: Codable, Sendable {
    var slots: [String] = []
}

@Payload
struct Attack: ActionPayload {
    typealias Response = AttackResult
    let target: String
}

@Payload
struct AttackResult: ResponsePayload {
    let damage: Int
}
