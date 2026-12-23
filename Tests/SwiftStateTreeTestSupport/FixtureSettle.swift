// Tests/SwiftStateTreeTestSupport/FixtureSettle.swift
//
// One settle for a test fixture (#1626 part b, `Notes/plans/2026-12-16-settle-helper.md`): the
// keeper's turn core, the adapter's turn core, and the executors around them (the join answer's
// owed calls, the outbound writer, a WebSocketTransport's send drains). Scoped to the fixture it
// is built from: it reads only that keeper, adapter and transport, never a process-wide registry,
// gate or count, so rows that run in parallel don't settle each other.

import Foundation
import SwiftStateTree
import SwiftStateTurns
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// A fixture's cores and executors, read in one place. `FixtureSettle` (quiescence) builds on it,
/// and so does a per-segment invariant over the same fixture (#1622's T8): the in-flight reads
/// both need live here, not in each.
package struct FixtureCores<State: StateNodeProtocol>: Sendable {
    package let keeper: LandKeeper<State>
    package let adapter: TransportAdapter?
    package let webSocket: WebSocketTransport?

    package init(keeper: LandKeeper<State>, adapter: TransportAdapter? = nil, webSocket: WebSocketTransport? = nil) {
        self.keeper = keeper
        self.adapter = adapter
        self.webSocket = webSocket
    }

    package var keeperPort: KeeperTestPort<State> { keeper.testPort }
    package var adapterPort: AdapterTestPort? { adapter.map(AdapterTestPort.init(adapter:)) }

    /// What is in flight between the cores and outside them, read now.
    package var inFlight: FixtureInFlight {
        get async {
            let pendingSends = await webSocket?.pendingSendCount ?? 0
            guard let port = adapterPort else {
                return FixtureInFlight(joinAnswerWork: 0, outboundElements: 0, pendingSends: pendingSends, detachedCloses: 0,
                                       deferredBatches: await keeper.domain.deferredWork.count)
            }
            return FixtureInFlight(
                joinAnswerWork: await port.joinWork.busy,
                outboundElements: port.outboundQueuedElements,
                pendingSends: pendingSends,
                detachedCloses: await port.detachedClosesInFlight,
                deferredBatches: await keeper.domain.deferredWork.count)
        }
    }
}

/// The in-flight reads a fixture shares between its capabilities: every executor a settle's pass
/// waits for has a count here, which its final read re-reads (#1640 F2). More come with the work
/// that adds them (#1622's relist credit, #1632's late completions).
package struct FixtureInFlight: Equatable, Sendable {
    /// The join answers' work outside both cores, not parked: owed calls, and outcomes not yet
    /// posted to the adapter's core.
    package let joinAnswerWork: Int
    package let outboundElements: Int
    /// Frames a `WebSocketTransport`'s session queues hold and haven't sent.
    package let pendingSends: Int
    /// Detached closes not yet returned from the transport (#1640 F3).
    package let detachedCloses: Int
    package let deferredBatches: Int
    package var isIdle: Bool {
        joinAnswerWork <= 0 && outboundElements == 0 && pendingSends == 0 && detachedCloses == 0
            && deferredBatches == 0
    }
}

package enum FixtureSettleOutcome: Equatable, Sendable, CustomStringConvertible {
    case settled(passes: Int)
    /// The keeper's core ended.
    case ended
    /// A debug freeze, in the keeper's core or the adapter's.
    case frozen
    /// A bound ran out; the executors still busy, by name.
    case hung(notIdle: [String])

    package var isSettled: Bool { if case .settled = self { return true } else { return false } }

    package var description: String {
        switch self {
        case .settled(let passes): return "settled(passes: \(passes))"
        case .ended: return "ended"
        case .frozen: return "frozen"
        case .hung(let names): return "hung(\(names.joined(separator: ", ")))"
        }
    }
}

