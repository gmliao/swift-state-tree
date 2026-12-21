# P1-census

Every adapter→keeper conversation site in the adapter (S1–S6 in the plan), and the receiver-side mechanisms the plan leans on. Read at the repository root; source census only, no scheduling inferred.

```python
from pathlib import Path

def show(path, *needles):
    lines = Path(path).read_text().splitlines()
    for needle in needles:
        hits = [(n, x.strip()) for n, x in enumerate(lines, 1)
                if needle in x and not x.strip().startswith("//") and not x.strip().startswith("///")]
        print(f"{path} {needle!r}: {len(hits)}")
        for n, line in hits:
            print(f"  :{n} {line[:150]}")

ta = "Sources/SwiftStateTreeTransport/TransportAdapter.swift"
show(ta, "keeper.makeJoin(", "try await keeper.leaveEntry(", "try await keeper.leaveEntryOrIdentity(",
     "try await keeper.leave(", "keeper.leaveEntry(playerID", "await keeper.requestJoinSyncTurn()",
     "keeper.wakeVoidedJoins()", "requestEntryRelist()", "attemptEnded = { end.isEnded }",
     "inserted = { end.markInserted() }", "beginHostWork(category: .joinAnswer)", "Task {")
show("Sources/SwiftStateTree/Runtime/LandKeeper.swift", "package nonisolated func makeJoin(", "let task = Task {")
show("Sources/SwiftStateTree/Runtime/KeeperOwner.swift", "try await ensureInitialized()",
     "await keeperHolds.holds.at(.leave)", "callNoted(.leave(who)", "callNoted(.join(call)",
     "cancellation.set()", "credits.postVoid()", "sendNoted(.joinCallerCancelled)")
show("Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift", "var callerCancelled: Bool")
show("Sources/SwiftStateTree/Runtime/KeeperMachine.swift", "enum KeeperMail", "case joinVoided",
     "case relistEntries", "case landFailure(", "case landFailureSubmitted(", "case landFailureClaimed(")
show("Sources/SwiftStateTree/Runtime/KeeperLeaveFlow.swift", "takeoverLeave")
show("Sources/SwiftStateTurns/FlowBuilder.swift", "caller: nil")
show("Sources/SwiftStateTurns/TurnMailbox.swift", "MailCredit")
show("Sources/SwiftStateTurns/TurnActor.swift", "func reserveMail")
show("Sources/SwiftStateTurns/Flow.swift", "func flowEnd(")
```
