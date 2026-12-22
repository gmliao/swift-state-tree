// #546 B3-1c PR 1, commit 6: the plan's rows (#1698 §5) not pinned by an earlier commit.
// D-mail is the flipped D3 and K1-prefix rows (KeeperOnlyLeaveRetireTests,
// SupersedeCloseOrderTests); O1–O6 are commit 5's (OutboundSplitTests, r23i-writer); R1 is
// AdapterSessionsTests; #1705 is SupersedeLogReentryTests.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import Testing

private let sourceRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/SwiftStateTreeTransport")

/// The non-comment lines of the transport module's files whose names pass `include`.
private func sourceLines(_ include: (String) -> Bool) throws -> [(file: String, line: String)] {
    let files = try FileManager.default.contentsOfDirectory(atPath: sourceRoot.path).filter { $0.hasSuffix(".swift") && include($0) }.sorted()
    var lines: [(String, String)] = []
    for file in files {
        let text = try String(contentsOf: sourceRoot.appendingPathComponent(file), encoding: .utf8)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            lines.append((file, String(line)))
        }
    }
    return lines
}

@Suite("The model move's rows (#546 B3-1c PR 1, #1698 §5)")
struct ModelMoveRowsTests {
    let s = SessionID("s"), p = PlayerID("p"), q = PlayerID("q")

    /// B1, "both readers": the acts and the model's readers read one copy. The adapter keeps no
    /// stored mirror of a moved table: every one of them lives in `AdapterSessions`, and the
    /// adapter reads it through `sessionsRead`/`members` (a copy taken at the read, no field).
    /// The row catches a stored mirror under one of the listed names (the moved tables' names,
    /// old and new); a mirror under another name passes it, so a review reads new stored fields.
    @Test("B1: the adapter stores no mirror of a moved table")
    func noHostMirror() throws {
        let moved = ["players", "clients", "sessionsByPlayer", "admittedTickets", "versionByPlayer", "versionBySession",
                     "slotToPlayer", "playerToSlot", "connectionGenerations", "endedSessions", "ended", "sessionTickets",
                     "tickets", "inboundClosedSessions", "inboundClosed", "memberJoinAttempts", "joinAttempts",
                     "joinStarts", "pendingJoinStarts", "routerAnswerOwed", "joiningSessions", "joining",
                     "membershipCoordinator"]
        let stored = try #require(try? NSRegularExpression(pattern: #"^    (?:package |private |fileprivate |internal )?(?:private\(set\) |package\(set\) )?(?:var|let) (\w+)\s*[:=]"#))
        var found: [String] = []
        for (file, line) in try sourceLines({ $0.hasPrefix("TransportAdapter") }) {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = stored.firstMatch(in: line, range: range), let name = Range(match.range(at: 1), in: line) else { continue }
            if moved.contains(String(line[name])) { found.append("\(file): \(line.trimmingCharacters(in: .whitespaces))") }
        }
        #expect(found.isEmpty, "a host mirror of a moved table: \(found)")
    }

    /// A1: the authentication cache stays the host's (no step reads it) and a session's end
    /// removes it.
    @Test("A1: no model file names AuthenticatedInfo")
    func authStaysOnTheHost() throws {
        let hits = try sourceLines({ $0.hasPrefix("AdapterMachine") }).filter { $0.line.contains("AuthenticatedInfo") }
        #expect(hits.isEmpty, "a model file reads the auth cache: \(hits.map(\.file))")
    }

    /// A1, its runtime half: a connect caches the authentication (a reconnect replaces it,
    /// nil included: #1159's rows), and the session's end removes it.
    @Test("A1: a session's end removes its cached authentication")
    func authRemovedAtTheEnd() async throws {
        let f = try await HostRemovalFixture()
        let client = ClientID("c")
        await f.adapter.onConnect(sessionID: s, clientID: client, authInfo: AuthenticatedInfo(playerID: "p"))
        #expect(await f.adapter.authInfoBySession[s] != nil, "control: the connect cached nothing")
        await f.adapter.onDisconnect(sessionID: s, clientID: client)
        #expect(await f.adapter.authInfoBySession[s] == nil, "the end left the authentication behind")
        await f.keeper.forceShutdown()
    }

    /// S1: the start key carries the attempt's identity. After a restart under the same session
    /// ID, the old attempt's take (its key) doesn't match the new start's owed answer.
    @Test("S1: an old attempt's key doesn't take a restarted attempt's owed answer")
    func startKeyCarriesIdentity() {
        var sessions = AdapterSessions()
        _ = sessions.apply(.oweRouterAnswer(s, startKey: 1))
        _ = sessions.apply(.endWithoutAnswer(s, closesInbound: false, closingAttempt: nil))
        _ = sessions.apply(.oweRouterAnswer(s, startKey: 2))
        guard case .took(let oldTook) = sessions.apply(.takeRouterAnswer(s, startKey: 1)) else { Issue.record("no .took"); return }
        #expect(!oldTook, "the old attempt took the restarted attempt's answer")
        #expect(sessions.routerAnswerOwed[s] == 2)
        guard case .took(let newTook) = sessions.apply(.takeRouterAnswer(s, startKey: 2)) else { Issue.record("no .took"); return }
        #expect(newTook)
        #expect(sessions.routerAnswerOwed[s] == nil)
    }

