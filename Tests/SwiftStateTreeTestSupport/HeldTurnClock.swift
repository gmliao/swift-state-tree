// Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift
//
// A turn core's clock held by the test (#546 B2): an adapter built with it (`init(clock:)`)
// sleeps and decides on instants the test sets.

import Foundation
import SwiftStateTree
import SwiftStateTurns

/// A `TurnClock` held by the test: `now` moves only by `advance(to:)`, and a sleep returns once
/// `now` reaches its instant. Each sleep is logged, so a test waits for a timer to be armed
/// instead of timing it.
package final class HeldTurnClock: TurnClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = TurnInstant(nanoseconds: 1_000_000_000)
    /// Each parked sleep, under its own id, so a cancellation wakes only its own sleep (the shape
    /// of `CoreDiffClock`, #1105): the core cancels its sleeper when an earlier deadline replaces
    /// it and at its end, and a cancelled sleep must not stay registered.
    private var sleepers: [(id: UInt64, instant: TurnInstant, resume: CheckedContinuation<Void, Never>)] = []
    private var nextSleeperID: UInt64 = 0
    /// The ids of sleeps cancelled before they parked: they return at once.
    private var cancelledBeforeParking: Set<UInt64> = []
    private let sleeps = EventLog()
    /// One event per sleep that parked (it didn't return at once).
    private let parked = EventLog()

    package init() {}

    package var now: TurnInstant { lock.withLock { current } }

    /// The sleeps parked now (tests of the clock itself).
    package var parkedSleeps: Int { lock.withLock { sleepers.count } }

    package func sleep(until instant: TurnInstant) async {
        sleeps.append("\(instant.nanoseconds)")
        let id: UInt64 = lock.withLock {
            defer { nextSleeperID += 1 }
            return nextSleeperID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready: Bool = lock.withLock {
                    if current >= instant || cancelledBeforeParking.remove(id) != nil { return true }
                    sleepers.append((id, instant, continuation))
                    return false
                }
                if ready { continuation.resume() } else { parked.append("\(id)") }
            }
        } onCancel: {
            // Wakes this sleep only; the others keep their instants. A cancellation that runs
            // before the sleep parks marks it, and the sleep returns as it parks.
            let woken: CheckedContinuation<Void, Never>? = lock.withLock {
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
                    cancelledBeforeParking.insert(id)
                    return nil
                }
                return sleepers.remove(at: index).resume
            }
            woken?.resume()
        }
    }

    /// Moves `now` to `instant` and wakes no sleep: a deadline at or before it is due but
    /// undelivered until `advance(to:)` wakes its sleep (#1291's release-against-timer case).
    package func move(to instant: TurnInstant) {
        lock.withLock { current = instant }
    }

    /// Moves `now` to `instant` and wakes the sleeps it reached.
    package func advance(to instant: TurnInstant) {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            current = instant
            let due = sleepers.filter { $0.instant <= instant }
            sleepers.removeAll { $0.instant <= instant }
            return due.map(\.resume)
        }
        woken.forEach { $0.resume() }
    }

    /// Moves `now` on by `seconds` (to the millisecond) and wakes the sleeps it reached. The read
    /// and the write are one step under the lock.
    package func advance(_ seconds: Double) {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            current = current + .milliseconds(Int64(seconds * 1000))
            let due = sleepers.filter { $0.instant <= current }
            sleepers.removeAll { $0.instant <= current }
            return due.map(\.resume)
        }
        woken.forEach { $0.resume() }
    }

    /// Returns `true` once `count` sleeps have parked in all, `false` at the hang bound.
    package func waitForParked(_ count: Int) async -> Bool {
        await parked.waitFor { $0.count >= count }
    }

    /// Whether a sleep until `instant` began, so far.
    package func slept(until instant: TurnInstant) -> Bool {
        sleeps.events.contains("\(instant.nanoseconds)")
    }

    /// Returns `true` once a sleep until `instant` began; `false` when `deadline` passed first.
    package func waitForSleep(until instant: TurnInstant, within deadline: Duration = .seconds(10)) async -> Bool {
        let wanted = "\(instant.nanoseconds)"
        let log = sleeps
        guard case .finished(.success(true)) = await raceDeadline(deadline, { await log.waitFor { $0.contains(wanted) } }) else {
            return false
        }
        return true
    }
}