/// One settle over a fixture's cores and executors.
package struct FixtureSettle<State: StateNodeProtocol>: Sendable {
    package let cores: FixtureCores<State>

    package var afterDeliveryWait: (@Sendable () async -> Void)?
    package var afterMarkers: (@Sendable () async -> Void)?
    /// In the first pass's final read, after the keeper's core and before the adapter's.
    package var betweenFinalReads: (@Sendable () async -> Void)?

    package init(_ cores: FixtureCores<State>) { self.cores = cores }

    /// Waits until the keeper's core, the adapter's core and every executor are idle in one pass:
    /// each is waited for in a fixed order, then all are read again, and the pass is final when
    /// none has moved. Each wait is bounded by `bound`.
    package func settle(within bound: Duration = testHangBound) async -> FixtureSettleOutcome {
        await run(includeKeeper: true, bound: bound)
    }

    /// The executors and the adapter's core only, for a row whose keeper core is held by a
    /// hand-placed hold that doesn't park (the park rule: say why in the row).
    package func settleExecutors(within bound: Duration = testHangBound) async -> FixtureSettleOutcome {
        await run(includeKeeper: false, bound: bound)
    }

    /// For a test deliberately holding a FIFO marker. Nothing here drains the writer.
    package func settleCores(within bound: Duration = testHangBound) async -> FixtureSettleOutcome {
        for pass in 1...maxPasses {
            let generation = await cores.keeper.domain.deferredWork.generation
            let progress = await cores.adapterPort?.joinWork.progress
            let requests = await cores.adapterPort?.attemptRequestsMade
            guard await within(bound, { await cores.keeper.domain.waitForDelivery() }) else {
                return .hung(notIdle: ["deferred batches"])
            }
            if let stop = await settleKeeper(bound) { return stop }
            if let stop = await settleAdapter(bound) { return stop }
            if let port = cores.adapterPort {
                guard await within(bound, { await port.waitForJoinAnswerWorkAtRest() }) else {
                    return .hung(notIdle: ["join answer's work"])
                }
            }
            if let stop = await settleKeeper(bound) { return stop }
            if let stop = await settleAdapter(bound) { return stop }
            guard await cores.keeper.domain.deferredWork.generation == generation else { continue }
            guard await cores.adapterPort?.joinWork.progress == progress else { continue }
            guard await cores.adapterPort?.attemptRequestsMade == requests else { continue }
            return .settled(passes: pass)
        }
        return .hung(notIdle: ["cores"])
    }

    private func run(includeKeeper: Bool, bound: Duration) async -> FixtureSettleOutcome {
        let domain = cores.keeper.domain
        for pass in 1...maxPasses {
            // Cover the wait and every subsequent hop. Both enqueue and
            // delivery advance the generation, even if the queue is idle again.
            let generation = await domain.deferredWork.generation
            let joinProgress = await cores.adapterPort?.joinWork.progress
            let requests = await cores.adapterPort?.attemptRequestsMade
            guard await within(bound, { await domain.waitForDelivery() }) else {
                return .hung(notIdle: ["deferred batches"])
            }
            if pass == 1 { await afterDeliveryWait?() }
            if includeKeeper, let stop = await settleKeeper(bound) { return stop }
            if let stop = await settleAdapter(bound) { return stop }
            if let port = cores.adapterPort {
                guard await within(bound, { await port.waitForJoinAnswerWorkAtRest() }) else { return .hung(notIdle: ["join answer's work"]) }
                guard await within(bound, { await port.waitForOutboundIdle() }) else { return .hung(notIdle: ["outbound writer"]) }
                guard await within(bound, { await port.waitForDetachedClosesIdle() }) else { return .hung(notIdle: ["detached closes"]) }
            }
            if let webSocket = cores.webSocket {
                // Before the markers: a frame queued from here on is counted for the final read;
                // one queued before is ahead of its session's marker.
                await webSocket.countPendingSendsForHarness()
                guard await within(bound, { await webSocket.flushSessionQueues() }) else { return .hung(notIdle: ["send drains"]) }
            }
            if pass == 1 { await afterMarkers?() }
            // The final read: nothing reached an executor since, and both cores settle at once.
            guard await cores.inFlight.isIdle else { continue }
            if includeKeeper, let stop = await settleKeeper(bound) { return stop }
            if pass == 1 { await betweenFinalReads?() }
            if let stop = await settleAdapter(bound) { return stop }
            guard await cores.inFlight.isIdle else { continue }
            // The adapter sent the keeper a request since: the keeper may work on it now.
            guard await cores.adapterPort?.attemptRequestsMade == requests else { continue }
            // A drained batch may have launched work on an executor we already checked.
            guard await domain.deferredWork.generation == generation else { continue }
            guard await cores.adapterPort?.joinWork.progress == joinProgress else { continue }
            return .settled(passes: pass)
        }
        return .hung(notIdle: ["no pass stayed quiet (\(maxPasses) passes)"])
    }

    private let maxPasses = 100

    /// Whether `wait` returned within `bound`. The wait runs in its own task and the bound is a
    /// tick in the same log, so a wait that ignores cancellation (#1624) can't hold the caller
    /// past the bound.
    private func within(_ bound: Duration, _ wait: @escaping @Sendable () async -> Void) async -> Bool {
        let log = EventLog()
        let task = Task { await wait(); log.append("returned") }
        // wall-clock: a bound, not an order: it ends a wait whose event never comes (`hung`), as `withinHangBound`'s guard does
        let timer = Task { if (try? await Task.sleep(for: bound)) != nil { log.append("bound") } }
        _ = await log.waitFor { !$0.isEmpty }
        timer.cancel()
        if log.events.first == "returned" { return true }
        task.cancel()
        return false
    }

    private func settleKeeper(_ bound: Duration) async -> FixtureSettleOutcome? {
        switch await cores.keeperPort.settle(within: bound) {
        case .settled: return nil
        case .ended: return .ended
        case .frozen: return .frozen
        case .hung: return .hung(notIdle: ["keeper core"])
        }
    }

    private func settleAdapter(_ bound: Duration) async -> FixtureSettleOutcome? {
        guard let port = cores.adapterPort else { return nil }
        switch await port.settle(within: bound) {
        case .settled: return nil
        case .frozen: return .frozen
        case .hung: return .hung(notIdle: ["adapter core"])
        }
    }
}

extension AdapterTestPort {
    /// A hold parked on `gate`: at rest for a settle until `gate` opens, and busy from inside
    /// `open()` on, until the work the hold let go is done (Review-2 on #1654).
    package func parked(on gate: TestGate) async {
        await parked(while: { !gate.isOpened }) { await gate.arrive() }
    }
}
