#!/usr/bin/env bash
# P2: the core's key timer (its contract) and F6d's use of it for the loops; the manual clock
# hook for new keepers.
set -euo pipefail
grep -n "Arms \`key\`'s timer\|new one replaces it. Ending or superseding\|on its way. Does nothing when \`key\` isn't live" Sources/SwiftStateTurns/Turn.swift
R=Sources/SwiftStateTree/Runtime
grep -n "^    case loops$\|_ = turn.start(.loops)\|turn.end(.loops)\|turn.timer(at: next, for: .loops" $R/KeeperMachine.swift
grep -n "KeeperTurnClock.forNewKeepers ?? SystemTurnClock()" $R/LandKeeper.swift
grep -n "@TaskLocal package static var forNewKeepers" $R/LandLoopPhase.swift
