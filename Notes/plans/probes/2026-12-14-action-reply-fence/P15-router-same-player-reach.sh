#!/usr/bin/env bash
# P15 (rev 4.1, §5.2's reach): through the router and the transport (public paths only), a
# same-player rejoin on the same SessionID while the old connection's forwarded disconnect is
# held at `.disconnectForwarding`. Does the newer connection's generation reach the adapter
# before the old forward lands, so that the old disconnect is a no-op (#911)? Both arguments:
# the land authenticates players (the rejoin authenticated as the same player) or not (the
# rejoin names the same player). The row inserts itself into JoinPlayerIdentityTests.swift
# beside the #1159 rows (whose private fixture it uses), builds, runs three times, and removes
# itself by reverse replace. Run in a clean clone at the commit in the first output line.
set -uo pipefail
LOG=$(mktemp)
TEST=Tests/SwiftStateTreeTransportTests/JoinPlayerIdentityTests.swift
ROW=$(mktemp)
cat > "$ROW" <<'SWIFT'
    // P15 (throwaway probe, #1312 §5.2's reach): a same-player rejoin on the same ID, through the
    // router and the transport, while the old connection's forwarded disconnect is held.
    @Test("PROBE P15: a same-player rejoin on the same ID before the old disconnect's forward lands", arguments: [true, false])
    func probeSamePlayerRejoinBeforeTheForward(authenticating: Bool) async throws {
        let (transport, router, manager) = try await reuseRouter(authenticating: authenticating)
        let instance = "p15-\(authenticating)-\(UUID().uuidString)"
        let atForward = TestGate(), forwarded = TestGate()
        forwarded.open()
        defer { atForward.open() }
        await router.installHolds { point in
            switch point {
            case .disconnectForwarding: await atForward.arrive()
            case .disconnectForwarded: await forwarded.arrive()
            default: break
            }
        }
        let log = EventLog()
        let s = SessionID("s-\(instance)")
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("first", log), authInfo: AuthenticatedInfo(playerID: "old"))
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: authenticating ? nil : "old"))
        try #require(await log.waitFor("first join ok old"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: s))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter
        let firstGeneration = await adapter.connectionGenerations[s]

        await transport.handleDisconnection(sessionID: s)
        try #require(await atForward.waitForArrivals(1), "the forward never reached its hold")
        // The same player rejoins on the same ID: authenticated as "old", or naming "old".
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("second", log), authInfo: authenticating ? AuthenticatedInfo(playerID: "old") : nil)
        let secondGeneration = await transport.connectionGeneration(for: s)
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: authenticating ? nil : "old"))
        let answered = await log.waitFor { $0.contains { $0.hasPrefix("second join") || $0.hasPrefix("second error") } }
        let beforeForward = await adapter.connectionGenerations[s]
        let joinedBefore = await adapter.isJoined(sessionID: s)
        print("PROBE P15 auth=\(authenticating) answered=\(answered) events=\(log.events) first=\(String(describing: firstGeneration)) second=\(String(describing: secondGeneration)) adapterBeforeForward=\(String(describing: beforeForward)) joined=\(joinedBefore)")

        atForward.open()
        try #require(await forwarded.waitForArrivals(1), "the forward never finished")
        let afterForward = await adapter.connectionGenerations[s]
        let joinedAfter = await adapter.isJoined(sessionID: s)
        let members = await adapter.membershipSessionIDs(for: PlayerID("old"))
        print("PROBE P15 auth=\(authenticating) after the old forward: adapter=\(String(describing: afterForward)) joined=\(joinedAfter) members=\(members)")
        // §5.2's gap needs both: the newer generation registered before the old forward, and the
        // old forward then a no-op that leaves the session joined.
        let gap = beforeForward == secondGeneration && secondGeneration != firstGeneration && joinedAfter
        #expect(!gap, "the newer connection's generation replaced the old one before the old disconnect landed, and that disconnect changed nothing")
        await land.keeper.forceShutdown()
    }
SWIFT
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
anchor = "    /// The router's call for a session takes the router's value as the session's\n"
assert s.count(anchor) == 1, "anchor"
open(p, "w").write(s.replace(anchor, open(r).read() + "\n" + anchor))
PY
if swift build --build-tests > "$LOG" 2>&1; then
  for i in 1 2 3; do
    swift test --skip-build --filter probeSamePlayerRejoinBeforeTheForward > "$LOG.run" 2>&1
    echo "== run $i"; grep -E "PROBE P15|Test run with|✘" "$LOG.run"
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
