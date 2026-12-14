// Tests/SwiftStateTreeNIOTests/NIOWebSocketServerLifecycleTests.swift
//
// #101: `NIOWebSocketServer`'s start and shutdown are one state machine. A second start while a
// start is in flight joins it; a shutdown during a start runs after it. The rows hold the first
// start right before its bind, and a test hook reports each call on entry, so the interleaving
// is forced, not timed.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
@testable import SwiftStateTreeNIO

@Suite("NIOWebSocketServer: start and shutdown are one state machine (#101)", .timeLimit(.minutes(2)))
struct NIOWebSocketServerLifecycleTests {
    /// A server on a free port, with the first start held before its bind. `calls` yields each
    /// call's name on entry.
    private func heldServer() async -> (server: NIOWebSocketServer, bind: TestGate, calls: AsyncStream<String>) {
        let server = NIOWebSocketServer(
            configuration: NIOWebSocketServerConfiguration(host: "127.0.0.1", port: 0),
            transport: WebSocketTransport()
        )
        let bind = TestGate()
        let (calls, continuation) = AsyncStream<String>.makeStream()
        await server.installLifecycleHooks(onCall: { continuation.yield($0) }, beforeBind: { await bind.arrive() })
        return (server, bind, calls)
    }

    @Test("a second start while the first is in flight joins it: one bind")
    func secondStartJoins() async throws {
        let (server, bind, calls) = await heldServer()
        var events = calls.makeAsyncIterator()
        let first = Task { try await server.start() }
        #expect(await events.next() == "start")
        #expect(await bind.waitForArrivals(1), "the first start is held before its bind")
        let second = Task { try await server.start() }
        #expect(await events.next() == "start", "the second call has entered")
        bind.open()
        try await first.value
        try await second.value
        #expect(bind.arrivalCount == 1, "the second start didn't bind again")
        #expect(await server.running)
        try await server.shutdown()
        #expect(await server.running == false)
    }

    @Test("a shutdown during a start runs after it: the server ends stopped")
    func shutdownDuringStart() async throws {
        let (server, bind, calls) = await heldServer()
        var events = calls.makeAsyncIterator()
        let start = Task { try await server.start() }
        #expect(await events.next() == "start")
        #expect(await bind.waitForArrivals(1), "the start is held before its bind")
        let stop = Task { try await server.shutdown() }
        #expect(await events.next() == "shutdown", "the shutdown has entered")
        bind.open()
        try await start.value
        try await stop.value
        #expect(await server.running == false, "the shutdown ran after the start, not before it")
    }
}
