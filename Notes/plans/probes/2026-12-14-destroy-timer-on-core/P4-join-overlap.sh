#!/usr/bin/env bash
# P4: the destroy timer's sites in the keeper's join code, which B3-3d PR 1c (the join attempt's
# lifecycle) also edits: the commit's insert, the join-result arm, the join rows' end hook.
set -euo pipefail
R=Sources/SwiftStateTree/Runtime
grep -n "frame.side.cancelDestroy()" $R/KeeperJoinFlow.swift
grep -n "m.joinResultArmsEmptyRoom(seam, result)" $R/KeeperMachine.swift
grep -n "let ended = behavior.flowReads?.pruneJoinRows\|if ended > 0, store.withSide({ \$0.destroyFiringIgnored })" $R/KeeperMachine.swift
