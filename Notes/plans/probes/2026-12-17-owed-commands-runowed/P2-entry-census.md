# P2 — entry sites and owed-list readers at PR B's head

A source census, no execution. It names:
- every `beginEntry` site and every epilogue `runSegment` call in `TurnActor.swift`;
- every deferred `binding.delivery.append`, including the batch closure that reruns a segment (`skipReceive: true`);
- every reader of today's owed list (`flowTakeOwed`, `flows.owed`).

Commands (`R` = the header's commit):

    git show $R:Sources/SwiftStateTurns/TurnActor.swift | grep -n -E "beginEntry\(|runSegment\(|binding.delivery.append|skipReceive: true"
    git grep -n "flowTakeOwed()" $R -- Sources
    git grep -l -E "flowTakeOwed|flows\.owed" $R -- Tests

Answer: 11 entry functions, whose epilogues come in three shapes (conditional `if core.rt.dirty { runSegment() }`, unconditional `runSegment()`, and the nested query's `if !core.inSegment, core.rt.dirty`). One deferred batch closure reruns a segment outside any entry (line 1358). `flowTakeOwed` has no caller in `Sources`; only two test files read the owed list.
