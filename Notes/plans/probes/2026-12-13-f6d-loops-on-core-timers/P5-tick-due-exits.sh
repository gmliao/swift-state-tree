#!/usr/bin/env bash
# P5 (Review MF1 on #1440): every way a `.tickDue` ends today, with file:line, so a loop tick's
# in-flight flag has an exit for each. Run from the repo root.
set -euo pipefail
K=Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "== the route: a stale epoch answers and steps nothing; a tickless land takes another step"
grep -n -E 'case let \.tickDue\(|if let epoch, epoch != loopEpoch \{|ticklessTickStep\(behavior, store, &turn\)$|tickDueStep\(behavior, store, &turn, fold' "$K"
echo "== tickDueStep's exits (the function's lines only)"
start=$(grep -n 'mutating func tickDueStep(' "$K" | cut -d: -f1)
end=$(grep -n 'mutating func answerTickWaits(' "$K" | cut -d: -f1)
sed -n "${start},${end}p" "$K" | grep -n -E 'preconditionFailure|guard |return$|endTick\(|turn\.run\(\.awaitTickRecord' | sed "s/^/+/"
echo "(line numbers above are offsets from tickDueStep's first line, $start)"
echo "== a parked record ends in .tickRecordTaken's step"
grep -n -E 'case let \.tickRecordTaken\(tickId\)|endTick\(behavior, store, &turn\)' "$K"
echo "== a loop tick needs a tick handler: tickLoopInterval is nil on a tickless land"
grep -n 'var tickLoopInterval' Sources/SwiftStateTree/Runtime/KeeperInitializationFlow.swift
grep -n 'var isTickless' Sources/SwiftStateTree/Runtime/KeeperModel.swift
echo "== tickAdmit refuses only a frozen keeper; tickStart is nil while draining or a stop waits"
grep -n -A3 'mutating func tickAdmit()' Sources/SwiftStateTree/Runtime/KeeperModel+Drivers.swift
grep -n -B1 -A2 'Starts a tick: its ID, or nil' Sources/SwiftStateTree/Runtime/KeeperModel+Drivers.swift
