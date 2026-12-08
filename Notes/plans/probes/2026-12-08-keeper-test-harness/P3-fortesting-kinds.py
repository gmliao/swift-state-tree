#!/usr/bin/env python3
"""Distinct ForTesting names in Sources, by kind (first matching rule wins)."""
import re, sys, collections
KINDS = [
    ("5 invariant counters", r"Violations|Misses|Audit"),
    ("1 waits", r"^(wait|await|watch)|Until|Settle|Quiescen|WaiterCount|WaiterCancels|Arrivals"),
    ("2 hooks and holds", r"^(on|before|after|hold|gate|block|pause|resume|release|take|cancel|step|run|record)|Hook|Probe|Hold|Gate|Parked|Yield"),
    ("3 faults and knobs", r"^(set|fail|inject|force|install|override|keep|mark|append|remove|reset|clear|drop|close|simulate|make|convert|submit|post)|Override|Fault|Limit|Deadline|Timeout|Interval"),
]
names = sorted({line.split()[-1] for line in sys.stdin if line.strip()})
by = collections.defaultdict(list)
for n in names:
    by[next((k for k, pat in KINDS if re.search(pat, n)), "4 peeks")].append(n)
for k in sorted(by): print(f"{k:22} {len(by[k]):4}   e.g. {', '.join(by[k][:3])}")
print("distinct names", len(names))
