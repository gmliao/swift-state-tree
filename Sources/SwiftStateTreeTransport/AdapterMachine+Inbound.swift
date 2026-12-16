import Foundation
import SwiftStateTree
import SwiftStateTurns

// #1312 M1 (plan `Notes/plans/2026-12-14-action-reply-fence.md` §2): a flipped session's
// deferred inbound frames and their drain, on the adapter's core. Until M1 the queue was actor
// state (`inboundAfterFlip`) and the drain a `Task` that awaited each dispatch and then mutated
// the queue. Now the queue is the model's, and the drain is a chain of requests on the core:
// each step pops one frame and files its dispatch as an adapter effect
// (`Effect.inboundDispatch`), and the dispatch's result steps the next pop. No pop runs before
// the previous dispatch's result has stepped, so frames apply one at a time in arrival order.
//
// Not a flow of the engine (§2.2's assumption, settled the other way): a gate's body reads the
// model and can't pop, and a flow's links don't loop back, so the drain is a machine-level
// request whose key is the drain's own (`Key.inboundDrain`), as the debug freeze's chain is
// (#1312 M4). The plan's fallback: a dispatch's result moves the queue only while the queue's
// entry still names that drain.

/// A flipped session's deferred inbound frames (#69), in arrival order.
@PlainData
package struct InboundQueue: Equatable, Sendable {
    /// The drain that owns the queue, while it runs: its dispatch is out, or about to be filed.
    /// nil: the queue is parked (the land's output gate was closed at the flip), and no drain
    /// applies it.
    package var drain: UInt64?
    /// The frames not yet popped, oldest first. A drain's popped frame isn't here.
    package var frames: [Data]
    /// Encoded bytes of `frames`.
    package var bytes: Int

    package init(drain: UInt64?, frames: [Data], bytes: Int) {
        self.drain = drain
        self.frames = frames
        self.bytes = bytes
    }
}

/// What the ingress reads of a session's queue (`TransportAdapter._onMessageImpl`'s step 4).
package struct InboundQueueView: Sendable, Equatable {
    package let count: Int
    package let bytes: Int
}

extension AdapterMachine {
    /// The ingress's read: the session's queue, while one exists. An entry exists from the flip
    /// that started its drain until that drain found it empty after its last dispatch, or the
    /// session ended; so a frame that arrives while the drain holds its last frame popped is
    /// queued behind it (row m1-end: "a drain runs", not "the queue has frames").
    package func inboundQueueView(_ sessionID: SessionID) -> InboundQueueView? {
        inboundQueues[sessionID].map { InboundQueueView(count: $0.frames.count, bytes: $0.bytes) }
    }

    /// The inbound inputs (`handle`).
    mutating func handleInbound(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        switch input {
        case let .inboundDrainStart(sessionID, frames, bytes, runs):
            startInboundDrain(sessionID, frames: frames, bytes: bytes, runs: runs, &turn)
        case let .inboundQueued(sessionID, frame):
            // The ingress read the queue in the segment that sent this, and nothing steps between
            // that read and this step; a frame that still finds no queue is counted, not routed.
            guard var queue = inboundQueues[sessionID] else {
                assertionFailure("AdapterMachine: an inbound append found no queue for \(sessionID)")
                inboundQueuedWithoutQueue += 1
                return
            }
            queue.frames.append(frame)
            queue.bytes += frame.count
            inboundQueues[sessionID] = queue
        case .inboundDispatched(let drain):
            inboundDispatched(drain, &turn)
        case .awaitInboundDrainEnded(let sessionID):
            parkInbound(on: .inboundDrainEnded(sessionID.rawValue), &turn)
        case .awaitInboundDrainsOut(let atMost):
            parkInbound(on: .inboundDrainsOut(atMost), &turn)
        default:
            break
        }
    }

    /// The flip's start (§2.2, row m4): the queue becomes the model's, and its drain pops the
    /// first frame and files its dispatch in this step. A parked queue (`runs` false) only
    /// holds its frames.
    private mutating func startInboundDrain(_ sessionID: SessionID, frames: [Data], bytes: Int, runs: Bool, _ turn: inout Turn<AdapterMachine>) {
        // The commit ended (and counted) any queue the session had before it sent this.
        assert(inboundQueues[sessionID] == nil, "AdapterMachine: a drain start found \(sessionID)'s queue still there")
        guard runs, !frames.isEmpty else {
            inboundQueues[sessionID] = InboundQueue(drain: nil, frames: frames, bytes: bytes)
            return
        }
        nextInboundDrain += 1
        let drain = nextInboundDrain
        // A fresh key per drain (`Turn.start`'s note): no input of an older drain steps under it.
        turn.start(.inboundDrain(drain))
        inboundDrainsOut[drain] = sessionID
        inboundQueues[sessionID] = InboundQueue(drain: drain, frames: frames, bytes: bytes)
        popInbound(sessionID, drain: drain, &turn)
    }

