// Tests/SwiftStateTreeNIOTests/Differential/DiffScenarios.swift
//
// The first scenario set (#555, plan §8). Each names its cells, its steps, every request's
// outcome and the record's lifecycle; the oracle checks them in every run.
//
// Notes the steps rely on:
// - A disconnect is awaited through the router's forwards: the router hands it to the adapter
//   in a task of its own, and a step that didn't wait would let the leave share the next
//   input's pass, or miss the tick and be dropped by the stop (#512). A supersede's server
//   close forwards a disconnect too, so the runner waits for all of them, not a count.
// - The loops are off, so every applied change reaches the clients through the runner's sync
//   cycle: a tick land's step is a tick then a sync, a tickless land's the input's drain then a
//   sync.

#if DEBUG
import Foundation
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// The witness client of a single-player race row: B joins and settles before the race and
/// stays, so the live checkpoint has a client, and B's frames show what A's race leaked.
let witnessJoins: [DiffStep] = [.connect("B", session: "s-b"), .join("B", player: "pb")]

/// A disconnect of A while its join is held at a router hold, for the router rows: the router
/// is free at the hold and nothing of A's join is queued, so the forward completes under it.
func routerRow(_ name: String, hold: LandRouterHoldPoint, cells: DiffCellRule, joinReply: DiffOutcome, admitted: Bool) -> DiffScenario {
    DiffScenario(
        name: name,
        cells: cells,
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            .arm(.router(hold)),
            .startJoin("A", player: "pa"),
            .reach(.router(hold)),
            .disconnect("A"),
            .release(.router(hold)),
            .awaitJoin("A"),
            .liveCheckpoint,
            .disconnect("B"),
        ],
        outcomes: ["join-B": .reply, "join-A": joinReply],
        lifecycle: ["pb": [.join, .leave]].merging(admitted ? ["pa": [.join, .leave]] : [:]) { a, _ in a }
    )
}

typealias DiffJoinKey = TransportAdapter.JoinAttemptKey

/// A's first join after the witness's: the router numbers join attempts across its sessions,
/// from 1, so the witness B's is 1 and A's is 2.
let attemptA1 = DiffJoinKey(sessionID: SessionID("s-a"), attempt: 2)

func expect(_ condition: Bool, _ what: @autoclosure () -> String) throws {
    guard condition else { throw DiffRunFailure(what()) }
}

