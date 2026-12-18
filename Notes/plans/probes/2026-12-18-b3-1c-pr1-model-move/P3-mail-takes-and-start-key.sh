#!/usr/bin/env bash
# P3 (B3-1c PR 1 plan rev 0.2): which entries take the mailbox, and the end -> start-key map.
# git grep at a named commit, no build. Usage, from the repository root: P3-...sh <main commit>
set -uo pipefail
M=${1:?main commit}
echo "# commit $(git rev-parse HEAD) · $(git --version)"
echo "== main $M"
show() { git show "$M:$1" | awk -v s="$2" -v e="$3" 'NR>=s && NR<=e { print NR": "$0 }'; }
t=Sources/SwiftStateTurns/TurnActor.swift
echo "== (a) beginEntry takes the mailbox before the step, except in a nested entry (not an explicit receive)"
s=$(git show "$M:$t" | grep -n 'if binding.nested && entry != .explicitReceive { return }' | cut -d: -f1)
show "$t" $((s-6)) $((s+11))
echo "== (b) an in-segment query is no entry (no beginEntry, so no take)"
s=$(git show "$M:$t" | grep -n '@inlinable public func query(_ query: M.Query) -> M.Answer' | cut -d: -f1)
show "$t" "$s" $((s+12))
echo "== (c) the one JoinAttemptEnd construction"
git grep -n 'JoinAttemptEnd()' "$M" -- Sources
echo "== (d) admitJoin: an ended attempt is refused before any start; otherwise the start's key is recorded on it"
f=Sources/SwiftStateTreeTransport/TransportAdapter.swift
s=$(git show "$M:$f" | grep -n 'attemptEnd.recordMembershipItemKey(key)' | cut -d: -f1)
show "$f" $((s-4)) "$s"
echo "== (e) the detach's order today: ended marks, then the unbind, then the core queries (#1069 r1)"
s=$(git show "$M:$f" | grep -n 'no mailbox-taking query while bound' | cut -d: -f1)
show "$f" $((s-3)) $((s+3))
echo "== (f) the disconnect flow's begin is an entry today (its own mailbox take, before the detach act)"
s=$(git show "$M:$f" | grep -n 'func _onDisconnectImpl' | cut -d: -f1)
show "$f" "$s" $((s+7))
