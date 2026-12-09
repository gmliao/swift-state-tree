// expect: compiles
import SwiftStateTurns

// The control (#1169): keys with synthesized equality, at every depth.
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

// A raw-value key whose raw value is a key.
@TurnKey
enum Channel: String, Hashable, Sendable { case lobby, game }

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