let diffScenarios: [DiffScenario] = [
    DiffScenario(
        name: "join-act-leave",
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "p1"),
            .bump("A", requestID: "bump-1", amount: 1),
            .liveCheckpoint,
            .disconnect("A"),
        ],
        outcomes: ["join-A": .reply, "bump-1": .reply],
        lifecycle: ["p1": [.join, .leave]]
    ),
    DiffScenario(
        name: "two-players",
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "p1"),
            .connect("B", session: "s-b"),
            .join("B", player: "p2"),
            .bump("A", requestID: "bump-a", amount: 2),
            .bump("B", requestID: "bump-b", amount: 3),
            .tick,
            .liveCheckpoint,
            .disconnect("B"),
            .bump("A", requestID: "bump-a2", amount: 1),
            .disconnect("A"),
        ],
        outcomes: ["join-A": .reply, "join-B": .reply, "bump-a": .reply, "bump-b": .reply, "bump-a2": .reply],
        lifecycle: ["p1": [.join, .leave], "p2": [.join, .leave]]
    ),
    DiffScenario(
        name: "second-session",
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "p1"),
            .connect("A2", session: "s-a2"),
            // A2's join supersedes A: A's queued frames reach it before its close.
            .flushOutbound,
            .join("A2", player: "p1"),
            .bump("A2", requestID: "bump-a2", amount: 1),
            .liveCheckpoint,
            .disconnect("A2"),
        ],
        outcomes: ["join-A": .reply, "join-A2": .reply, "bump-a2": .reply],
        lifecycle: ["p1": [.join, .leave, .join, .leave]]
    ),
    DiffScenario(
        name: "refused-joins",
        cells: .all,
        steps: [
            .connect("R", session: "s-r"),
            .refusedJoin("R", player: diffRefusedPlayer),
            .connect("A", session: "s-a"),
            .join("A", player: "p1"),
            .connect("B", session: "s-b"),
            .join("B", player: "p2"),
            .connect("C", session: "s-c"),
            .join("C", player: "p3"),
            .connect("D", session: "s-d"),
            .refusedJoin("D", player: "p4"),
            .bump("A", requestID: "bump-a", amount: 1),
            .liveCheckpoint,
            .disconnect("C"),
            .disconnect("B"),
            .disconnect("A"),
        ],
        outcomes: ["join-R": .error, "join-A": .reply, "join-B": .reply, "join-C": .reply, "join-D": .error, "bump-a": .reply],
        lifecycle: ["p1": [.join, .leave], "p2": [.join, .leave], "p3": [.join, .leave]]
    ),
    // The router returns before admission: no admission, no reply.
    routerRow("disconnect-before-admit", hold: .beforeAdmit, cells: .all, joinReply: .none, admitted: false),
    // After the router's admission step: admitted, then left. The join reaches the router's
    // `afterAdmit` only after its commit (at its tick on a tick land, #954 5c), whose reply went
    // out before the disconnect.
    routerRow("disconnect-after-admit", hold: .afterAdmit, cells: .all, joinReply: .reply, admitted: true),
    // The pre-admission case: the disconnect ends the attempt before it is queued, so the
    // queued join is refused as stale; neither OnJoin nor OnLeave runs.
    DiffScenario(
        name: "disconnect-before-keeper-admission",
        cells: .all,
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            .arm(.adapter(.admitJoinEntry)),
            .startJoin("A", player: "pa"),
            .reach(.adapter(.admitJoinEntry)),
            .disconnect("A"),
            .release(.adapter(.admitJoinEntry)),
            .awaitJoin("A"),
            .check("the attempt was refused as stale") { run in
                let refused = await run.adapter.staleJoinAttemptsRefused
                guard refused == 1 else { throw DiffRunFailure("staleJoinAttemptsRefused is \(refused)") }
            },
            .liveCheckpoint,
            .disconnect("B"),
        ],
        outcomes: ["join-B": .reply, "join-A": .none],
        lifecycle: ["pb": [.join, .leave]]
    ),
    // The connection ends while its join is held in the keeper, before the join's intake: the
    // join is voided (#1097, I1). Its steps read the attempt's end, so it stops before its
    // insert: no OnJoin, no OnLeave, nothing of A in the state, on the wire or in the record.
    // (Before the join queue split the disconnect waited in the queue behind the whole join:
    // A was admitted and then left, for a connection that was gone.)
    DiffScenario(
        name: "disconnect-during-keeper-join",
        cells: .all,
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            .arm(.keeper(.join)),
            .startJoin("A", player: "pa"),
            .reach(.keeper(.join)),
            // The join's start item holds the session's lane until the keeper's intake, so
            // the forwarded disconnect queues behind it; the router has already marked the
            // attempt's end. The lanes' places are the event (#546 B3-1c PR 4 plan D7).
            .startDisconnect("A"),
            lanePlaces(2, "the disconnect never queued behind the join's start"),
            .release(.keeper(.join)),
            .awaitDisconnectForwards,
            .awaitJoin("A"),
            .settleDisconnects,
            .check("the join was voided: A never entered the land") { run in
                let players = await run.keeper.currentState().players
                guard !players.contains("pa") else { throw DiffRunFailure("A is in the state after its voided join: \(players)") }
                try expect(await run.keeper.entrySession(for: PlayerID("pa")) == nil, "the voided join left an entry")
                try expect(await run.adapter.membershipSessionIDs(for: PlayerID("pa")).isEmpty, "the voided join left a member")
                let bookkeeping = await run.adapter.joinBookkeepingForTesting(SessionID("s-a"))
                try expect(!bookkeeping.expectedAdmission, "the voided join's record outlived its end")
            },
            .liveCheckpoint,
            .disconnect("B"),
        ],
        // The transport removed A's queue when the disconnect started, so no reply reaches A.
        outcomes: ["join-B": .reply, "join-A": .none],
        lifecycle: ["pb": [.join, .leave]]
    ),
    // A disconnect at the in-turn registration: after the keeper's admission and before the
    // join's answer. Since #546 B3-3d 1c-2c the answer is the credited mail, no lane item, so the
    // disconnect doesn't queue behind it: it runs at once, ends A's admission and leaves its
    // entry, and A's answer then finds the admission ended. A is never flipped and isn't a
    // member. (Until 1c-2c the disconnect queued behind the end, whose bind the transport's
    // ledger refused, #1272; that ledger branch keeps its row in AdapterLateRegistrationTests,
    // with the disconnect's forward held.)
    // Prerequisites: the run captures the join commits, and while `joinAnswerStep` holds
    // the runner waits for the keeper's input drain (a tick land steps the tick that applies
    // OnJoin there), so OnJoin's turn can't run after the end.
    DiffScenario(
        name: "disconnect-at-registration",
        cells: .all,
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            // The flip held (#546 B3-3d 1c-2b): the admission's step registers A, which would
            // otherwise flip in its commit step, before the disconnect this scenario puts first.
            .check("the flip is held") { run in await run.adapter.setJoinFlipHeldForTesting(true) },
            .arm(.adapter(.joinAnswerStep)),
            .startJoin("A", player: "pa"),
            .reach(.adapter(.joinAnswerStep)),
            .tick,
            .check("OnJoin's drain is idle") { run in await run.keeper.waitForInputDrainIdleForTesting() },
            .check("admitted, not flipped") { run in
                try expect(await run.adapter.isJoining(SessionID("s-a")), "A isn't admitted and joining")
                try expect(await !run.adapter.joinFlippedForTesting(attemptA1), "A1 flipped before its end")
            },
            .startDisconnect("A"),
            disconnectsDecided(1, "the disconnect never decided"),
            .release(.adapter(.joinAnswerStep)),
            .awaitDisconnectForwards,
            .awaitJoin("A"),
            .settleDisconnects,
            .check("ended by its disconnect: never flipped, the entry left") { run in
                try expect(await !run.adapter.joinFlippedForTesting(attemptA1), "A1 flipped for a removed connection")
                try expect(await run.adapter.membershipSessionIDs(for: PlayerID("pa")).isEmpty, "A stayed a member")
                try expect(await run.keeper.entrySession(for: PlayerID("pa")) == nil, "A's entry wasn't left")
                try expect(await !run.keeper.currentState().players.contains("pa"), "OnLeave didn't run for A")
            },
            .check("the flip hold lifted") { run in await run.adapter.setJoinFlipHeldForTesting(false, requestingSync: false) },
            .liveCheckpoint,
            .disconnect("B"),
        ],
        outcomes: ["join-B": .reply, "join-A": .none],
        lifecycle: ["pb": [.join, .leave], "pa": [.join, .leave]]
    ),    // A stale action reply after a leave: A's answer is held across A2's join and A2's own
    // pending action. A's request gets nothing on A or A2; A2 gets its reply.
    // An answer and the runner's sync aren't ordered by anything with the loops off (nor, in
    // production, by anything but timing: #658), so the row pins each order as its own row.
    staleActionReplyRow("stale-action-reply", answerFirst: true),
    staleActionReplyRow("stale-action-reply-diff-first", answerFirst: false),
    // #548: a teardown while the keeper's join holds. The ticket is issued at admission, after
    // the hold, so on main A's admission after the teardown yields a current ticket: the bug,
    // which the golden records. The branch's outcome is the #548 expected difference.
    DiffScenario(
        name: "teardown-during-keeper-join",
        cells: .all,
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            .arm(.keeper(.join)),
            .startJoin("A", player: "pa"),
            .reach(.keeper(.join)),
            .check("the teardown ran") { run in
                await run.adapter.endSessionTicketsForTeardown()
                try expect(await run.adapter.teardownTicketEnds == 1, "teardownTicketEnds isn't 1")
            },
            .arm(.router(.afterAdmit)),
            .release(.keeper(.join)),
            .reach(.router(.afterAdmit)),
            // Recorded, not asserted: on main it is true (#548), and the branch's fix makes it
            // false, which its #548 expected difference names. A check would fail the run there.
            .note("A has a current ticket after the teardown") { run in
                var current = false
                if let ticket = await run.adapter.sessionTicketForTesting(SessionID("s-a")) {
                    current = await run.adapter.ticketIsCurrentForTesting(ticket)
                }
                return .bool(current)
            },
            .release(.router(.afterAdmit)),
            .awaitJoin("A"),
            .connect("A2", session: "s-a2"),
            .flushOutbound,
            .join("A2", player: "pa"),
            .bump("A2", requestID: "bump-a2", amount: 1),
            .liveCheckpoint,
            .disconnect("A2"),
            .disconnect("B"),
        ],
        // join-A is recorded, not judged: on main A is admitted after the teardown (#548), and
        // the branch's fix refuses it; its frames carry the answer either way.
        // So is pa's lifecycle: [join, leave, join, leave] on main, A's and A2's; the fix
        // drops A's pair.
        outcomes: ["join-B": .reply, "join-A": .recorded(issue: "#548"), "join-A2": .reply, "bump-a2": .reply],
        lifecycle: ["pb": [.join, .leave]],
        recordedLifecycle: ["pa": "#548"]
    ),
    // In-turn: a phase the writer's backlog defers completes a ready join through the
    // writer-drain retry (#546 L2a), and only through it. B's join is made ready and held at
    // `joinSyncRequested`, before its own sync request; on a tick land the tick that applies
    // B's OnJoin is stepped while B is held at keeperJoinReturned, on a tickless one the drain
    // is awaited. The writer is held (the back-pressure override, which the retry's drain wait
    // also waits on); the sync's phase defers. The harness's own waits would wait for the held
    // retry, so B's frames are awaited on its connection, with its own request still held.
    // Mutant: drop the writer-drain retry's turn; B's frames never come.
    DiffScenario(
        name: "join-during-writer-backlog",
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "pa"),
            .flushOutbound,
            .bumpUnsynced("A", requestID: "bump-a", amount: 1),
            .connect("B", session: "s-b"),
            // B's flip held (#546 B3-3d 1c-2b): the admission's step registers B, which would
            // flip in that step's own sync phase, before the writer is held. Held, B is ready and
            // unflipped, and its end requests the sync turn this scenario holds; the hold is
            // lifted once the writer is held, so only the deferred phase's retry flips B.
            .check("hold B's flip") { run in await run.adapter.setJoinFlipHeldForTesting(true) },
            .arm(.adapter(.joinAnswerStep)),
            .arm(.adapter(.joinSyncRequested)),
            .startJoin("B", player: "pb"),
            .reach(.adapter(.joinAnswerStep)),
            .tickUnsynced,
            .check("B's OnJoin drain is idle") { run in await run.keeper.waitForInputDrainIdleForTesting() },
            .release(.adapter(.joinAnswerStep)),
            .reach(.adapter(.joinSyncRequested)),
            .check("hold the writer") { run in
                await run.adapter.setWriterBackPressureOverrideForTesting { true }
                await run.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
            },
            .check("the sync's phase defers") { run in
                let backlog = await run.adapter.syncSkipCounts().outboundBacklog
                let outcome = await run.adapter.syncNowReportingOutcome()
                try expect(outcome == .deferredBackPressure, "the phase's outcome is \(outcome)")
                let after = await run.adapter.syncSkipCounts().outboundBacklog
                try expect(after == backlog + 1, "the backlog skips went from \(backlog) to \(after)")
                let frames = await (try run.attempt("B")).connection.messages
                let responses = frames.filter { if case .joinResponse = $0.payload { true } else { false } }
                try expect(responses.isEmpty, "B has a JoinResponse while the writer is held")
            },
            .check("release the writer: the retry flips B") { run in
                await run.adapter.setWriterBackPressureOverrideForTesting(nil)
                let connection = try run.attempt("B").connection
                let joined = await connection.waitUntilFrames { messages in
                    messages.contains { if case .joinResponse = $0.payload { true } else { false } }
                }
                try expect(joined, "B got no JoinResponse after the writer drained")
                // The JoinResponse and the firstSync go out in the same phase, which flips B. The
                // text check reads JSON frames only.
                await run.router.waitForNoPendingFlipForTesting()
                if run.cell.encoding == .json {
                    try expect(await connection.waitForFirstSync(), "B got no firstSync after the writer drained")
                }
            },
            .release(.adapter(.joinSyncRequested)),
            .awaitJoin("B"),
            .liveCheckpoint,
            .check("one JoinResponse and one firstSync for B") { run in
                let connection = try run.attempt("B").connection
                let messages = await connection.messages
                let responses = messages.filter { if case .joinResponse = $0.payload { true } else { false } }.count
                try expect(responses == 1, "B has \(responses) JoinResponse(s)")
                // The text check reads JSON frames only; the goldens hold every cell's frames.
                if run.cell.encoding == .json {
                    let firstSyncs = await connection.frames.filter {
                        String(decoding: $0, as: UTF8.self).contains("\"firstSync\"")
                    }.count
                    try expect(firstSyncs == 1, "B has \(firstSyncs) firstSync(s)")
                }
            },
            .disconnect("B"),
            .disconnect("A"),
        ],
        outcomes: ["join-A": .reply, "join-B": .reply, "bump-a": .reply],
        lifecycle: ["pa": [.join, .leave], "pb": [.join, .leave]]
    ),
    // A sync cycle runs before the joiner's own sync request (#954 5c, F1): A's request is held
    // at `joinSyncRequested`, after its registration; a tick (and its cycle) runs there, then
    // the request goes. On the join flow the cycle after A's commit tick runs at the hold too.
    // The other order, the request before the cycle, is every other join's. Either way A gets
    // its JoinResponse, then its firstSync, and nothing before it; the run's record replays
    // with every sync output verified (`DiffRun.replayRecord`), so the live order is free.
    DiffScenario(
        name: "join-sync-request-after-cycle",
        // Tickless cells only (#546 B3-3d 1c-2b): a tick land's join flips in its commit tick and
        // requests no sync turn, so this scenario's premise doesn't exist there (it passed on a
        // tick cell only by timing). The held request against the tick is the adapter's r32b
        // (`JoinFlipBeforeCommitTests`, byte-identical in both orders); a tick join's client
        // bytes stay pinned by the other tick-cell scenarios (`two-players` among them).
        cells: DiffCellRule(syncModes: DiffSyncMode.allCases, landKinds: [.tickless]),
        steps: witnessJoins + [
            .connect("A", session: "s-a"),
            // A's flip held (#546 B3-3d 1c-2b): a join its admission's step flips asks for no
            // sync turn, so only a held flip reaches the request this scenario orders against the
            // cycle. The hold is lifted at the request, without a sync turn of its own.
            .check("hold A's flip") { run in await run.adapter.setJoinFlipHeldForTesting(true) },
            .arm(.adapter(.joinSyncRequested)),
            .startJoin("A", player: "pa"),
            .reach(.adapter(.joinSyncRequested)),
            .check("lift A's flip hold") { run in await run.adapter.setJoinFlipHeldForTesting(false, requestingSync: false) },
            .tick,
            .release(.adapter(.joinSyncRequested)),
            .awaitJoin("A"),
            .liveCheckpoint,
            .check("A's frames start with its JoinResponse, then its firstSync") { run in
                // The text check reads JSON frames only; the goldens hold every cell's frames.
                guard run.cell.encoding == .json else { return }
                let frames = await (try run.attempt("A")).connection.frames.map { String(decoding: $0, as: UTF8.self) }
                try expect(frames.count >= 2, "A has \(frames.count) frame(s)")
                try expect(frames[0].contains("\"joinResponse\""), "A's first frame isn't its JoinResponse: \(frames[0].prefix(80))")
                try expect(frames[1].contains("\"firstSync\""), "A's second frame isn't its firstSync: \(frames[1].prefix(80))")
            },
            .disconnect("A"),
            .disconnect("B"),
        ],
        outcomes: ["join-A": .reply, "join-B": .reply],
        lifecycle: ["pa": [.join, .leave], "pb": [.join, .leave]]
    ),
    // A land stop with players connected: the stop's per-session tasks are held at
    // `stopLeave`, before their leaves queue; A's is released first, so B's leave queues behind
    // A's. The stop is then held after its sessions' leaves were submitted and before the
    // keeper's shutdown, where a tick land steps the tick that applies them (the shutdown
    // drops a tick land's queued leaves, #512), so OnLeave runs A, then B.
    DiffScenario(
        name: "land-stop",
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "pa"),
            .connect("B", session: "s-b"),
            .join("B", player: "pb"),
            .bump("B", requestID: "bump-b", amount: 1),
            .liveCheckpoint,
            .arm(.router(.stopLeave(SessionID("s-a")))),
            .arm(.router(.stopLeave(SessionID("s-b")))),
            .arm(.stopSessionsClosed),
            .startStop,
            .reach(.router(.stopLeave(SessionID("s-a")))),
            .reach(.router(.stopLeave(SessionID("s-b")))),
            .check("neither leave is queued") { run in
                let lanes = await run.adapter.membershipLanesForTesting()
                try expect(lanes.allFree, "a membership operation took a place before the releases: \(lanes)")
                let decided = await AdapterTestPort(adapter: run.adapter).disconnectsDecided
                try expect(decided == 0, "\(decided) disconnect(s) decided before the releases")
            },
            .release(.router(.stopLeave(SessionID("s-a")))),
            disconnectsDecided(1, "A's disconnect never decided"),
            .release(.router(.stopLeave(SessionID("s-b")))),
            disconnectsDecided(2, "B's disconnect never decided"),
            .reach(.stopSessionsClosed),
            .tick,
            .release(.stopSessionsClosed),
            .awaitStop,
        ],
        outcomes: ["join-A": .reply, "join-B": .reply, "bump-b": .reply],
        lifecycle: ["pa": [.join, .leave], "pb": [.join, .leave]]
    ),
]

