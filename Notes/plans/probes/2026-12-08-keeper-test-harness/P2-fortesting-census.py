#!/usr/bin/env python3
"""Census of ForTesting declarations in Sources (reads `git grep` output on stdin)."""
import re, sys, collections
GROUPS = [
    ("keeper", r"Runtime/(LandKeeper(\+\w+)?|KeeperOwner|KeeperTurnSide|LiveLandTurns|KeeperModel|KeeperMachine|KeeperSideStore|KeeperActionTables)\.swift"),
    ("adapter+router", r"SwiftStateTreeTransport/(TransportAdapter(\+\w+)?|LandRouter)\.swift"),
    ("turn core", r"SwiftStateTurns/"),
]
WAIT = re.compile(r"^(waitFor|waitUntil|wait[A-Z]|watch|on\w*Parked|resume\w*Waiters|take\w*Waiters|cancel\w*Waiter|remove\w*Watcher|\w*WaiterCount|\w*WaiterCancels|hold|release|step|has\w*Loop|hasRequested|isReadyToFlip|hasJoinsAwaiting)")
INPUT = re.compile(r"^(set|install|inject|override|keep|mark|append|remove|run|record|fail|force|convert|make|reset|clear|begin|end|start|stop|drop|close|open|simulate|trigger|submit|post)")
def kind(name):
    if WAIT.match(name): return "a wait/hold/step"
    if INPUT.match(name): return "c input/config"
    return "b read"
counts = collections.Counter(); names = collections.defaultdict(set)
for line in sys.stdin:
    path, _, rest = line.split(":", 2)
    m = re.search(r"(?:func|var|let) +(\w*ForTesting\w*)", rest)
    group = next((g for g, pat in GROUPS if re.search(pat, path)), "other")
    k = kind(m.group(1)) if group != "other" else "c outside the harness"
    counts[(group, k)] += 1; names[group].add(m.group(1))
total = collections.Counter()
for (g, k), n in sorted(counts.items()):
    print(f"{g:15} {k:22} {n:4}"); total[k[0]] += n
for g in names: print(f"{g:15} distinct names {len(names[g]):4}")
print("totals:", dict(sorted(total.items())), "all", sum(total.values()))
