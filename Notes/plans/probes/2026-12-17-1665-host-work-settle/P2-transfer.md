# P2-transfer

Run this small state model from the repository root. It enumerates placements of two observations around a handoff. The result concerns the proposed predicate only. It makes no claim about Swift scheduling.

```python
from itertools import combinations_with_replacement

# phase, keeper busy, host busy, mail waiting, progress
states = [
    ("held for tick", False, False, False, 1),
    ("reply fixed", False, True, False, 2),
    ("resumed", False, True, False, 2),
    ("posted", False, False, True, 3),
    ("owed", False, True, False, 4),
    ("done", False, False, False, 5),
]
def idle(row):
    return not any(row[1:4])

pairs = list(combinations_with_replacement(states, 2))
quiet = [(a, b) for a, b in pairs if idle(a) and idle(b)]
stable = [(a, b) for a, b in quiet if a[4] == b[4]]
print("two idle reads:", [(a[0], b[0]) for a, b in quiet])
print("stable reads:", [(a[0], b[0]) for a, b in stable])
assert len(quiet) == 3 and len(stable) == 2
assert not idle(states[1]) and not idle(states[2])
# Control: moving the busy mark to after resume leaves both observations idle.
late = [row[0] for row in states[1:3] if not row[1] and not row[3]]
print("uncovered with late mark:", late)
assert len(late) == 2
# A physical park can outlive the gate's eligibility.
for opened in (False, True):
    registered, outstanding = True, 1
    busy = outstanding - int(registered and not opened)
    print("opened:", opened, "outstanding:", outstanding, "busy:", busy)
    assert busy == int(opened)
```