    /// Pops the queue's oldest frame and files its dispatch, or, when the queue is empty, ends
    /// the drain: its entry goes, and so does its key.
    private mutating func popInbound(_ sessionID: SessionID, drain: UInt64, _ turn: inout Turn<AdapterMachine>) {
        guard var queue = inboundQueues[sessionID], queue.drain == drain, !queue.frames.isEmpty else {
            if inboundQueues[sessionID]?.drain == drain { inboundQueues.removeValue(forKey: sessionID) }
            endInboundDrain(drain, &turn)
            return
        }
        let frame = queue.frames.removeFirst()
        queue.bytes -= frame.count
        inboundQueues[sessionID] = queue
        if turn.request(.inboundDispatch(drain: drain, sessionID, frame), for: .inboundDrain(drain)) == nil {
            // The key isn't live: nothing can dispatch for this drain any more.
            inboundQueues.removeValue(forKey: sessionID)
            endInboundDrain(drain, &turn)
        }
    }

    /// A dispatch's result: the next pop, while the queue's entry still names this drain. An
    /// entry the session's end removed, or a later join's (the same session ID joined again),
    /// isn't touched: the drain just ends (#1033's case, by the drain's identity).
    private mutating func inboundDispatched(_ drain: UInt64, _ turn: inout Turn<AdapterMachine>) {
        guard let sessionID = inboundDrainsOut[drain] else { return }
        popInbound(sessionID, drain: drain, &turn)
    }

    private mutating func endInboundDrain(_ drain: UInt64, _ turn: inout Turn<AdapterMachine>) {
        inboundDrainsOut.removeValue(forKey: drain)
        turn.end(.inboundDrain(drain))
    }

    /// A drain's dispatch result that came back after its key ended (none does today: the key
    /// ends only in the result's step): the drain no longer runs.
    mutating func retireLateInboundDispatch(_ input: Input) {
        if case .inboundDispatched(let drain) = input { inboundDrainsOut.removeValue(forKey: drain) }
    }

    /// The session's end (a disconnect, a supersede, a close, the land failure's close): its
    /// queue goes, and the count of the frames it still held is the answer. A drain whose
    /// dispatch is out isn't ended here: its result finds the entry gone and ends it, and a
    /// popped frame not yet past its entry check is dropped there
    /// (`TransportAdapter.dispatchDrainedInbound`).
    mutating func endInboundQueue(_ sessionID: SessionID) -> Int {
        inboundQueues.removeValue(forKey: sessionID)?.frames.count ?? 0
    }

    /// The land's teardown: every queue goes; the count of the frames they held.
    mutating func endAllInboundQueues() -> Int {
        let dropped = inboundQueues.values.reduce(0) { $0 + $1.frames.count } // unordered: count-contains
        inboundQueues.removeAll()
        return dropped
    }

    /// Whether the inbound barrier `key` holds, given the drains with a dispatch out.
    static func inboundSettled(_ key: BarrierKey, drainsOut: [UInt64: SessionID]) -> Bool {
        switch key {
        case .inboundDrainEnded(let rawID): !drainsOut.values.contains { $0.rawValue == rawID } // unordered: count-contains
        case .inboundDrainsOut(let atMost): drainsOut.count <= atMost
        default: false
        }
    }

    /// Tests: the caller waits on `key`, or is answered now when it already holds.
    private mutating func parkInbound(on key: BarrierKey, _ turn: inout Turn<AdapterMachine>) {
        guard let caller = turn.input else { return }
        if Self.inboundSettled(key, drainsOut: inboundDrainsOut) {
            turn.reply(to: caller, .success(true))
            return
        }
        switch turn.wait(caller, on: key, holding: .host(0)) {
        case .waiting: break
        case .refused, .expired: turn.reply(to: caller, .failure(CancellationError()))
        }
    }
}