/// A's held action is answered after A disconnected and A2 (a fresh SessionID, #652) joined
/// as the same player: the stale answer reaches nobody. A2's own held action then ends with its
/// answer either before the sync that carries its state change (`answerFirst`) or after it,
/// with A2's answer held across that sync.
private func staleActionReplyRow(_ name: String, answerFirst: Bool) -> DiffScenario {
    let settle: [DiffStep] = answerFirst
        ? [.settleJobs]
        : [.settleJobsBeforeAnswers(heldAt: .adapter(.actionResponse)), .release(.adapter(.actionResponse))]
    // Armed again once A's answer is released (A's task already waits at the old gate). The
    // hook counts arrivals at the point from the start, so A2's answer is arrival 2.
    let holdA2: [DiffStep] = answerFirst ? [] : [.arm(.adapter(.actionResponse), arrival: 2)]
    return DiffScenario(
        name: name,
        cells: .all,
        steps: [
            .connect("A", session: "s-a"),
            .join("A", player: "pa"),
            .arm(.adapter(.actionResponse), arrival: 1),
            .held("A", requestID: "held-a", key: 1),
            .disconnect("A"),
            .reach(.adapter(.actionResponse)),
            // A fresh SessionID, as the server mints one per connection: a router join on a
            // SessionID whose disconnect ran is refused as stale (`endedSessions`), so the
            // same-session reconnect stays with `staleAnswerAfterReconnect`.
            .connect("A2", session: "s-a2"),
            .join("A2", player: "pa"),
            .held("A2", requestID: "held-a2", key: 2),
            .release(.adapter(.actionResponse)),
        ] + holdA2 + [
            // A's job was rejected at the leave; its resolver's end only releases it. The jobs
            // wait counts every job, so both gates open before the one settle.
            .openGate(2),
            .openGate(1),
        ] + settle + [
            .liveCheckpoint,
            .disconnect("A2"),
        ],
        outcomes: ["join-A": .reply, "held-a": .none, "join-A2": .reply, "held-a2": .reply],
        lifecycle: ["pa": [.join, .leave, .join, .leave]]
    )
}
/// At least `count` membership items hold a lane place (#546 B3-1c PR 4 plan D7: the lanes'
/// snapshot replaces the flows' `queued` hold as the event).
private func lanePlaces(_ count: Int, _ failure: String) -> DiffStep {
    .check("\(count) lane place(s)") { run in
        let port = AdapterTestPort(adapter: run.adapter)
        let reached = await withinHangBound {
            await port.waitForLanes { lanes in
                var ids = Set<UInt64>()
                for lane in lanes.sessions.values + [lanes.land] { // unordered: into-set-or-dict
                    switch lane.owner {
                    case .item(let id)?, .leaving(let id)?: ids.insert(id)
                    case nil: break
                    }
                    ids.formUnion(lane.queue)
                }
                return ids.count >= count
            }
        }
        try expect(reached, failure)
    }
}

/// At least `count` disconnects decided (`AdapterTestPort.disconnectsDecided`).
private func disconnectsDecided(_ count: Int, _ failure: String) -> DiffStep {
    .check("\(count) disconnect(s) decided") { run in
        let port = AdapterTestPort(adapter: run.adapter)
        try expect(await withinHangBound { await port.waitForDisconnectsDecided(count) }, failure)
    }
}

#endif

