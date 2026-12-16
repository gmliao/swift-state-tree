// Tests/SwiftStateTreeTestSupport/EventLog.swift
//
// An in-memory log of named events that a test can wait on: each append resumes the waits it
// satisfies, so a test waits for the event itself, not for a deadline (#458).

import Foundation

/// Events in the order they were appended; `waitFor` returns when the log meets a condition.
package final class EventLog: @unchecked Sendable {
    private struct Waiter {
        let condition: @Sendable ([String]) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var stored: [String] = []
    private var waiters: [Int: Waiter] = [:]
    private var nextWaiterID = 0
    /// Reserved until registration. Cancellation or expiry can take the reservation first.
    private var registering: Set<Int> = []

    private var expiryCount = 0

    /// Hang guards that took a reservation or a registered waiter before cancellation or append.
    package var hangBoundExpiries: Int { lock.withLock { expiryCount } }

    package init() {}

    /// Every event so far, in order.
    package var events: [String] { lock.withLock { stored } }

    /// Registered waits still eligible for an append.
    package var waiterCount: Int { lock.withLock { waiters.count } }

    /// Appends `event` and resumes every wait whose condition the log now meets.
    package func append(_ event: String) {
        let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
            stored.append(event)
            let log = stored
            let reached = waiters.filter { $0.value.condition(log) }
            for id in reached.keys { waiters.removeValue(forKey: id) }
            return reached.values.map(\.continuation)
        }
        for continuation in ready { continuation.resume(returning: true) }
    }

    /// Returns true when the log meets `condition`, or false on cancellation or `testHangBound`.
    /// A condition met at registration wins even if cancellation or expiry came first.
    /// The condition runs under the log's lock and must not call back into the log.
    @discardableResult
    package func waitFor(_ condition: @escaping @Sendable ([String]) -> Bool) async -> Bool {
        let id = lock.withLock { () -> Int in
            defer { nextWaiterID += 1 }
            registering.insert(nextWaiterID)
            return nextWaiterID
        }
        let hangGuard = Task { [weak self] in
            guard (try? await Task.sleep(for: testHangBound)) != nil else { return }
            self?.expire(id, hangBound: true)
        }
        defer { hangGuard.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result: Bool? = lock.withLock {
                    let reserved = registering.remove(id) != nil
                    if condition(stored) { return true }
                    guard reserved else { return false }
                    waiters[id] = Waiter(condition: condition, continuation: continuation)
                    return nil
                }
                if let result { continuation.resume(returning: result) }
            }
        } onCancel: {
            self.expire(id, hangBound: false)
        }
    }

    /// `waitFor` an event equal to `event`.
    @discardableResult
    package func waitFor(_ event: String) async -> Bool {
        await waitFor { $0.contains(event) }
    }

    private func expire(_ id: Int, hangBound: Bool) {
        let waiter: Waiter? = lock.withLock {
            let reserved = registering.remove(id) != nil
            let waiter = waiters.removeValue(forKey: id)
            if hangBound && (reserved || waiter != nil) { expiryCount += 1 }
            return waiter
        }
        waiter?.continuation.resume(returning: false)
    }
}
