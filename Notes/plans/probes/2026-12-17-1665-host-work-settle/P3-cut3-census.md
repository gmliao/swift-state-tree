# P3-cut3-census

Cut 3's starting point at main, read at the repository root. It lists what cut 3 removes, the host-work sites cut 1 left in place for it, and every caller of the wait it keeps, by test target. Source census only; no scheduling is inferred.

```python
import subprocess
from pathlib import Path

def show(path, *needles):
    lines = Path(path).read_text().splitlines()
    for needle in needles:
        hits = [(n, x.strip()) for n, x in enumerate(lines, 1)
                if needle in x and not x.strip().startswith("//")]
        print(f"{needle!r}: {len(hits)}")
        for n, line in hits:
            print(f"  {path}:{n} {line}")

ta = "Sources/SwiftStateTreeTransport/TransportAdapter.swift"
show(ta, "joinAnswerOwedInFlight", "joinAnswerOwedIdleWaiters", "joinAnswerOwedEnded()",
     "beginHostWork(category: .joinFollowUp)", "endHostWork(followUpWork)",
     "joinAnswerPostOwed", "parkTestHold", "joinAnswerWorkBusy")
callers = subprocess.run(["git", "grep", "-c", "waitForJoinAnswerOwedIdleForTesting", "--", "Tests", "Sources"],
                         capture_output=True, text=True, check=True).stdout.split()
total = 0
for row in callers:
    path, count = row.rsplit(":", 1)
    total += int(count)
    print(f"caller {path}: {count}")
print(f"callers total: {total} in {len(callers)} files")
```
