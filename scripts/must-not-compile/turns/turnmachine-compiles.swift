// expect: compiles
import SwiftStateTurns

// The control (#954 step 2): `@TurnMachine` writes the conformance of a non-generic machine,
// and the opt-out accepts a generic one used only in its own module.
@PlainData
@TurnMachine
struct Tally {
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

@PlainData
@TurnMachine(instantiatedInModule: true)
struct LocalTally<Value: PlainData & Sendable> {
    typealias Input = Int
    typealias Effect = Int
    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int
    var total: Int

    mutating func handle(_ input: Int, _ turn: inout Turn<LocalTally<Value>>) {
        total += input
    }
}

actor TallyActor: TurnActor {
    let core = snippetCore(Tally(total: 0))
    @concurrent nonisolated func perform(_ effect: Int) async -> Int? { effect }
    func flush(_ outputs: consuming [Int]) {}
}
