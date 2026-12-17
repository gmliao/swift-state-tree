# P1-boundaries

Read the baseline at the repository root. This checks the source sites for the two wait paths, flush, reply and transfer. It does not measure scheduling.

```python
from pathlib import Path

def show(file, *needles):
    lines = Path("Sources", file + ".swift").read_text().splitlines()
    for needle in needles:
        hits = [(n, x.strip()) for n, x in enumerate(lines, 1)
                if needle in x and not x.strip().startswith("//")]
        assert hits, needle
        for n, line in hits:
            print(f"{file}:{n} {line}")

show("SwiftStateTurns/Runtime", "count += untrackedEffects")
show("SwiftStateTurns/TurnActor", "core.rt.pendingCount(kinds", "core.checkSettleWaiters()",
     "flush(outputs)", "waiter.resume(with: result)")
show("SwiftStateTurns/TurnCore", "checkSettleWaiters()")
show("SwiftStateTurns/SettleWait", "waiter.tryAnswer(view)", "parkedUntracked +=", "parkedUntracked -=")
show("SwiftStateTree/Runtime/KeeperMachine", "pruneJoinRows(")
show("SwiftStateTree/Runtime/KeeperJoinFlow", "replied?()")
show("SwiftStateTreeTransport/TransportAdapter", "keeper.makeJoin(", "try await handle.outcome()",
     "joinAnswerPostOwed +=", "credit.post(.joinAnswered", "joinAnswerPostOwed -=",
     "joinAnswerOwedInFlight +=", "joinAnswerOwedInFlight -=")
```
