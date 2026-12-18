// Tests/SwiftStateTreeAllocationTests/EmptyHandOffMachines.swift
//
// 0a R15's machines and actors (#546 B3-1c 0a), in a file of their own: a machine's file holds
// no task and no unchecked shared state (lint-turns' machine-file rule).

import CAllocationCounter
import SwiftStateTurns

/// The same machine twice: once owing `Int` commands, once keeping `Owed == Never`. A step
/// owes nothing, so the owing core's entry hands off `[]`; the plan's P4 says that empty list
/// is static storage, so the entry allocates what the `Never` core's entry does.
@PlainData
@TurnMachine
struct OwingNothingMachine {
    enum Input: Sendable { case tick }
    enum Effect: Sendable { case none }
    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int
    typealias Owed = Int
    var steps: Int = 0
    init() {}
    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }
    mutating func handle(_ input: Input, _ turn: inout Turn<OwingNothingMachine>) { steps &+= 1 }
}

@PlainData
@TurnMachine
struct NeverOwesMachine {
    enum Input: Sendable { case tick }
    enum Effect: Sendable { case none }
    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int
    var steps: Int = 0
    init() {}
    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }
    mutating func handle(_ input: Input, _ turn: inout Turn<NeverOwesMachine>) { steps &+= 1 }
}

actor OwingNothingActor: TurnActor {
    let core = TurnCore(OwingNothingMachine(), queueLimit: 16, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    private(set) var handOffs = 0
    @concurrent nonisolated func perform(_ effect: OwingNothingMachine.Effect) async -> OwingNothingMachine.Input? { nil }
    func flush(_ outputs: consuming [Int]) {}
    func runOwed(_ owed: [Int]) { handOffs &+= 1 }

    /// One entry's allocations, counted on the actor's thread.
    func countEntry() -> Int64 {
        _ = allocation_counter_arm()
        send(.tick)
        return allocation_counter_disarm()
    }
}

actor NeverOwesActor: TurnActor {
    let core = TurnCore(NeverOwesMachine(), queueLimit: 16, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    @concurrent nonisolated func perform(_ effect: NeverOwesMachine.Effect) async -> NeverOwesMachine.Input? { nil }
    func flush(_ outputs: consuming [Int]) {}

    func countEntry() -> Int64 {
        _ = allocation_counter_arm()
        send(.tick)
        return allocation_counter_disarm()
    }
}
