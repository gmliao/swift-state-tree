#!/usr/bin/env bash
# B3-3d plan rev 3a, P5: can a keeper step that admits run nested inside an adapter step? Lists
# every synchronous (non-await) keeper call the adapter makes, and what each one does.
# git grep at one commit, no build.
# Usage: Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P5-nesting.sh [commit]
set -euo pipefail
C=${1:-HEAD}
S=Sources
T=$S/SwiftStateTreeTransport
K=$S/SwiftStateTree/Runtime/LandKeeper.swift
g() { local title=$1 path=$2; shift 2; echo "## $title"; git grep -n "$@" "$C" -- "$path" | sed "s/^$C://" | cut -c1-190; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
echo "## N1 every keeper call in the adapter without await (a step is synchronous, so only these can run inside one)"
git grep -n -E 'keeper\.[A-Za-z]+\(' "$C" -- "$T" | sed "s/^$C://" | grep -v 'await' | grep -v '^[^:]*:[0-9]*:[[:space:]]*//' | grep -v 'logger\.' | cut -c1-190
echo
g "N2 the port marks those three nonisolated" "$S/SwiftStateTree/Runtime/AdapterKeeperPort.swift" -e 'nonisolated func makeJoin' -e 'nonisolated func installEntryNoticeSink' -e 'nonisolated func notePendingFailure'
g "N3 makeJoin only creates a Task: the join (and #1431's no-resolver decision in its entry) runs in that task, after a hop" "$K" -e 'package nonisolated func makeJoin' -e 'let task = Task {' -e 'defer { intake.fire() }' -e 'return try await self.joinReportingAdmission(session: session'
g "N4 notePendingFailure posts mail (no step); installEntryNoticeSink stores a sink" "$K" -e 'package nonisolated func notePendingFailure' -e '_ = liveTurns.post(.landFailure(failure))' -e 'behavior.entryNotices.installIfEmpty(sink)'
