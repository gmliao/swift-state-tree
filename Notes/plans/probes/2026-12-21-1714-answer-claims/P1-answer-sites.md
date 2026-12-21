# P1-answer-sites

Who touches a routed join's answer today, by function: the takers of the router's owed answer, PR 3's interim, the adapter's sends of join answers and their closes, and the router's join-answer sends. Read at the repository root; source census only. Rerun at the B3-1c PR 4 base before the implementation (#1714: "re-run it at the base this PR starts from").

```python
import re
from pathlib import Path

needles = ["takeRouterAnswer", "routerAnswerOwed", "markAnsweredByClose", "isAnsweredByClose",
           "dropRouterAnswerHost", "sendJoinError(", ".joinResponse(requestID"]
func_re = re.compile(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)")
for path in sorted(Path("Sources/SwiftStateTreeTransport").glob("*.swift")):
    lines = path.read_text().splitlines()
    current = "-"
    for n, line in enumerate(lines, 1):
        m = func_re.search(line)
        if m and not line.strip().startswith("//"):
            current = m.group(1)
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
        for needle in needles:
            if needle in line:
                print(f"{path.name}:{n} [{current}] {needle}")
                break
```
