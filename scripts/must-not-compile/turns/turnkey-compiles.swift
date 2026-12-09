// expect: compiles
import SwiftStateTurns

// The control (#1169, #1180): keys whose == and hash @TurnKey generates, at every depth, built
// with warnings as errors.
@TurnKey
struct RoomName: Hashable, Sendable {
    let name: String
    init(_ name: String) { self.name = name.lowercased() }
}

@TurnKey
enum RoomKey: Hashable, Sendable {
    case room(RoomName)
    case seat(RoomName, Int?)
    case all([UInt64])
    case pair(PlainPair<String, Int>)
}

// A raw-value key: its raw value isn't part of its equality.
@TurnKey
enum Channel: String, Hashable, Sendable { case lobby = "lobby", game }

// Shapes whose generated members must compile clean: cases inside #if, one active case, a
// caseless enum, an empty struct, public and package keys, a key in a public extension.
@TurnKey
enum Flagged: Hashable, Sendable {
    #if DEBUG
    case debug(Int)
    #else
    case release
    #endif
}

@TurnKey
enum OnlyOne: Hashable, Sendable { case one(String) }

@TurnKey
enum NoCases: Hashable, Sendable {}

@TurnKey
struct NoFields: Hashable, Sendable {}

@TurnKey
public struct PublicKey: Hashable, Sendable { public let raw: Int }

@TurnKey
package enum PackageKey: Hashable, Sendable { case a, b(Int) }

// A key nested in a generic type, stating Hashable on its declaration: the generated members
// are its witnesses.
struct Holder<T: Hashable & Sendable> {
    @TurnKey
    struct Nested: Hashable, Sendable { let t: T }
}

// A key declared in an extension of a generic type, stating Hashable: the positive twin of
// turnkey-extension-of-generic-without-hashable.swift.
extension Holder {
    @TurnKey
    struct InExtension: Hashable, Sendable { let raw: Int }
}

// Hashable in a composition.
@TurnKey
struct Composed: Hashable & Sendable { let raw: Int }

public enum Outer {}
public extension Outer {
    @TurnKey
    struct Inner: Hashable, Sendable { public let raw: String }
}

// A generic type that is plain data for more parameters than it is a key for.
@PlainData
@TurnKey
struct Tagged<Tag: Hashable & Sendable>: Hashable, Sendable {
    let tag: Tag
    let epoch: UInt64
}

@PlainData
@TurnMachine
struct Mach {
    typealias Input = Int
    typealias Effect = Int
    typealias Output = Int
    @TurnKey
    enum Key: Hashable, Sendable { case room(RoomKey), tagged(Tagged<String>) }
    typealias Reply = Int
    typealias BarrierKey = RoomName
    mutating func handle(_ input: Int, _ turn: inout Turn<Mach>) {}
}
