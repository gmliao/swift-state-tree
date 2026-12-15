// Sources/SwiftStateTreeNIO/InboundTaskChain.swift
//
// Runs a session's inbound operations (connect, messages, disconnect) one after another, in
// enqueue order.

import Foundation

/// Serial chain of async operations: each one starts after the previous one has finished.
///
/// `WebSocketSessionHandler` hands its connect, message batches and disconnect to the transport
/// from the channel's event loop, which cannot await. Separate `Task`s give no order between them,
/// so a client's first message (its join) could reach the transport before the connection was
/// registered and be answered into a session that did not exist yet.
final class InboundTaskChain: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    #if DEBUG
    /// Debug only: operations enqueued and not yet finished, the running one included. Release
    /// pays nothing: the count's `-1` takes the lock once more per operation.
    private var unfinished = 0
    #endif

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let previous = tail
        #if DEBUG
        unfinished += 1
        #endif
        tail = Task {
            await previous?.value
            await operation()
            #if DEBUG
            self.lock.withLock { self.unfinished -= 1 }
            #endif
        }
    }

    #if DEBUG
    /// Debug only: operations enqueued and not yet finished (tests), set in `enqueue`'s own
    /// segment, so a read on the event loop right after an enqueue counts it. While the first
    /// one is held, every other one counted is queued behind it.
    var unfinishedCount: Int {
        lock.withLock { unfinished }
    }
    #endif

    /// Waits until every operation enqueued so far has finished.
    func waitForIdle() async {
        let current: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            return tail
        }()
        await current?.value
    }
}

/// A flag written and read only by operations of one `InboundTaskChain`. The chain runs them
/// one after another (each starts after the previous one's `value` returned), so a write is seen
/// by every later operation. The lock only makes that explicit; it is never contended.
final class InboundChainFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        defer { lock.unlock() }
        value = true
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
