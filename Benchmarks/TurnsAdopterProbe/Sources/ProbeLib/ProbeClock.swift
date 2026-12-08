// The probe machines' clock, in a file of its own: its gate is `@unchecked Sendable`, which
// `scripts/lint-turns.sh`'s `machine-file` rule refuses in a file that holds a machine's steps.

import Foundation
import SwiftStateTurns

/// A clock whose sleep ends only when its task is cancelled: no probe lets a deadline pass.
public struct ProbeClock: TurnClock {
    public init() {}
    public var now: TurnInstant { TurnInstant(ContinuousClock.now) }

    public func sleep(until instant: TurnInstant) async {
        let gate = CancelGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { gate.wait($0) }
        } onCancel: {
            gate.cancel()
        }
    }
}

final class CancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelled = false

    func wait(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
