#!/usr/bin/env python3
"""P3's hand-checked anchors and per-mechanism file counts, at #1740's head (see P3-test-census.md)."""
import subprocess, sys
C = "3f0c0e4c718778a50cfd8059531940583fde223a"
def show(path): return subprocess.run(["git", "show", f"{C}:{path}"], capture_output=True, text=True, check=True).stdout.splitlines()
ANCHORS = [
    ("Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift", 1585, "D13: every settle evaluation"),
    ("Tests/SwiftStateTreeTransportTests/JoinAttemptLifecycleTests.swift", 73, "expire at ledgerRead times out"),
    ("Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift", 1217, "v2: a void set after a mail step's scan"),
    ("Tests/SwiftStateTreeTransportTests/TakeoverRetiresOldSessionTests.swift", 772, "An attempt ended between the keeper's insert"),
    ("Tests/SwiftStateTreeTransportTests/HeldLeaveResolverLaneTests.swift", 81, "another player's leave is queued behind it"),
]
PATTERNS = {"M1 JoinAttemptEnd": "JoinAttemptEnd\\|attemptEnd:", "M2 caller cancel": "joinCallerCancelled\\|cancelJoinAttemptForClose\\|onJoinCallerCancelledScanned",
            "M3 .membership": "membershipLanesForTesting\\|LanePlaces", "M4 port calls": "retireSessionInStep\\|admitJoiningSessionInStep\\|noteJoinInputsConsumed",
            "M5 join in transit": "keeperJoinOutcome\\|joinAnswerStep\\|hostWork\\[.joinAnswer\\]", "M6 awaited leave": "pendingDisconnectTransfers\\|keeperLeave"}
print(f"# commit {C} · Python {sys.version.split()[0]}")
missing = 0
for path, line, text in ANCHORS:
    window = "\n".join(show(path)[line - 3:line + 1])
    ok = text in window
    missing += not ok
    print(f"{'ok' if ok else 'MISSING'} {path}:{line} {text!r}")
for name, pattern in PATTERNS.items():
    files = subprocess.run(["git", "grep", "-l", pattern, C, "--", "Tests"], capture_output=True, text=True).stdout.split()
    print(f"{name}: {len(files)} test files")
print(f"anchors: {len(ANCHORS)}, missing: {missing}")
sys.exit(1 if missing else 0)
