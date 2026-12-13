// Tests/SwiftStateTreeTransportTests/OutboundWriterIdleWaitTests.swift
//
// `OutboundWriter.waitForIdle` returns when its task is cancelled, before or after it registers,
// and leaves no bookkeeping behind (#718 review).

import Foundation
import Logging
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Suite("OutboundWriter idle wait")
struct OutboundWriterIdleWaitTests {
    private static let logger = Logger(label: "outbound-idle-wait")

    private func frame(_ text: String) -> SessionFrame {
        SessionFrame(data: Data(text.utf8), sessionID: SessionID("idle-wait-session"), connectionGeneration: nil)
    }

    /// `true` when `wait` returned within `testHangBound`. When the bound runs out first, the
    /// transport is released: the writer drains and resumes every registered idle wait, so a
    /// wait the writer would never have resumed returns and the test fails by name instead of
    /// hanging.
    private func returnsWithinBound(
        releasing transport: BlockingTransport,
        _ wait: @escaping @Sendable () async -> Void
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await wait()
                return true
            }
            group.addTask {
                try? await safeTaskSleep(for: testHangBound)
                transport.release()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// A wait whose task is cancelled before it starts.
    private func cancelledBeforeWait(_ writer: OutboundWriter, _ transport: BlockingTransport) async -> Bool {
        await returnsWithinBound(releasing: transport) {
            withUnsafeCurrentTask { $0?.cancel() }
            await writer.waitForIdle()
        }
    }

    @Test("an idle writer: a wait cancelled before it starts returns and leaves nothing")
    func cancelledBeforeOnIdleWriter() async {
        let transport = BlockingTransport()
        let writer = OutboundWriter(transport: transport, maxBytes: 1 << 20, logger: Self.logger)
        #expect(await cancelledBeforeWait(writer, transport), "the cancelled wait never returned")
        #expect(writer.idleWaitEntriesForTesting == 0)
    }

    @Test("a writer whose transport never returns: a wait cancelled before it starts returns and leaves nothing")
    func cancelledBeforeOnBusyWriter() async {
        let transport = BlockingTransport()
        transport.block()
        defer { transport.release() }
        let writer = OutboundWriter(transport: transport, maxBytes: 1 << 20, logger: Self.logger)
        writer.enqueue([frame("stuck")])
        #expect(await cancelledBeforeWait(writer, transport), "the cancelled wait never returned")
        #expect(writer.idleWaitEntriesForTesting == 0)
    }

    /// Starts a wait on `writer` and returns once it registered, or `nil` when it never did. The
    /// writer's registration hook arrives at an open gate, and the test waits with the gate's
    /// arrival waiter, which its own bound and cancellation both end (`arrive()` ignores
    /// cancellation, so a bound around it couldn't end the wait).
    private func registeredWait(_ writer: OutboundWriter) async -> Task<Void, Never>? {
        let registered = TestGate()
        registered.open()
        writer.setOnIdleWaitRegisteredForTesting { Task { await registered.arrive() } }
        let wait = Task { await writer.waitForIdle() }
        guard await registered.waitForArrivals(1) else {
            wait.cancel()
            return nil
        }
        return wait
    }

    @Test("a writer whose transport never returns: a registered wait returns when cancelled and leaves nothing")
    func cancelledAfterRegistration() async throws {
        let transport = BlockingTransport()
        transport.block()
        defer { transport.release() }
        let writer = OutboundWriter(transport: transport, maxBytes: 1 << 20, logger: Self.logger)
        writer.enqueue([frame("stuck")])
        let wait = try #require(await registeredWait(writer), "the wait never registered")
        wait.cancel()
        #expect(await returnsWithinBound(releasing: transport) { await wait.value }, "the cancelled wait never returned")
        #expect(writer.idleWaitEntriesForTesting == 0)
    }

    @Test("a registered wait that isn't cancelled returns when the transport is released and the last element sends")
    func registeredWaitReturnsWhenIdle() async throws {
        let transport = BlockingTransport()
        transport.block()
        defer { transport.release() }
        let writer = OutboundWriter(transport: transport, maxBytes: 1 << 20, logger: Self.logger)
        writer.enqueue([frame("first")])
        writer.enqueue([frame("last")])
        let wait = try #require(await registeredWait(writer), "the wait never registered")
        #expect(writer.idleWaitEntriesForTesting == 1)
        transport.release()
        // When the bound runs out, cancelling the wait ends it, so a missed wake fails by name.
        let returned = await withinHangBound {
            await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        }
        #expect(returned, "the wait never returned after the writer went idle")
        #expect(writer.idleWaitEntriesForTesting == 0)
        #expect(writer.backlog.elements == 0)
    }

    /// #110: a finish whose drain wins cancels its timeout's sleep, so no sleeper is left to wake
    /// at the timeout after every teardown.
    @Test("A finish whose drain wins cancels its timeout's sleep (#110)")
    func finishCancelsTheLosingTimer() async throws {
        let transport = BlockingTransport()
        let writer = OutboundWriter(transport: transport, maxBytes: 1 << 20, logger: Self.logger)
        #expect(await writer.finish(timeout: .seconds(3600)), "an idle writer drains")
        let timer = try #require(writer.finishTimerForTesting, "the finish armed no timeout")
        #expect(timer.isCancelled, "the drain won, but its timeout's sleep is still armed")
        // Cancelled, the sleep returns at once: no hour-long Task is left behind.
        #expect(await withinHangBound { await timer.value }, "the timeout's Task didn't end")
    }
}
