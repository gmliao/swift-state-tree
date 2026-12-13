# #1333 PR C: remove the not-in-turn join

Rev 0.1, plan only (rev 0.1: the package `registerSession` creates no joining entry; it binds a member whose firstSync is the deprecated `syncStateForNewPlayer`, so it is D7, not part of D4; C4 counts every builder-less call). Base: main at 849e82e2, with #1452 (PR A part 3, the shared test join onto the in-turn join) as the last step before it. Inputs: #1333; the PR C inventory of 2026-12-13 (references and reach, read-only at 849e82e2); #1452's "PR C list"; the probes below.

## 1. Today

A join completes in one of two ways.

- **In turn (#69).** The adapter records the joining entry with an `InTurnJoin` (the JoinResponse built by the caller's builder), and the keeper's flip queues the JoinResponse and the firstSync in one commit. The router always takes this path when its keeper is bound to the adapter.
- **Not in turn.** The joining entry has no `InTurnJoin` (`inTurn == nil`). The join returns, then a caller sends the JoinResponse and calls `syncStateForNewPlayer`, which runs a standalone firstSync (`_syncStateForNewPlayer`, TA:6713) with its own read, its own stale, land-failed and behind-commit guards, and a delayed repair sync.

A joining entry gets no `InTurnJoin` in three ways (C1, C2):

1. The caller passes no builder: the deprecated public `performJoin` and `syncStateForNewPlayer`, the public `admitJoin`'s optional `joinResponse:` (default `nil`, TA:2969), the `TransportAdapterBenchmarkHandle` pair, and the adapter's own join frame (`enableLegacyJoin`, TA:7290 → `performJoinAnyPath` with no builder).
2. The builder returns `nil` (TA:2199 `if let inTurn, let response = inTurn.joinResponse(playerID, slot)`).
3. A builder join on a keeper not bound to this adapter (the admission runs at the join's end, `admitted: false`).

The router's not-in-turn branch (LR:1251) is reached by 2 only (C3), and by 3 only in tests.

A fourth route needs no joining entry at all: the package `registerSession` (test callers only) binds the session as a member directly (`registerBind`, TA:1890 → `membershipCoordinator.registerPlayer`), and the caller then sends its firstSync with `syncStateForNewPlayer`. C4: 62 `registerSession` calls in 17 test files, 23 of them in AdapterLateRegistration and 13 in TransportAdapterRegisterSession.

## 2. Reach (probes C1–C3)

- **Production:** no `enableLegacyJoin: true` in Sources, Examples or Tools (C1a). The builder-less public API is called by the benchmark runners (ConcurrentStability :164/:171, SyncBenchmark :268/:275), GameDemo's EncodingBenchmark (BenchmarkExecution, EncodingBenchmarkMain, Rejoin) and the two Examples `SyncTablesFrameIdentityTests` (C1b). PR C-0 moves them (§4).
- **The router's nil builder reaches LR:1251** (C3). The router's builder ends in `return try? TransportEncodingConfig.json.makeMessageEncoder().encode(response)` (LR:1127–1140). With the builder forced to return `nil`, a router join is admitted (`inTurnAdmissions=1`), the entry has no `InTurnJoin`, the router's not-in-turn branch runs, and the client gets `joinResponse` then `firstSync` from the standalone path, joined, with no error: a silent fallback.
- **Tests** (C2, whole package serially, markers per test on #1452 at 08b63214):
  - the adapter's own join frame (`enableLegacyJoin`): **46 tests** (auth, guest and JWT flows, state transitions, MessagePack join, supersede, duplicate login);
  - a joining entry created without `InTurnJoin`: **72 tests** (the 46 above, plus the JoinEndChain R/S/E rows, RegisterSession, LateRegistration-style direct `admitJoin`/`registerSession` rows);
  - the public `syncStateForNewPlayer`: **12 tests** (HybridEventFrameGolden's fixture rows, TicklessPassOrdinal's #535 row, the #1452 PR C list rows);
  - the router's not-in-turn branch: **0**; the behind-commit repair started by a dropped firstSync (`startDelayedFollowUpSync`): **0**.
- **The repair flow stays reachable without the path.** `AdapterFlows.repair` (hold `.failedPlanFollowUp`, reason `.behindCommitRepair`) is also started by the test hook `beginBackgroundSyncForTesting()` (TA+TurnActor:71). Its users: AdapterNestedEntry :71/:92 (with the hold), :125/:149 (`lagEpoch:`, the lag flow, not the repair), RequestedSyncTurn :148, PerPlayerSyncTablesScenario :198 and SyncOutputVerifier :333 (the hold). Deleting the repair flow needs those rows rehomed onto the lag flow or retired (§3 D5).
- **`.behindCommitRepair` is in no fixture, golden or doc** (C1c). `SyncTurnReason` is package; its values feed diagnostics and `requestedSyncTurnsForTesting` only, and no record stores it. Removing the case changes no recorded byte.

## 3. Decisions

### Public API (for the maintainer)

**D1. The adapter's own join frame (`enableLegacyJoin`).** It is the last wire-reachable builder-less join: a host that opts in gets the not-in-turn path. Off by default, and nothing in the repo opts in (C1a).
- (a) **Delete it**: remove `enableLegacyJoin:` from both `TransportAdapter` inits (TA:1065, :1104), `handleJoinMessage`, `handleJoinRequest`, `finalizeJoinRequest`, `completeJoinSuccess` and MessageDecodingPipeline's legacy-JSON-join branch. The 46 tests move onto the router (`LandRouter` over a `WebSocketTransport`, as LandRouterJoinAttemptTests does) or retire where the router already covers the same row. Source-breaking for a host that passes the parameter.
- (b) **Give it a builder**: `finalizeJoinRequest` builds the JoinResponse the way the router does and the frame completes in turn. The 46 tests stay and run in turn; rows that count frames may shift (the JoinResponse and firstSync come in the flip's commit). No source break.
- **Recommendation: (b) in PR C, (a) later as its own decision.** (b) removes the not-in-turn path, which is PR C's goal, and keeps the 46 rows as coverage; deleting the single-room join is a product decision (single-server scope keeps a router anyway) with its own test migration.

**D2. The deprecated builder-less API.** Remove, once PR C-0 has landed:
- `TransportAdapter.performJoin(playerSession:clientID:sessionID:authInfo:connectionGeneration:joinAttempt:)` (the overload without `joinResponse:`);
- `TransportAdapter.syncStateForNewPlayer(playerID:sessionID:)`;
- `TransportAdapterBenchmarkHandle.performJoin(...)` and `.syncStateForNewPlayer(...)`;
- `admitJoin`'s `joinResponse:` becomes required (non-optional, no default): a source break for a caller that omitted it; none in the repo outside tests (C1b).
- `JoinResult.completedInTurn` and `TransportAdapterBenchmarkHandle.Joined.completedInTurn` are always `true` afterwards. **Recommendation: keep them, deprecated, for one release**; removing a public property gains nothing now.

### Package and internal

**D3. A builder that can't build (the nil builder).** Today a `nil` falls back silently to the not-in-turn path (C3). The standing rule is that an encode or convert failure fails fast: a sync encode failure closes the land instead of limping on. A JoinResponse that can't be encoded is the same class.
- The builder's type becomes `@Sendable (PlayerID, Int32) throws -> Data`, and the router's `try?` becomes `try`.
- **A throw fails the land**, through the same path as a firstSync encode failure in the flip's sync phase (`failOutsideTurn` / the sync-phase failure that closes the output gate). Why the land and not the join: the builder runs at the admission (TA:2199), after the keeper admitted the player and OnJoin committed, so refusing only this join would need a compensating leave for a case that has no known trigger (a fixed DTO of strings and integers through `JSONEncoder`); failing the land needs no new machinery and matches the sync encode rule. A refusal with a terminal answer (JOIN_FAILED and close) is the alternative if the maintainer wants a per-join answer; it costs the compensating leave.
- Test: a builder that throws → the land fails (gate closed with the encode reason), the session gets no JoinResponse, no not-in-turn branch runs. This replaces C3's probe as a permanent row.

**D4. `inTurn` non-optional.** After D1(b), D2 and D3, every joining entry is created with an `InTurnJoin`. `JoiningSession.inTurn` becomes non-optional, and the readers (C1f; TA 2107, 2347, 2370, 2417, 2421, 2429, 2432, 2438, 2453, 2682, 3419, 3504, 3602, 4212, 4747, 4752, 5449, 5517, 5724) lose their `nil` arms:
- `admitJoin`'s result is always `.admittedCompletesInTurn` (TA:2682); `plan.completesInTurn` is `admitted` (TA:3419);
- `holdOrDropEvent`'s drop arm for a joining entry without `InTurnJoin`, and the matching clause of `eventsDroppedForJoiningSessions`' doc (TA:695), go;
- the join end's plain `JoinResult` answer (TA:3512–3514, "caller … then calls syncStateForNewPlayer") goes.
- Case 3 of §1 (a builder join whose keeper isn't bound to this adapter, `admitted: false`) then has no completion path. **Answer: refuse it at the join's end** with the same answer as a join whose land is gone (the attempt ends with a failure, nothing bound), not an assert: an adapter can outlive a rebind (LateRegistration's A → B → A rows), so it is a reachable state, not a programming error. Test: LateRegistration's fixture with `attach: false` plus a builder join → refused, no entry, no mapping.

**D5. The repair flow.** With `startDelayedFollowUpSync` gone, the only starter of `AdapterFlows.repair` is `beginBackgroundSyncForTesting()`. Delete the flow, its `AdapterMachine` start case, `SyncTurnReason.behindCommitRepair` and the `.failedPlanFollowUp` hold, and change the hook to start the lag flow only (`lagEpoch:` required). Each user is rehomed: AdapterNestedEntry :71/:92 and RequestedSyncTurn :148 use the lag flow (their point is a background flow nested in an entry, not the repair's delay); PerPlayerSyncTablesScenario :198 and SyncOutputVerifier :333 hold the repair after a failed plan, so they move to the lag flow's hold if one stands where they need it, or the assertion is dropped with the repair. Each row's rehoming is checked in the PR by running it against a mutant that skips the flow.

**D7. The package `registerSession`** (B3-1's registration chain, `AdapterFlows.register`, rows c and e of its fence). With `syncStateForNewPlayer` gone (D2), a registered session has no way to its firstSync. Its 62 calls are test-only (C4), but the fence rows in AdapterLateRegistration, RegisterSession and TakeoverRetiresOldSession test the registration chain's own bind, a copy of what the join end's bind (`joinEndBind`, TA:3426: "what `_registerSessionImpl` did before B3-2") does.
- (a) **Delete the registration chain with it**, and keep each fence row whose condition the join end's bind also checks as a row on a builder join (the router's join end: the same entry read, generation and teardown fences); retire the rest with the reason. C-2 lists each fence row with its join-end counterpart before C-3 deletes.
- (b) **Keep `registerSession` and give it an in-turn firstSync** (the registration requests a sync turn that sends the session's firstSync, as the flip does). Keeps a second binding path that no production caller uses.
- **Recommendation: (a).** No caller outside tests registers a session (C4: none in Sources, Examples or the benchmarks), and a second bind kept alive by its tests is what #1333 removes. This is a package decision, for Review.

**D6. What else dies** (all internal, test-dead or reached only from the path, C1d/C1e): `syncStateForNewPlayerNotInTurn`, `_syncStateForNewPlayer`, `planFirstSync`, `withInitialSync` (its two callers are the path), `StandaloneFirstSyncRefused`, `firstSyncPlanFaultForTesting` and its setter (no test calls it), the counters `initialSyncsDroppedStale`, `initialSyncsDroppedBehindCommit`, `initialSyncsDroppedLandFailed`, the holds `.initialSync`, `.initialSyncAfterRead` and the router's `.sendingInitialSync` (LandRouterJoinAttemptTests :450/:579 assert it is never reached: drop the assertion), `performJoinAnyPath` (collapses into `performJoin`). Comments naming `planFirstSync` (TA:6078, :6238, SyncPhaseTypes :33/:106) and LR:1222/:1249 are reworded.

## 4. Pull requests

- **PR C-0 (mini-3, prerequisite, not redone here):** Benchmarks runners and Examples (EncodingBenchmark, both `SyncTablesFrameIdentityTests`) onto the builder join. The deprecated API stays until PR C-3.
- **PR C-1, the nil builder (D3):** the throwing builder, the router's `try`, the land failure, the permanent row. Small, independent of the rest; it closes the only production route to LR:1251. Own PR because it changes a failure answer (maintainer trade-off in D3).
- **PR C-2, tests off the path:** every row in §5 onto a builder join or retired, with the replacement rows (SyncPhase cache atomicity, the LateRegistration refusal). Tests only, so the path is test-dead after it; it lands before C-3 so C-3's deletion is a pure deletion against green rows. If D1 is (b), the adapter join frame's builder lands here too, with its 46 rows (Sources plus their tests in one commit).
- **PR C-3, the deletion:** D2, D4, D5, D6, D7 in Sources, one commit per decision. Needs the maintainer's D1 and D2 answers.

## 5. Tests

Rows whose premise is the not-in-turn join (#1452's list and C2):
- SyncPhase "a failed firstSync plan leaves the joiner's caches and mark untouched" (3 encodings): retired; **its cache-atomicity assertions (SyncPhase :902–914, :1039–1064) are kept in an in-turn failure row** (a flip whose firstSync plan fails leaves the caches and mark untouched).
- SyncLag "the standalone firstSync's commit is the attempt's initialSyncCommitted, with no flip (#555)": retired; the row's uncaptured control already runs on the in-turn join (#1452), a weaker control, noted in the PR.
- DebugFreeze "a keeper never attached settles through the adapter it syncs with" and the RequestedSyncTurn `attached: false` fixture: their join moves to an attached keeper or the rows retire with D4's refusal row covering the never-attached case.
- JoiningAdmission `joinBeforeSetTransport`: becomes D4's refusal row.
- SyncDeferredLeaveSync "the retry after the late join's OnJoin": **in-turn version** if the deferral can be forced behind an in-turn join's OnJoin with a hold (to be shown red-then-green in C-2); retired otherwise, with the reason in the PR.
- TicklessPassOrdinal #535 row (~:400–421, the standalone read failing on a land failure): retired; "a land failed before the flip" is covered by the in-turn rows that close the gate during a join (C-2 names the row it relies on).
- HybridEventFrameGolden :141–161 (raw `joinReportingAdmission(admitThroughTransport: false)` plus `syncStateForNewPlayer`): onto a builder join; its golden is re-checked, and any byte change is explained in the PR as in #1452.
- AdapterTestHarnessTests :94, DisconnectOwnership :66/:83 (`legacyJoin`), JoiningAdmission :130: onto a builder join.
- AdapterLateRegistration, TransportAdapterRegisterSession and TakeoverRetiresOldSession's `registerSession` rows: per D7, each fence row is mapped to its join-end counterpart (kept on a builder join) or retired with the reason. The other `registerSession` callers (C4: IntakeAdmittedMembership, SupersedeCloseOrder, ReservedSystemIDJoin, NFCPlayerIDJoin, JoinPlayerIdentity, LandRouterJoinTimeout, PerPlayerSyncTablesScenario, SyncStreamProducer, SyncLag, the legacy helper) use it as join setup and move onto a builder join.
- JoinEndChain R/S/E rows, EventFramePackBytes, InitializeResolversLandFailureHosted (direct `admitJoin` without a builder): a builder argument; rows whose point is the join end's `admitted: false` arm become refusal rows (D4) or retire.
- The 46 adapter-join-frame rows: stay under D1(b), move to the router under D1(a).

## Probes

- `Notes/plans/probes/2026-12-13-pr-c-legacy-join/C1-census.sh`, output `C1-census.out`, git grep at 849e82e2, no build. No `enableLegacyJoin: true` outside tests (C1a); the builder-less API's callers in Benchmarks and Examples (C1b); `behindCommitRepair` in no fixture or doc (C1c); the dying holds' and counters' test users (C1d) and their Sources sites (C1e); the `inTurn` readers (C1f).
- `Notes/plans/probes/2026-12-13-pr-c-legacy-join/C2-reach.sh`, output `C2-reach.out`, at 08b63214 (#1452's head then), whole package with `--no-parallel`, macOS debug. Reach markers per test: 46 adapter join frame, 72 joining entry without `InTurnJoin`, 12 public `syncStateForNewPlayer`, 0 router not-in-turn branch, 0 behind-commit repair.
- `Notes/plans/probes/2026-12-13-pr-c-legacy-join/C4-builderless.py`, output `C4-builderless.out`, at 57a34c6f (#1452's head), no build. Every builder-less call in Tests, Examples and the benchmarks, argument lists read to their closing parenthesis: 107 calls, 62 of them `registerSession` (17 test files), none of those in Sources, Examples or the benchmarks.
- `Notes/plans/probes/2026-12-13-pr-c-legacy-join/C3-nil-builder.sh`, output `C3-nil-builder.out`, at 849e82e2, macOS debug. A router join whose builder returns `nil` runs the router's not-in-turn branch and the client gets `joinResponse` then `firstSync`, joined, with no error.

Assumptions, not yet probed (each gets its check in the PR that relies on it): that the sync-phase failure path can be entered from the admission's builder call in D3 (C-1 shows it with its row); that the 46 adapter-join-frame rows stay green with a builder under D1(b) (C-2); which lag-flow hold replaces `.failedPlanFollowUp` for PerPlayerSyncTablesScenario and SyncOutputVerifier (C-3, D5).
