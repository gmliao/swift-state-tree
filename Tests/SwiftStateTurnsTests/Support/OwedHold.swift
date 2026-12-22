import Foundation

/// #1743: blocks a `runOwed` (the actor's thread) on a semaphore, once, while armed, and
/// opens "holding owed" first.
final class OwedHold: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private let gate = DispatchSemaphore(value: 0)
    func arm() { lock.withLock { armed = true } }
    func release() { gate.signal() }
    func holdIfArmed(_ fixture: Fixture) {
        let hold = lock.withLock { () -> Bool in defer { armed = false }; return armed }
        guard hold else { return }
        fixture.open("holding owed")
        gate.wait()
    }
}
