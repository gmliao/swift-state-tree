// The adopter: its own state, action and a wide reply (32 bytes, past an existential's inline
// buffer). Usage: ProbeApp <G|E|EI|C|CL|CF|CFN|CFI> [actions]
//   G: ProbeLib's generic actor, GenericLand<GameState>.
//   E: the same actor declared here, concrete (as a macro would emit it).
//   C: ProbeLib's non-generic ErasedLand, with this module's table.
//   EI: as E, with the machine's hot path @inlinable (InlinableProbeMachine).
//   CL: as C, with the table built in ProbeLib generically (ProbeOps.libraryBuilt).
//   CF: CL behind ProbeLib's generic facade actor FacadeLand<GameState>, with the two awaited
//   hops LandKeeper.submitAction makes (#1097 rev 3). CFN: CF's forward nonisolated. CFI: CFN
//   @inlinable.

import Foundation
import ProbeLib
import SwiftStateTurns

struct GameAction: Sendable {
    var delta: Int
}

struct GameReply: Sendable {
    var hp: Int
    var mp: Int
    var x: Int
    var y: Int
}

@PlainData
struct GameState: ProbeState, ProbeStateBase {
    var hp: Int
    var mp: Int
    var x: Int
    var y: Int
    var name: String

    init() {
        hp = 100
        mp = 50
        x = 0
        y = 0
        name = "room"
    }

    mutating func apply(_ action: GameAction) -> GameReply {
        hp &+= action.delta
        return GameReply(hp: hp, mp: mp, x: x, y: y)
    }
}

/// E: what a macro would emit in the adopter's module.
actor GameLand: TurnActor {
    let core = TurnCore(ProbeMachine<GameState>(), queueLimit: 1 << 20, maxReleasesPerBatch: 1 << 20, clock: ProbeClock())
    var flushed = 0

    @concurrent nonisolated func perform(_ effect: ProbeEffect<GameAction>) async -> ProbeMachine<GameState>.Input? {
        .resolved(ticket: effect.ticket, effect.action)
    }

    func flush(_ outputs: consuming [Int]) { flushed &+= outputs.count }

    func setUp() { send(.setup) }

    func act(_ action: GameAction) async throws -> GameReply {
        try await sendAndWait(.action(action), cancellation: .ignoresCancel)
    }
}

/// EI: as E, with the machine's hot path @inlinable.
actor GameLandInlinable: TurnActor {
    let core = TurnCore(InlinableProbeMachine<GameState>(), queueLimit: 1 << 20, maxReleasesPerBatch: 1 << 20, clock: ProbeClock())
    var flushed = 0

    @concurrent nonisolated func perform(_ effect: ProbeEffect<GameAction>) async -> InlinableProbeMachine<GameState>.Input? {
        .resolved(ticket: effect.ticket, effect.action)
    }

    func flush(_ outputs: consuming [Int]) { flushed &+= outputs.count }

    func setUp() { send(.setup) }

    func act(_ action: GameAction) async throws -> GameReply {
        try await sendAndWait(.action(action), cancellation: .ignoresCancel)
    }
}

/// C: the table a registration (or a macro) builds where GameState is concrete.
let gameOps = ProbeOps(
    makeState: { GameState() },
    apply: { state, payload in
        let action = payload as! GameAction
        return state.mutate(as: GameState.self) { $0.apply(action) }
    }
)

let args = CommandLine.arguments
let arm = args.count > 1 ? args[1] : "G"
let n = args.count > 2 ? Int(args[2]) ?? 200_000 : 200_000
var checksum = 0

switch arm {
case "G":
    let land = GenericLand<GameState>()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
case "E":
    let land = GameLand()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
case "EI":
    let land = GameLandInlinable()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
case "C":
    let land = ErasedLand(ops: gameOps)
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3)) as! GameReply
        checksum &+= reply.hp &+ reply.y
    }
case "CL":
    let land = ErasedLand(ops: .libraryBuilt(for: GameState.self))
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3)) as! GameReply
        checksum &+= reply.hp &+ reply.y
    }
case "CF":
    let land = FacadeLand<GameState>()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.act(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
case "CFN":
    let land = FacadeLand<GameState>()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.actNonisolated(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
case "CFI":
    let land = FacadeLand<GameState>()
    await land.setUp()
    for i in 0 ..< n {
        let reply = try await land.actInlinable(GameAction(delta: i & 3))
        checksum &+= reply.hp &+ reply.y
    }
default:
    FileHandle.standardError.write(Data("usage: ProbeApp <G|E|EI|C|CL|CF|CFN|CFI> [actions]\n".utf8))
    exit(2)
}
print("arm=\(arm) actions=\(n) checksum=\(checksum)")
