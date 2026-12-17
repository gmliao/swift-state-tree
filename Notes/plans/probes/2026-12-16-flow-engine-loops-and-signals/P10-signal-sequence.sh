#!/bin/bash
# P10 (#1637 1b, plan rev 0.4): the signal sequence's mechanics on a throwaway engine patch
# (P10-signal-sequence.patch: a queue in the record, a prototype signal entry, `stepP10` with an
# `onSignal` body, a `wakesConsumed` count, and one probe test). Checks: the queued signals run
# oldest first, before the own wake, each seeing the last one's writes; a signal that arrives
# while the queue is not empty is queued behind it, never run as the own wake (the Codex track's
# C3, A/B/C/D with A requesting); an own wake a signal run's `.request` consumes is counted; a run
# after an answering run gets no token. Three runs (the test's arguments), holds only. Applies
# the patch, builds, runs the test, then reverts. Needs the build slot. After the revert the next
# build recompiles the reverted sources; never run tests with --skip-build right after this.
cd "$(dirname "$0")" || exit 1
root=$(git rev-parse --show-toplevel)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | grep -m1 -i 'swift version')"
echo "# + P10-signal-sequence.patch · macOS debug"
git -C "$root" apply "$PWD/P10-signal-sequence.patch" || exit 1
trap 'git -C "$root" apply -R "$PWD/P10-signal-sequence.patch"' EXIT
log=$(mktemp)
(cd "$root" && timeout 900 swift test --filter P10SignalSequenceProbeTests >"$log" 2>&1)
echo "swift test rc=$?"
grep -E "P10 run|✔|✘|error:|Test run with" "$log" | sed 's/^.*\(P10 run\)/\1/' | sort -u