    /// I-mail: a host fail of a join decided on a read (the overflow's defer branch, a flip
    /// timeout) re-checks the ticket in its step: a join that a mail stepped at the query's take
    /// flipped or replaced isn't failed.
    @Test("I-mail: .failJoin's step re-checks the ticket after the take")
    func failJoinRechecksTheTicket() throws {
        var sessions = AdapterSessions()
        guard case .ticket(let first) = sessions.apply(.issueTicket(s)) else { Issue.record("no ticket"); return }
        let decision = JoiningDecision(playerID: p, playerSlot: 0, ticket: first,
                                       inTurn: InTurnJoinDecision(joinSequence: nil, order: 0, joinResponse: Data(), consumed: false))
        _ = sessions.apply(.recordJoining(s, decision))
        // Flipped (its record dropped) at the take: no fail.
        var flipped = sessions
        _ = flipped.apply(.dropJoining(s))
        guard case .took(let failedFlipped) = flipped.apply(.failJoin(s, ticket: first)) else { Issue.record("no .took"); return }
        #expect(!failedFlipped, "a flipped join was failed")
        // Replaced by a later join's ticket: no fail of the new one.
        var replaced = sessions
        guard case .ticket(let second) = replaced.apply(.issueTicket(s)) else { Issue.record("no ticket"); return }
        _ = replaced.apply(.recordJoining(s, JoiningDecision(playerID: p, playerSlot: 0, ticket: second, inTurn: decision.inTurn)))
        guard case .took(let failedReplaced) = replaced.apply(.failJoin(s, ticket: first)) else { Issue.record("no .took"); return }
        #expect(!failedReplaced, "a replaced join was failed by the old ticket")
        #expect(replaced.joining[s]?.inTurn.failed == false)
        // Unchanged: failed.
        guard case .took(let failed) = sessions.apply(.failJoin(s, ticket: first)) else { Issue.record("no .took"); return }
        #expect(failed)
        #expect(sessions.joining[s]?.inTurn.failed == true)
    }

    /// M2′: an act's unbind is visible to a validate in the next step: the same copy. A session
    /// ended by its detach's step is no longer bound when the next join start's checks run.
    @Test("M2′: a session's end is what the next start's checks read")
    func endVisibleToTheNextStep() {
        var sessions = AdapterSessions()
        _ = sessions.registerPlayer(s, p, ticket: .unfenced)
        // Model a live accepted generation, as the old mapped-start control did.
        var item = MembershipItem(session: s, joinStart: true)
        item.key = 1
        item.playerID = q
        item.generation = 1
        sessions.joinStarts[1] = JoinStartProjection(sessionID: s, clientID: ClientID("c"),
                                                     connectionGeneration: 1, joinAttempt: nil)
        let reads = StartReads(item: item, connectionLive: true, attemptEnded: false, startGeneration: 1)
        guard case .refuse(JoinStartRefusal.alreadyJoined(let bound)) = sessions.validateStart(reads) else {
            Issue.record("control: the session was not bound")
            return
        }
        #expect(bound == p)
        let ended = sessions.endSession(s, generation: nil, marksAttemptLeft: false)
        #expect(ended != nil)
        guard case .accept = sessions.validateStart(reads) else {
            Issue.record("the next step didn't see the end")
            return
        }
    }

    /// K2: a session's end reads the player's version before its invalidate, so the host counts
    /// the player's queued events at the version they were stamped with (main counted them
    /// before its invalidate). The adapter's own count is logged only when the player keeps
    /// another session, which `.replaceOld` (#531) makes unreachable through a join, so the row
    /// pins the mechanism in the model.
    @Test("K2: the end's facts carry the player's version from before the invalidate")
    func playerVersionBeforeTheInvalidate() throws {
        var sessions = AdapterSessions()
        let other = SessionID("t")
        _ = sessions.registerPlayer(s, p, ticket: .unfenced)
        _ = sessions.registerPlayer(other, p, ticket: .unfenced)
        let before = try #require(sessions.versionByPlayer[p])
        let ended = sessions.endSession(s, generation: nil, marksAttemptLeft: false)
        let facts = try #require(ended)
        #expect(facts.playerVersion == before)
        #expect(sessions.versionByPlayer[p] != before, "control: the invalidate didn't move the version")
        #expect(sessions.sessionIDs(for: p) == [other], "the other session lost the player")
    }

    /// N1: every write to the moved tables is a query (an answered, in-segment or nested entry
    /// whose refusal fails the land), never a send: a nested send refuses its owes (0a H3).
    @Test("N1: no moved-state write goes through a send")
    func writesAreQueries() throws {
        let sends = try sourceLines({ _ in true }).filter { _, line in
            (line.contains("coreSend(") || line.contains("checkedSend(") || line.contains("send(."))
                && (line.contains(".sessions(") || line.contains(".endSession(") || line.contains(".endSuperseded(")
                    || line.contains(".closeEnds(") || line.contains(".teardownEnds(") || line.contains(".landFailedEndsMembership") || line.contains(".landFailed)") || line.contains(".finalClose(")
                    || line.contains(".writersDropped(") || line.contains(".closeInboundQueue("))
        }
        #expect(sends.isEmpty, "a moved-state write through a send: \(sends.map(\.file))")
    }
}
