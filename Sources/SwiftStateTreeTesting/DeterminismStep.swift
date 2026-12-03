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
/// appears in a failure's `inputs`. The trace's fingerprint uses the payload's sorted-key JSON
/// instead, so a dictionary field doesn't change it between processes. A `Set` field, or a
/// dictionary whose keys aren't `String`, `Int` or `CodingKeyRepresentable` (JSON writes it as
/// an array), still encodes in hash order, so a traced script with one fails as `traceStale` in
/// a new process (a false failure, never a pass); keep such values sorted in an array.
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
    /// The step's kind, player, payload type and sorted-key JSON payload: what the trace's
    /// fingerprint hashes. The type's name is `String(describing:)`: `String(reflecting:)`
    /// prints a private or local type with an address that changes per launch.
    let canonical: String

    /// The player joins.
    public static func join(_ player: String) -> DeterminismStep {
        let text = ".join(\(quoted(player)))"
        return DeterminismStep(kind: .join(player), description: text, canonical: text)
    }

    /// The player leaves.
    public static func leave(_ player: String) -> DeterminismStep {
        let text = ".leave(\(quoted(player)))"
        return DeterminismStep(kind: .leave(player), description: text, canonical: text)
    }

    /// The player sends `action`. Its outcome at intake is compared between the runs, and its
    /// effect on state after the tick that applies it.
    public static func action<A: ActionPayload>(_ player: String, _ action: A) -> DeterminismStep {
        let description = ".action(\(quoted(player)), \(String(describing: action)))"
        return DeterminismStep(
            kind: .action(player, typeIdentifier: String(describing: A.self), payload: AnyCodable(action)),
            description: description,
            canonical: ".action(\(quoted(player)), \(String(describing: A.self)), \(json(action, else: description)))"
        )
    }

    /// The player sends the client event `event`.
    public static func event<E: ClientEventPayload>(_ player: String, _ event: E) -> DeterminismStep {
        let description = ".event(\(quoted(player)), \(String(describing: event)))"
        return DeterminismStep(
            kind: .event(player, AnyClientEvent(event)),
            description: description,
            canonical: ".event(\(quoted(player)), \(String(describing: E.self)), \(json(event, else: description)))"
        )
    }

    /// The server submits `input`. The keeper applies it in a turn of its own.
    public static func serverInput<I: ServerInputPayload>(_ input: I) -> DeterminismStep {
        let description = ".serverInput(\(String(describing: input)))"
        return DeterminismStep(
            kind: .serverInput(input), description: description,
            canonical: ".serverInput(\(String(describing: I.self)), \(json(input, else: description)))"
        )
    }

    /// Steps the land `n` ticks, comparing the runs after each.
    public static func ticks(_ n: Int) -> DeterminismStep {
        precondition(n >= 0, "DeterminismStep.ticks: a negative count")
        let text = ".ticks(\(n))"
        return DeterminismStep(kind: .ticks(n), description: text, canonical: text)
    }

    private static func quoted(_ player: String) -> String {
        String(reflecting: player)
    }

    /// The payload's canonical JSON; its description if it doesn't encode, which the trace then
    /// fingerprints as written.
    private static func json<T: Encodable>(_ value: T, else description: String) -> String {
        guard let data = try? DeterminismCheck.canonicalEncoder().encode(value) else {
            return "unencodable \(description)"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
