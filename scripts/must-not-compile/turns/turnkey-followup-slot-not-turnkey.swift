// expect-error: type 'Mach' does not conform to protocol 'TurnMachine'
import SwiftStateTurns

// The error names the machine's conformance, which fails only on the key's TurnKey requirement:
// the control, turnkey-compiles.swift, is a machine of the same shape with TurnKey keys.

// A machine's FollowUpSlot must be a TurnKey as well (#1169, Review r1 on #1180).
@PlainData
struct PlainSlot: Hashable, Sendable { let raw: Int }

@PlainData
@TurnMachine
struct Mach {
    typealias Input = Int
    typealias Effect = Int
    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int
    typealias FollowUpSlot = PlainSlot
    mutating func handle(_ input: Int, _ turn: inout Turn<Mach>) {}
}
