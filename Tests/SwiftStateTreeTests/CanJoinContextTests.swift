// Tests/SwiftStateTreeTests/CanJoinContextTests.swift
//
// #1309: CanJoin and its resolvers see the player the join requested (no placeholder), and
// read no entry of that player: a returning player's entry is its old session's, whose
// services must not stand in for the joining call's.

import Foundation
import Testing
@testable import SwiftStateTree

/// A service only the first session's join carries.
struct CanJoinContextMarker: PureLandService {
    let tag: String
}

/// What CanJoin and its resolver saw, per land.
enum CanJoinContextSeen {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]

    static func note(_ landID: String, _ line: String) {
        lock.withLock { seen[landID, default: []].append(line) }
    }

    static func lines(_ landID: String) -> [String] {
        lock.withLock { seen[landID] ?? [] }
    }
}

@PlainData
struct CanJoinContextResolverOutput: ResolverOutput {
    let player: String
}

/// Notes the player and the marker it sees, as "resolver:<player>:<marker or none>".
struct CanJoinContextResolver: ContextResolver {
    typealias Output = CanJoinContextResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> CanJoinContextResolverOutput {
        let marker = ctx.services.get(CanJoinContextMarker.self)?.tag ?? "none"
        CanJoinContextSeen.note(ctx.landID, "resolver:\(ctx.playerID.rawValue):\(marker)")
        return CanJoinContextResolverOutput(player: ctx.playerID.rawValue)
    }
}

@StateNodeBuilder
struct CanJoinContextState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0

    public init() {}
}

private func makeCanJoinContextKeeper(_ landID: String, reevaluating: Bool) -> LandKeeper<CanJoinContextState> {
    let definition = Land("canjoin-context", using: CanJoinContextState.self) {
        Rules {
            CanJoin(resolvers: CanJoinContextResolver.self) { _, _, _, ctx in
                let marker = ctx.services.get(CanJoinContextMarker.self)?.tag ?? "none"
                CanJoinContextSeen.note(ctx.landID, "canJoin:\(ctx.playerID.rawValue):\(marker)")
                return .allow
            }
            OnJoin { state, ctx in
                state.joins += 1
                let marker = ctx.services.get(CanJoinContextMarker.self)?.tag ?? "none"
                CanJoinContextSeen.note(ctx.landID, "onJoin:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue):\(marker)")
            }
        }
    }
    if reevaluating {
        // A viewer's join runs live on a reevaluation keeper (`joinDecide`), on its own path.
        return LandKeeper<CanJoinContextState>(reevaluating: definition, initialState: CanJoinContextState(), source: nil, landID: landID)
    }
    return LandKeeper<CanJoinContextState>(
        definition: definition, initialState: CanJoinContextState(), autoStartLoops: false, landID: landID
    )
}

@Suite("CanJoin's context is the requested player's, without its old entry (#1309)", .timeLimit(.minutes(1)))
struct CanJoinContextTests {
    @Test("A takeover's CanJoin and its resolver see the requested player, and not the old session's services", arguments: [false, true])
    func takeoverSeesTheRequestedPlayerWithoutTheOldEntry(reevaluating: Bool) async throws {
        let landID = "canjoin-context:\(UUID().uuidString)"
        let keeper = makeCanJoinContextKeeper(landID, reevaluating: reevaluating)
        var oldServices = LandServices()
        oldServices.register(CanJoinContextMarker(tag: "old"), as: CanJoinContextMarker.self)
        _ = try await keeper.join(
            session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c-old"),
            sessionID: SessionID("s-old"), services: oldServices
        )
        // The verified rejoin takes over p1, whose entry still carries the old session's marker.
        let decision = try await keeper.join(
            session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c-new"),
            sessionID: SessionID("s-new"), services: LandServices()
        )
        #expect(decision == .allow)
        let seen = CanJoinContextSeen.lines(landID)
        // The first join's call carries the marker; the takeover's call doesn't, and its CanJoin,
        // its resolver and the new entry's OnJoin see none: nothing comes from the old entry.
        // A reevaluation keeper runs CanJoin for a viewer but applies no OnJoin: its state
        // comes from the record.
        let onJoins = ["onJoin:p1:c-old:old", "onJoin:p1:c-new:none"]
        #expect(seen.filter { !$0.hasPrefix("onJoin:") } == [
            "resolver:p1:old", "canJoin:p1:old",
            "resolver:p1:none", "canJoin:p1:none",
        ], "reevaluating=\(reevaluating): \(seen)")
        #expect(seen.filter { $0.hasPrefix("onJoin:") } == (reevaluating ? [] : onJoins), "reevaluating=\(reevaluating): \(seen)")
        #expect(await keeper.playerCount() == 1)
        await keeper.forceShutdown()
    }
}
