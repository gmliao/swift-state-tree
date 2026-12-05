// #1087 keeper-floor probe, NOT FOR MERGE. One small tickless land and a driver that runs N
// actions through the real action path (LandKeeper.submitAction -> LiveLandTurns ->
// KeeperModel -> the handler), with no adapter or encoding. The same file is compiled twice:
// into SwiftStateTree (the in-module arm, so whole-module optimization sees State concrete) and into the
// KeeperProbe1087 executable (today's shape: the land declared outside the library).

import Foundation
import SwiftStateTree
import SwiftStateTurns
@StateNodeBuilder
struct Probe1087State: StateNodeProtocol {
    @Sync(.broadcast)
    var hp: Int = 100

    @Sync(.broadcast)
    var mp: Int = 50

    init() {}
}

@Payload
struct Probe1087PlainAction: ActionPayload {
    typealias Response = Probe1087Ack
    let delta: Int
}

@Payload
struct Probe1087ResolvedAction: ActionPayload {
    typealias Response = Probe1087Ack
    let delta: Int
}

@Payload
struct Probe1087Ack: ResponsePayload {
    let hp: Int
    let mp: Int
}

@PlainData
struct Probe1087ResolverOutput: ResolverOutput {
    let delta: Int
}

/// Returns at once: the action still takes the job path (request, effect, completion turn).
@PlainData
struct Probe1087Resolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = Probe1087ResolverOutput
    let delta: Int

    func resolve(_ deps: NoServices) async throws -> Probe1087ResolverOutput {
        Probe1087ResolverOutput(delta: delta)
    }
}

private func probe1087Definition() -> LandDefinition<Probe1087State> {
    Land("probe-1087", using: Probe1087State.self) {
        Rules {
            HandleAction(Probe1087PlainAction.self) { state, action, _ in
                state.hp &+= action.delta
                return Probe1087Ack(hp: state.hp, mp: state.mp)
            }
            HandleAction(Probe1087ResolvedAction.self, resolvers: { _, action, _ in Probe1087Resolver(delta: action.delta) }) {
                state, action, _, _ in
                state.hp &+= action.delta
                return Probe1087Ack(hp: state.hp, mp: state.mp)
            }
        }
    }
}

/// Runs `count` actions (each awaited before the next) and returns a checksum of the replies.
func probe1087RunInApp(resolved: Bool, count: Int) async throws -> Int {
    let keeper = LandKeeper<Probe1087State>(
        definition: probe1087Definition(),
        initialState: Probe1087State(),
        autoStartLoops: false,
        landID: "probe-1087:\(UUID().uuidString)"
    )
    let player = PlayerID("p1"), client = ClientID("c1"), session = SessionID("s1")
    try await keeper.join(playerID: player, clientID: client, sessionID: session)
    var checksum = 0
    for i in 0 ..< count {
        let envelope = resolved
            ? ActionEnvelope(typeIdentifier: String(describing: Probe1087ResolvedAction.self), payload: AnyCodable(Probe1087ResolvedAction(delta: i & 3)))
            : ActionEnvelope(typeIdentifier: String(describing: Probe1087PlainAction.self), payload: AnyCodable(Probe1087PlainAction(delta: i & 3)))
        let value: AnyCodable
        switch try await keeper.submitAction(envelope, playerID: player, clientID: client, sessionID: session) {
        case .completed(let outcome): value = outcome.boundaryValue
        case .pending(let sequence): value = try await keeper.awaitActionResult(sequence: sequence).boundaryValue
        }
        guard let ack = (value.base as? Probe1087Ack) ?? ((value.base as? AnyCodable)?.base as? Probe1087Ack) else {
            fatalError("probe 1087: no ack in \(value)")
        }
        checksum &+= ack.hp &+ ack.mp
    }
    await keeper.forceShutdown()
    return checksum
}
