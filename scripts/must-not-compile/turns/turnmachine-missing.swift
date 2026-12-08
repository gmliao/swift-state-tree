// expect-error: type 'Tally' does not conform to protocol 'TurnMachine'
import SwiftStateTurns

// A conformance spelled by hand, with neither `@TurnMachine` nor a hand-written
// `_turnMachineCheck` (#954 step 2b): `turnmachine-compiles.swift`'s machine with the attribute
// replaced by the clause and nothing else changed. Every other requirement is met, so the one
// requirement it misses is `_turnMachineCheck`, which only the macro writes: this pins that a
// conformance without the macro doesn't compile.
@PlainData
struct Tally: TurnMachine {
    typealias Input = Int
    typealias Effect = Int
    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int
    var total: Int

    mutating func handle(_ input: Int, _ turn: inout Turn<Tally>) {
        total += input
    }
}
