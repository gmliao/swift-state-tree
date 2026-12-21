import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// Mock transport implementation for benchmarks that counts sent bytes and messages.
actor CountingTransport: Transport {
    var delegate: TransportDelegate?

    private var sentBytes: Int = 0
    private var sentMessages: Int = 0

    func start() async throws {}

    func stop() async throws {}

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sentBytes += message.count
        sentMessages += 1
    }

    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (message, _) in updates {
            sentBytes += message.count
            sentMessages += 1
        }
    }

    func setDelegate(_ delegate: TransportDelegate?) {
        self.delegate = delegate
    }

    func resetCounts() {
        sentBytes = 0
        sentMessages = 0
    }

    func snapshotCounts() -> (bytes: Int, messages: Int) {
        (sentBytes, sentMessages)
    }
}
