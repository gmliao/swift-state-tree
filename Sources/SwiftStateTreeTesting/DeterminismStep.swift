// Sources/SwiftStateTreeTesting/DeterminismStep.swift
//
// One scripted input of a determinism check (#854).

import Foundation
import SwiftStateTree

/// One step of the script `DeterminismCheck.run` applies to every run of a land.
///
/// The steps between two `.ticks` steps apply in order, before the next tick. `.ticks(n)` steps
/// the land `n` ticks and compares the runs after each. A player string becomes the player's
/// `PlayerID`; its client and session IDs are derived from it, the same in every run.
///
/// A step prints as it was written, for example `.action("p1", Bump(tag: "a"))`. That is how it
/// appears in a failure's `inputs`.
public struct DeterminismStep: Sendable, CustomStringConvertible {
    enum Kind: Sendable {
        case join(String)
        case leave(String)
        case action(String, typeIdentifier: String, payload: AnyCodable)
        case event(String, AnyClientEvent)
        case serverInput(any ServerInputPayload)
        case ticks(Int)
    }

    let kind: Kind
    public let description: String

    /// The player joins.
    public static func join(_ player: String) -> DeterminismStep {
        DeterminismStep(kind: .join(player), description: ".join(\(quoted(player)))")
    }

    /// The player leaves.
    public static func leave(_ player: String) -> DeterminismStep {
        DeterminismStep(kind: .leave(player), description: ".leave(\(quoted(player)))")
    }

    /// The player sends `action`. Its outcome at intake is compared between the runs, and its
    /// effect on state after the tick that applies it.
    public static func action<A: ActionPayload>(_ player: String, _ action: A) -> DeterminismStep {
        DeterminismStep(
            kind: .action(player, typeIdentifier: String(describing: A.self), payload: AnyCodable(action)),
            description: ".action(\(quoted(player)), \(String(describing: action)))"
        )
    }

    /// The player sends the client event `event`.
    public static func event<E: ClientEventPayload>(_ player: String, _ event: E) -> DeterminismStep {
        DeterminismStep(
            kind: .event(player, AnyClientEvent(event)),
            description: ".event(\(quoted(player)), \(String(describing: event)))"
        )
    }

    /// The server submits `input`. The keeper applies it in a turn of its own.
    public static func serverInput<I: ServerInputPayload>(_ input: I) -> DeterminismStep {
        DeterminismStep(kind: .serverInput(input), description: ".serverInput(\(String(describing: input)))")
    }

    /// Steps the land `n` ticks, comparing the runs after each.
    public static func ticks(_ n: Int) -> DeterminismStep {
        precondition(n >= 0, "DeterminismStep.ticks: a negative count")
        return DeterminismStep(kind: .ticks(n), description: ".ticks(\(n))")
    }

    private static func quoted(_ player: String) -> String {
        String(reflecting: player)
    }
}
