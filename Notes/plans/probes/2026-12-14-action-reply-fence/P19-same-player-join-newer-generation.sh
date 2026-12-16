#!/usr/bin/env bash
# P19 (#1312 M2 q2g, W2): the public performJoin(connectionGeneration:) for an already-joined
# same-player session, with a newer generation, while the old connection is live and its
# action's answer is held at `.actionResponse`. Does the in-step admission's bind (W2) replace
# the live connection generation, and does the held answer reach the newer one? Throwaway row
# before `staleAnswerAfterReconnect`; builds, runs three times, removes itself.
set -uo pipefail
LOG=$(mktemp)
TEST=Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
ROW=$(mktemp)
cat > "$ROW" <<'SWIFT'
    @Test("PROBE P19: a same-player performJoin with a newer generation on a joined session while its answer is held")
    func probeP19SamePlayerJoinNewerGeneration() async throws {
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
        let before = await f.adapter.connectionGenerations[s1]
        // The same player joins again on the same session ID with a newer generation (W2).
        let keeper = f.keeper, adapter = f.adapter
        let secondJoin = Task { () -> String in
            do {
                let second = try await joinSteppingTicksOnTickLand(keeper) { try await adapter.performJoin( // keeper-entry: allow probe
                    playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:]),
                    clientID: c1, sessionID: s1, authInfo: nil, connectionGeneration: 2,
                    joinResponse: testJoinResponseBuilder(landID: "adapter-job")) }
                return "returned \(String(describing: second))"
            } catch {
                return "threw \(error)"
            }
        }
        let finished = await withinHangBound { _ = await secondJoin.value }
        let outcome = finished ? await secondJoin.value : "hung"
        let after = await f.adapter.connectionGenerations[s1]
        print("PROBE P19 second join: \(outcome) generation before=\(String(describing: before)) after=\(String(describing: after))")
        // The old connection's disconnect, by its generation.
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1)
        let joinedNow = await f.adapter.isJoined(sessionID: s1)
        print("PROBE P19 after old disconnect: joined=\(joinedNow) generation=\(String(describing: await f.adapter.connectionGenerations[s1]))")
        answerHold.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        let leaked = await f.answers(for: s1) != baseline
        print("PROBE P19 answer A reached the session after the second join: \(leaked)")
        #expect(after == before, "W2 replaced the live connection generation")
        #expect(!leaked, "the held answer A reached the session after the newer join")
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
    timeout 300 swift test --skip-build --filter probeP19SamePlayerJoinNewerGeneration > "$LOG.run" 2>&1
    echo "== run $i"; grep -E "PROBE P19|Test run with|✘|✔ Test \"PROBE" "$LOG.run" | cut -c1-260
  done
else
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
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
