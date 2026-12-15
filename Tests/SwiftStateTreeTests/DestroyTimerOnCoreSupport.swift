// Tests/SwiftStateTreeTests/DestroyTimerOnCoreSupport.swift
//
// The empty-room destroy timer on a live keeper is the core's `.destroyTimer` key (#1446): no
// task to await, a deadline on the core's clock. Rows that drive it bind a held clock around
// the keeper's creation and follow plan D4's recipe: advance to the deadline, then wait for the
// drain's start, then for its end. A row that expects no drain waits for the fire's own count.

import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurns
@testable import SwiftStateTree

/// `make()`, with the live keepers it creates on `clock` (`KeeperTurnClock.forNewKeepers`).
func onHeldClock<T>(_ clock: HeldTurnClock, _ make: () -> T) -> T {
    KeeperTurnClock.$forNewKeepers.withValue(clock) { make() }
}

/// Plan D4's recipe: the armed deadline, the clock advanced to it, then the drain's start and
/// its end, each bounded. Returns the deadline it fired at.
@discardableResult
func fireDestroyTimerAndAwaitDrain<State: StateNodeProtocol>(
    _ keeper: LandKeeper<State>,
    _ clock: HeldTurnClock,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> TurnInstant {
    let deadline = try #require(await keeper.destroyDeadlineForTesting(), "no empty-room timer is armed", sourceLocation: sourceLocation)
    clock.advance(to: deadline)
    try #require(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the timer's fire never started the drain", sourceLocation: sourceLocation)
    try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the drain the timer started never ended", sourceLocation: sourceLocation)
    return deadline
}

/// The armed timer fired with the clock at its deadline, for a row that expects no drain: waits
/// for the fire's step (`count` fires in all), never on a quiet period.
func fireDestroyTimerExpectingNoDrain<State: StateNodeProtocol>(
    _ keeper: LandKeeper<State>,
    _ clock: HeldTurnClock,
    fires count: Int = 1,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = try #require(await keeper.destroyDeadlineForTesting(), "no empty-room timer is armed", sourceLocation: sourceLocation)
    clock.advance(to: deadline)
    try #require(await withinHangBound { await keeper.waitForDestroyTimerFiresForTesting(count) }, "the timer's fire never stepped", sourceLocation: sourceLocation)
    #expect(await keeper.destroyTimerFiresForTesting() == count, sourceLocation: sourceLocation)
}
