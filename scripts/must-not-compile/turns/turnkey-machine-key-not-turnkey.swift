// expect-error: type 'Mach' does not conform to protocol 'TurnMachine'
import SwiftStateTurns

// The error names the machine's conformance, which fails only on the key's TurnKey requirement:
// the control, turnkey-compiles.swift, is a machine of the same shape with TurnKey keys.

// A machine's Key must be a TurnKey: a PlainData, Hashable type without @TurnKey isn't (#1169).
@PlainData
struct PlainKey: Hashable, Sendable { let raw: Int }

@PlainData
@TurnMachine
struct Mach {
    typealias Input = Int
    typealias Effect = Int
    typealias Output = Int
    typealias Key = PlainKey
    typealias Reply = Int
    mutating func handle(_ input: Int, _ turn: inout Turn<Mach>) {}
}
