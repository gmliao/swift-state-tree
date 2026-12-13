#!/usr/bin/env bash
# #1333 PR C plan, C1: who still reaches the not-in-turn join, and what is reachable only from it.
# git grep at one commit, no build.
# Usage: Notes/plans/probes/2026-12-13-pr-c-legacy-join/C1-census.sh [commit]
set -euo pipefail
C=${1:-HEAD}
g() { local title=$1; shift; echo "## $title"; git grep -n "$@" "$C" | sed "s/^$C://" | cut -c1-200 || echo "(none)"; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
g "C1a enableLegacyJoin: true anywhere outside tests" -E 'enableLegacyJoin: *true' -- Sources Examples Tools
g "C1b builder-less public join or syncStateForNewPlayer outside the package's tests" -E '\.syncStateForNewPlayer\(|performJoin\(' -- Sources/SwiftStateTreeBenchmarks Examples ':!*.md'
g "C1c recorded reason values: behindCommitRepair in fixtures, goldens or docs" -i -e 'behindCommitRepair' -- Tests/*/Fixtures Examples docs Notes/solutions
g "C1d holds and counters that die with the path: their test users" -E '\.initialSync\b|\.initialSyncAfterRead|\.sendingInitialSync|\.failedPlanFollowUp|initialSyncsDropped|setFirstSyncPlanFaultForTesting|StandaloneFirstSyncRefused' -- Tests
g "C1e the same names in Sources" -E '\.initialSync\b|case initialSync\b|initialSyncAfterRead|sendingInitialSync|failedPlanFollowUp|initialSyncsDropped|FirstSyncPlanFault|StandaloneFirstSyncRefused|startDelayedFollowUpSync|behindCommitRepair|withInitialSync' -- Sources
g "C1f inTurn == nil readers (the joining record's optional)" -E 'inTurn == nil|inTurn != nil|\.inTurn\b' -- Sources/SwiftStateTreeTransport
