// KeeperStepBench's driver (#1097 §10): builds `LandKeeper<BenchState>`, runs the workload through
// the keeper's action path (no adapter, no encoding) and returns a checksum of the replies. The
// gate compiles this file into SwiftStateTree for its M build and makes the two declarations below
// `public` there; the executable's `main` only parses its arguments and calls the driver.

import Foundation
import SwiftStateTree

/// The workload's action kind.
enum BenchKind: String {
    /// An action with no resolver: applied in the input turn that takes it.
    case plain
    /// An action with a resolver: the job path (request, effect, completion turn).
    case resolved
}

/// Joins one player, runs `actions` actions of `kind` one after another (each awaited before the
/// next), shuts the land down, and returns a checksum of the replies. With `actions == 0` it
/// builds, initializes and tears down the same keeper: the baseline the per-action count subtracts.
func keeperStepBenchRun(kind: BenchKind, actions: Int) async throws -> UInt64 {
    let keeper = LandKeeper<BenchState>(
        definition: benchDefinition(),
        initialState: BenchState(),
        autoStartLoops: false,
        landID: "keeper-step-bench:\(UUID().uuidString)"
    )
    let player = PlayerID("p1"), client = ClientID("c1"), session = SessionID("s1")
    try await keeper.join(playerID: player, clientID: client, sessionID: session)
    let typeIdentifier = kind == .plain
        ? String(describing: BenchPlainAction.self) : String(describing: BenchResolvedAction.self)
    var checksum: UInt64 = 0
    for i in 0 ..< actions {
        let payload = kind == .plain
            ? AnyCodable(BenchPlainAction(delta: i & 3)) : AnyCodable(BenchResolvedAction(delta: i & 3))
        let value = try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: typeIdentifier, payload: payload),
            playerID: player, clientID: client, sessionID: session
        )
        guard let ack = (value.base as? BenchAck) ?? ((value.base as? AnyCodable)?.base as? BenchAck) else {
            fatalError("KeeperStepBench: no ack in \(value)")
        }
        checksum &+= UInt64(truncatingIfNeeded: ack.hp &+ ack.mp)
    }
    await keeper.forceShutdown()
    return checksum
}
