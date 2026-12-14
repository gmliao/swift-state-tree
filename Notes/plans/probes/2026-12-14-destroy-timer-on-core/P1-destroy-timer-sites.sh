#!/usr/bin/env bash
# P1: the empty-room destroy timer today: the ticket, the Task, the fire's hop to the core, and
# every arm, cancel and fire site, at the checked-out commit. Run from the repository root.
set -euo pipefail
R=Sources/SwiftStateTree/Runtime
echo "== the ticket and the Task"
grep -n "final class DestroyTicket\|static func destroyTimer(\|try await safeTaskSleep(for: delay)\|await holds.at(.destroyTimerFired)" $R/LandKeeper.swift
echo "== the fire's hop: side target, LiveLandTurns, the core input"
grep -n "destroyTimerTarget = \|func destroyTimerFired\|case destroyTimerFired\|case let .destroyTimerFired" $R/LandKeeper.swift $R/LiveLandTurns.swift $R/KeeperMachine.swift
echo "== arm sites (scheduleDestroyIfNeeded / rearmDestroyAfterIgnoredFiring callers)"
grep -n "scheduleDestroyIfNeeded(behavior\|rearmDestroyAfterIgnoredFiring(behavior" $R/*.swift
echo "== cancel sites"
grep -n "cancelDestroy()\|destroyTicket?.cancel()\|cancelDestroyTimerAtRelease()" $R/*.swift
echo "== the ignored-firing flag"
grep -n "destroyFiringIgnored = true\|side.destroyFiringIgnored," $R/*.swift
echo "== which keepers take the core path (the actor path is the reevaluation keeper's)"
grep -n "if mode == .live {" $R/LandKeeper.swift
echo "== endOfStep: its callers (the one place a step's end runs)"
grep -n "endOfStep(behavior, store, &turn, since: stepBaseline)" $R/KeeperMachine.swift
