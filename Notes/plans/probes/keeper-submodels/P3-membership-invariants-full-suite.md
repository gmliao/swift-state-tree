# P3: membership's I1–I4 over the full suite

A throwaway patch, not merged: branch `probe/1382-invariants`, commit `5ef276a21`, based on main
`7f2e46a5`. It adds `probeMembershipInvariants` to `Sources/SwiftStateTree/Runtime/KeeperMachine.swift`
and calls it after `endOfStep` in `stepEpilogue` (every input's step) and in the query step. On a
violation it prints one line, `SUBMODEL-INVARIANT land=<id> route=<input> I<n> …`, to stderr,
and the run goes on.

Run: on mac-mini-1, debug, the full suite: `swift build --build-tests`, then
`swift test --skip-build > full.log 2>&1`; then `grep SUBMODEL-INVARIANT full.log`. No compile
fixes were needed. The `.out` file holds the run's summary as reported, not the raw log.
