#!/usr/bin/env bash
# P2: where today's engine runs an apply, stages a step round's owes, runs the final check and
# commits the staged owes (Sources/SwiftStateTurns/Flow.swift), and which builder methods declare
# the commit link (FlowBuilder.swift). Read-only.
set -uo pipefail
ROOT=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
cd "$ROOT" || exit 1
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | sed -n 1p)"
echo "## Flow.swift: decide, the apply link, staged owes, the final check, the commit"
grep -n "mutating func decide(\|decision.run(&self, &frame, input)\|record.value = apply(&self, &frame\|staging.owes.append\|let failure = recordedAfterWalk\|flows.owed.append(contentsOf: staging.owes)" Sources/SwiftStateTurns/Flow.swift
echo "## FlowBuilder.swift: the commit link's spellings"
grep -n "/// The commit link\|yields: Next.Type, commits: FlowCommit\|yields: Next.Type, carrying: Payload.Type, commits: FlowCommit" Sources/SwiftStateTurns/FlowBuilder.swift
echo "## Sources: commit links in use"
grep -rn "commits: \.cancelContract" Sources --include=*.swift | sed 's/(.*//' | sed 's/^\(.*:[0-9]*\):.*\(\.[a-z]*\)$/\1 \2/'
