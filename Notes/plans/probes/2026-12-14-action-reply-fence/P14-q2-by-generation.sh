#!/usr/bin/env bash
# P14 (rev 4, M2's q2 by generation): an old connection's pending answer after a newer
# connection registered under the same SessionID and the old connection's disconnect, by its
# generation, changed nothing (#911). Nothing ends the old connection's action ticket, so the
# answer passes every check and reaches the newer connection. The row inserts itself before
# `staleAnswerAfterReconnect`, builds, runs three times, and removes itself by reverse replace.
# Run in a clean clone at the commit in the first output line.
set -uo pipefail
LOG=$(mktemp)
TEST=Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
ROW=$(mktemp)
cat > "$ROW" <<'SWIFT'
    // P-1312-q2g (throwaway probe): the newer connection registers under the ID before the old
    // connection's disconnect lands, so that disconnect (by the old generation, #911) changes
    // nothing, and nothing ends the old connection's action ticket.
    @Test("PROBE q2g: an old connection's held answer, after a newer connection registered under its ID and the old disconnect was a no-op")
    func probeStaleAnswerAfterGenerationReplace() async throws {
        let f = await makeFixture()
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let joined = try await joinSteppingTicksOnTickLand(f.keeper) { try await f.adapter.performJoin( // keeper-entry: allow probe
            playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:]),
            clientID: c1, sessionID: s1, authInfo: nil, connectionGeneration: 1,
            joinResponse: testJoinResponseBuilder(landID: "adapter-job")) }
        _ = try #require(joined)
        let a = AdapterJobGates.freshKey()
        let answerHold = HeldGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) {
            await answerHold.arrive()
        }.hook)
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        AdapterJobGates.gate(a).open()
        try await bounded("A's answer is held") { await answerHold.waitUntilArrived() }
        let baseline = await f.answers(for: s1)
        // A newer connection takes the ID (generation 2) before the old disconnect lands.
        let registered = await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: PlayerID("p1"), authInfo: nil, connectionGeneration: 2)
        let generationNow = await f.adapter.connectionGenerations[s1]
        print("PROBE q2g registered=\(registered) generation=\(String(describing: generationNow))")
        // The old connection's disconnect, by its generation: a no-op now (#911).
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1)
        let joinedNow = await f.adapter.isJoined(sessionID: s1)
        print("PROBE q2g after old disconnect: joined=\(joinedNow)")
        answerHold.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == baseline, "the newer connection got the old connection's answer A")
    }
SWIFT
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
anchor = '    @Test("An old connection\'s pending answer, held until the SessionID reconnected with a new pending action, is dropped")\n'
assert s.count(anchor) == 1, "anchor"
open(p, "w").write(s.replace(anchor, open(r).read() + "\n" + anchor))
PY
if swift build --build-tests > "$LOG" 2>&1; then
  for i in 1 2 3; do
    swift test --skip-build --filter probeStaleAnswerAfterGenerationReplace > "$LOG.run" 2>&1
    echo "== run $i"; grep -E "PROBE q2g|Test run with|✘" "$LOG.run"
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
