#!/bin/bash
# F6c-2 plan, P1: the load-bearing reads at the plan's base commit. Run from the repository root.
set -u
R=Sources/SwiftStateTree/Runtime
T=Sources/SwiftStateTurns
echo "== FlowValue is PlainData"
grep -n 'protocol FlowValue' $T/Flow.swift
echo "== FlowRecord's link and value are package-visible"
grep -n '    package var link: Int\|    package var value: any FlowValue\|    package var caller: InputID?' $T/Flow.swift
echo "== the host gets handoffs only for an instance with a caller"
grep -n 'if let caller = record.caller, staging.returnsHandoffs' $T/Flow.swift
echo "== the initialization begins with no caller"
grep -n 'caller: nil' $R/KeeperMachine.swift | head -3
echo "== the box's slots"
sed -n '/final class KeeperInitializationFlowBox/,/init() {}/p' $R/LiveLandTurns+FlowAccess.swift | grep -n 'private var'
echo "== the join parks its non-plain resolver inputs and returns plain outputs"
grep -n 'func parkResolverInputs\|func takeResolverInputs' $R/KeeperJoinFlow.swift
grep -n -B1 'struct KeeperJoinResolved: FlowValue' $R/KeeperJoinFlow.swift
grep -n -B1 'enum HeldResolverOutput' Sources/SwiftStateTree/Land/LandContext.swift
echo "== the owed outputs read ctx only for its resolver outputs"
grep -n 'owed\.ctx' $R/LandKeeper.swift
grep -n 'resolverOutputs: ctx.getAllResolverOutputs().recordedEntries' $R/LandKeeper.swift
echo "== the record type is Codable, not @PlainData"
grep -n -B1 'public struct ReevaluationRecordedInitialize: Codable, Sendable' $R/ReevaluationSyncStream.swift
echo "== initializeFail keeps the error itself"
grep -n 'recordFailure(&side, LandInitializationError(underlying: error))' $R/LandKeeper.swift
echo "== initializationFlowEnded classifies the exit by phase"
sed -n '/mutating func initializationFlowEnded/,/^    }/p' $R/LandKeeper.swift | grep -n 'case '
echo "== the phase writes by case"
grep -n 'initializationPhase = \.' $R/*.swift
echo "== the replay path's requests and segments"
sed -n '/func performInitialization/,/^    }/p' $R/LandKeeper+ReplayLegacy.swift | grep -n 'case \.\|m\.initialize'
echo "== the #955 cancel handle"
grep -n 'initializeResolversTask' $R/*.swift
