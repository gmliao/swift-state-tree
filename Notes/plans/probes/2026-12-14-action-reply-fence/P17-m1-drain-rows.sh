#!/usr/bin/env bash
# P17 (rev 5, M1's prep): today's drain against M1's rows. Two throwaway rows join the existing
# drain rows in JoinPendingInboundTests.swift (whose private harness they use): m1-end, a frame
# that arrives while the drain holds its last frame popped but not yet dispatched (held at
# `.inboundDrainDispatch`, arrival 2; rev 5.1, Review F1: held after the last dispatch, the row
# pinned nothing), queued and applied last;
# lanes, another session's join while a drain is held before its dispatch
# (`.inboundDrainDispatch`). The run takes the two pending-inbound suites (the existing m1, m2,
# m3 and m5 rows with them), three times, then removes the rows by reverse replace. Run in a
# clean clone at the commit in the first output line.
set -uo pipefail
LOG=$(mktemp)
TEST=Tests/SwiftStateTreeTransportTests/JoinPendingInboundTests.swift
ROW=$(mktemp)
cat > "$ROW" <<'SWIFT'
    // M1 prep (throwaway probe rows, #1312 §2).
    // m1-end: a frame that arrives while the drain holds its last frame popped but not yet
    // dispatched (`.inboundDrainDispatch`, arrival 2: the queue is empty, the drain still runs)
    // queues behind it and is applied last (Review F1 on #1601: held after the last dispatch,
    // the row didn't pin this).
    @Test("PROBE M1 m1-end: a frame while the drain holds its last popped frame queues behind it")
    func probeM1FrameRightAfterTheLastDispatch() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let gate = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 2) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1), "the drain never popped its last frame")
        let queuedBefore = await h.adapter.inboundAfterFlipCount(h.session)
        try await h.send("late")
        let queuedAfter = await h.adapter.inboundAfterFlipCount(h.session)
        print("PROBE M1 m1-end queuedBefore=\(String(describing: queuedBefore)) queuedAfter=\(String(describing: queuedAfter))")
        #expect(queuedAfter == 1, "the frame wasn't queued behind the drain's popped frame")
        gate.open()
        #expect(await h.connection.wait { $0.messages.filter { $0.kind == .actionResponse }.count == 3 }, "the three actions are answered")
        let log = await h.log
        print("PROBE M1 m1-end log=\(log)")
        #expect(log == ["joined", "a", "b", "late"])
    }

    // lanes: a drain held before its dispatch doesn't hold another session's join.
    @Test("PROBE M1 lanes: another session's join completes while a drain is held")
    func probeM1DrainHoldsNoMembershipLane() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        try await h.send("a")
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        let s2 = SessionID("s-other")
        _ = await h.transport.handleConnection(sessionID: s2, connection: PendingConnection())
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-2", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p2", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let joined = await withinHangBound {
            await h.transport.handleIncomingMessage(sessionID: s2, data: join)
        }
        let members = await h.adapter.membershipSessionIDs(for: PlayerID("p2"))
        let drainHeld = await h.adapter.inboundDrainsRunningForTesting()
        let logNow = await h.log
        print("PROBE M1 lanes joinReturned=\(joined) p2members=\(members) drainsRunning=\(drainHeld) log=\(logNow)")
        #expect(joined && members == [s2], "another session's join waited for the held drain")
        gate.open()
    }


SWIFT
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
anchor = '    @Test("A frame sent while its drain dispatches the first deferred one waits behind the rest")\n'
assert s.count(anchor) == 1, "anchor"
open(p, "w").write(s.replace(anchor, open(r).read() + "\n" + anchor))
PY
if swift build --build-tests > "$LOG" 2>&1; then
  for i in 1 2 3; do
    swift test --skip-build --filter "JoinPendingInboundTests|JoinFlipHeldSyncTests|probeM1" > "$LOG.run" 2>&1
    echo "== run $i"; grep -E "PROBE M1|Test run with|✘" "$LOG.run"
  done
else
  echo "build failed"; grep -m 5 "error:" "$LOG"
fi
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
row = open(r).read() + "\n"
assert s.count(row) == 1, "remove"
open(p, "w").write(s.replace(row, ""))
PY
git diff --stat -- "$TEST"
