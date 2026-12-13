#!/bin/bash
# F6c-2 plan rev 1, P3: the reads behind the answers to Review r1 (MF1, S2, S3). Run from the repository root.
set -u
R=Sources/SwiftStateTree/Runtime
echo "== MF1: initializeApply's callers (live only) and replay's own OnInitialize run"
grep -n 'initializeApply(' $R/*.swift
grep -n 'try runInitialize(entry, &m.state, ctx)' $R/LandKeeper+ReplayLegacy.swift
echo "== MF1: every initializationApplied reader"
grep -n 'initializationApplied' $R/*.swift
echo "== MF1: both drains run handlers only on a live keeper"
grep -n 'guard initializationFailure == nil, stateIsSetUp, behavior.config.mode == .live' $R/LandKeeper.swift
grep -n 'runsHandlers: initializationFailure == nil && stateIsSetUp && behavior.config.mode == .live' $R/KeeperDrainFlow.swift
echo "== MF1: only a live keeper has the core (KeeperMachine, the drain flow)"
grep -n 'if mode == .live {' $R/LandKeeper.swift
grep -n '"A re-evaluation keeper.s teardown runs no destroy handler (#826)"' Tests/SwiftStateTreeTests/ShutdownTurnTests.swift
echo "== S2: the drain flow's non-plain values are owner-side fields its own links set and clear"
grep -n 'frame\.side\.teardown[A-Za-z]* = ' $R/KeeperDrainFlow.swift
echo "== S2: the drain flow's end check reads the model only"
sed -n '/mutating func drainFlowEndIfDone/,/^    }/p' $R/KeeperMachine.swift
echo "== S3: where the box is cleared, and the end paths"
grep -n 'flowReads?.initialization.clear()' $R/*.swift
grep -n 'endCore(behavior, store, &turn)' $R/KeeperMachine.swift
grep -n 'case .endCoreForTesting:' $R/KeeperMachine.swift
