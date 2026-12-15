#!/usr/bin/env bash
# P13 (rev 3, M2): a row for layer 2 (the pending answer's guard after its hold), which P12's
# M2-f left alive. Without the guard, a stale answer is still encoded; when its error reply
# can't encode, the land fails for a connection that already ended. The row: A's pending job
# is rejected by the disconnect's leave, its answer held at `.actionResponse`; the error reply's
# encode is faulted; released, the stale answer is dropped and the land's output gate stays
# open. Run in a clean clone (it appends to the test file, mutates TransportAdapter.swift and
# restores both with `git checkout`).
set -uo pipefail
LOG=$(mktemp)
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
TEST=Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
cat >> "$TEST" <<'SWIFT'

extension TransportAdapterActionJobTests {
    @Test("P13: a stale pending answer whose error reply can't encode is dropped, and the land doesn't fail")
    func p13StaleAnswerEncodeFaultDoesntFailTheLand() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        let answerHold = HeldGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) {
            await answerHold.arrive()
        }.hook)
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        try await bounded("A's answer is held") { await answerHold.waitUntilArrived() }
        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        answerHold.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(!f.adapter.outputGate.isClosed, "a stale answer's encode failure failed the land")
        AdapterJobGates.gate(a).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
    }
}
SWIFT
FIN_OLD='        guard actionResponseTickets.isCurrent(ticket) else { return }'
FIN_NEW='        // M2-f: guard removed'
replace() { python3 - "$TA" "$1" "$2" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert s.count(old) == 1, old
open(p, "w").write(s.replace(old, new))
PY
}
run() {
  echo "== $1"
  if swift build --build-tests > "$LOG" 2>&1; then
    swift test --skip-build --filter "TransportAdapterActionJobTests/p13StaleAnswerEncodeFaultDoesntFailTheLand" 2>&1 | grep -E "✔ Test|✘ Test|recorded an issue" | sed -E 's/ after [0-9.]+ seconds//'
  else
    echo "build failed"; grep -m 5 -E "error:" "$LOG" || true
  fi
}
run "control (no mutant)"
replace "$FIN_OLD" "$FIN_NEW"; run "M2-f"; replace "$FIN_NEW" "$FIN_OLD"
git checkout -- "$TA" "$TEST"
git diff --stat -- "$TA" "$TEST"
