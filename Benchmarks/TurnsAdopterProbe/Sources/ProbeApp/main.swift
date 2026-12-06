// The adopter: its own state, action and a wide reply (32 bytes, past an existential's inline
// buffer). Usage: ProbeApp <E|C|G> [actions] | ProbeApp detector
//   E: an actor declared here, concrete, over ProbeLib's machine.
//   C: ProbeLib's non-generic ErasedLand, with this module's table.
//   G: ProbeLib's generic actor, GenericLand<GameState> (the negative control).
//   detector: the runtime detector's check (`TurnDiagnostics`), for a build with
//     `-Xswiftc -assert-config -Xswiftc Debug`: it must be compiled in, G must report (the canary),
//     and E and C must not, with the mode set to `.fatal` for them.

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

/// E: the actor in the adopter's module, concrete.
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

/// C: the table a registration (or a macro) builds where GameState is concrete.
let gameOps = ProbeOps(
    makeState: { GameState() },
    apply: { state, payload in
        let action = payload as! GameAction
        return state.mutate(as: GameState.self) { $0.apply(action) }
    }
)

func run(_ arm: String, _ n: Int) async throws -> Int {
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
    case "C":
        let land = ErasedLand(ops: gameOps)
        await land.setUp()
        for i in 0 ..< n {
            let reply = try await land.act(GameAction(delta: i & 3)) as! GameReply
            checksum &+= reply.hp &+ reply.y
        }
    default:
        FileHandle.standardError.write(Data("usage: ProbeApp <E|C|G> [actions] | ProbeApp detector\n".utf8))
        exit(2)
    }
    return checksum
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("detector: FAILED: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
let arm = args.count > 1 ? args[1] : "E"
if arm == "detector" {
    guard TurnDiagnostics.unspecializedStepCheckCompiled else {
        fail("the detector isn't compiled in (a DEBUG or TURNS_UNSPECIALIZED_CHECK_OFF define, or no -assert-config Debug)")
    }
    let reported = ReportLog()
    TurnDiagnostics.unspecializedStep = { reported.append($0.actorType) }
    // The canary: G's step path is the generic copy, so it must report, once.
    _ = try await run("G", 10)
    guard TurnDiagnostics.unspecializedStepsReported == 1, reported.names.first?.contains("GenericLand") == true else {
        fail("the canary (G) didn't report: \(TurnDiagnostics.unspecializedStepsReported) report(s), \(reported.names)")
    }
    // E and C are specialized: a report stops the process.
    TurnDiagnostics.unspecializedStepMode = .fatal
    _ = try await run("E", 10)
    _ = try await run("C", 10)
    guard TurnDiagnostics.unspecializedStepsReported == 1 else { fail("E or C reported: \(reported.names)") }
    print("detector: compiled in; the canary (G) reported \(reported.names[0]); E and C didn't")
} else {
    let n = args.count > 2 ? Int(args[2]) ?? 200_000 : 200_000
    let checksum = try await run(arm, n)
    print("arm=\(arm) actions=\(n) checksum=\(checksum)")
}

final class ReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ name: String) { lock.withLock { stored.append(name) } }
    var names: [String] { lock.withLock { stored } }
}
