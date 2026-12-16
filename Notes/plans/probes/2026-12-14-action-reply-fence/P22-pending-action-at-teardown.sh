#!/usr/bin/env bash
# P22 (#1312 M2, plan rev 6 §5.3, Review's S2 on #1621): a pending action at the land's
# teardown. A joined session's action with a held resolver comes back pending; then the
# keeper's forceShutdown runs while the resolver is held. What does the session get, does the
# adapter's teardown (`endSessionTicketsForTeardown`) run, and is the keeper's slot read?
# Throwaway row before `disconnectDropsPendingResponses`; builds, runs three times, removes itself.
set -uo pipefail
LOG=$(mktemp)
TEST=Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
ROW=$(mktemp)
cat > "$ROW" <<'SWIFT'
    @Test("PROBE P22: a pending action at the land's teardown")
    func probeP22PendingActionAtTeardown() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        let baseline = await f.answers(for: s1)
        let shutdown = Task { await f.keeper.forceShutdown() }
        let returnedHeld = await raceDeadline(.seconds(3)) { await shutdown.value }
        let returned: Bool
        if case .finished = returnedHeld { returned = true } else { returned = false }
        print("PROBE P22 forceShutdown returned within 3 s while A's resolver was held: \(returned)")
        AdapterJobGates.gate(a).open()
        try await bounded("shutdown") { await shutdown.value }
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        let after = await f.answers(for: s1)
        print("PROBE P22 teardownTicketEnds=\(await f.adapter.teardownTicketEnds) new answers=\(Array(after.dropFirst(baseline.count)))")
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        print("PROBE P22 keeper jobs=\(await f.keeper.actionJobCountsForTesting())")
    }

SWIFT
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
anchor = '    @Test("A disconnect with held actions: nothing is sent to the session, no task stays tracked, the keeper\'s slots are read")'
assert s.count(anchor) == 1, "anchor"
open(p, "w").write(s.replace(anchor, open(r).read() + anchor))
PY
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
if swift build --build-tests > "$LOG" 2>&1; then
  for i in 1 2 3; do
    timeout 300 swift test --skip-build --filter probeP22PendingActionAtTeardown > "$LOG.run" 2>&1
    echo "== run $i"; sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E "PROBE P22|Test run with|✘|✔ Test \"PROBE" | cut -c1-260
  done
else
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
fi
python3 - "$TEST" "$ROW" <<'PY'
import sys
p, r = sys.argv[1:3]
s = open(p).read()
row = open(r).read()
assert s.count(row) == 1, "remove"
open(p, "w").write(s.replace(row, ""))
PY
git diff --stat -- "$TEST"
