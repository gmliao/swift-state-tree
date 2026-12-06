# TransportAdapter on the turn core: B1 and B2 against today's main (#546)

**Status:** rev 16.2 of #546's B1 and B2, plan only. **Under review: B1 (§3) and the cross-core seam (§4.2 with §4.2.1–§4.2.3), with §2's gate as it applies to them.** B2 (§4.1, §4.3–§4.7) is **deferred to #954, kept as its design input** (the maintainer, 2026-12-05, #546 issuecomment-7434494815). The plan replaces B1 and B2 of `2026-11-19-adapter-turn-core-rewrite.md` (rev 13: §3.2 "B1" and "B2", §3.3 as it applies to B2, §3.4). That plan stays the record of B0, E, L1 and the B3–B6 outlines; L2 has its own plan (`2026-11-20-remove-adapter-off-mode.md`, done). Code waits for K2-3 (#700) to merge (§7).

**Rev 16.4 (2026-12-06), a note: B2 ships with #1097's step 8** (the maintainer, relayed by Main). The PR that moves adapter work onto the turn core also takes `TransportAdapter` off the generic-turn-core allow-list: the actor goes non-generic on `LandOps` in that PR. So no unspecialized adapter step path ever reaches the hot path. B1 is unaffected: it moves no adapter work onto the core, so its allow-listed generic actor runs only B1's few steps. If B2 is ready before step 8's prerequisites (#1097's PR C) have merged, B2 waits for them. B2's acceptance (§4) and §7 state it; #1097 §5 and its step 8 carry the cross-reference.

**Rev 16.3 (2026-12-06), a note after #954's plan rev 0.2** (`plan/954-chain-api` @ cc019f34). It records decisions taken since rev 16.2; the reviewed text below is unchanged except where a bullet says so:
- **B2 waits for #954's step 3** (the chain engine). B2 is written directly on the chain API as #954's first merged adopter (#954 §2.3, step 4). No hand-stitched B2 comes before it. §4.1 and §4.3–§4.7 stay B2's design input to #954, as rev 16 says.
- **The adapter's actor is erased, decided in #954 §5.3** (the maintainer, 2026-12-05: decide it in the plan, with no later host A/B). This replaces #1097 rev 2b §5's measurement after its step 3. `LandOps` (#1097) is the land's one erasure point, shared by the keeper's model and the adapter's machine; B2 consumes it and adds no erasure of its own. Which adapter sites go through it is #1097 rev 3's adapter audit, which neither plan redoes.
- **B1's machine is non-generic** (§3's second bullet, rewritten in place). B1's machine is empty, so `AdapterMachine` carries no `State` and needs no parameter; #1097 §9 asks for a non-generic adapter machine from B1. §3's reason for `AdapterMachine<State>` was B2's State-typed queries, which now go through `LandOps`. The actor `TransportAdapter<State>` stays generic in B1, so if #1097's step 0 lint (no generic `TurnActor`) has landed, B1's PR takes an allow-list entry for it, stated as temporary; B2's PR, which carries #1097's step 8, removes the entry when it erases the actor (rev 16.4).
- **D27 (Review's #1099 round):** each output commit runs no user code after its final fail-stop check. B2's sync commit is #1099's site (the typed tables' owned copy, `SyncTables.swift`:1255, :1525–1557); #954 §4.8 sets the rule and the tripwire for B2's commit.

**Rev 16.2 (2026-12-05)** answers Review r6's scoped read (rev 16.1 @ d0dfe552: 3 must-fix, 5 should, 2 nits). Closed in r6: the old MF-2 and MF-3, S-a, S-e, S-g and the nit. Each point was read at 3c728337, with #1089's head for the lint count:
- **MF-1:** the guard is its own first statement at each nested site, before the view is built. The phase, the settle and the in-step supersede all use that order, and each busy fixture asserts zero view builds and zero keeper calls besides the refusal (§4.2).
- **MF-2:** the in-step join's seam drives the real `performJoin`. Inside the adapter's real admission callback, it enters an adapter answer, `flush` or read synchronously, then admits. `joinInlineForTesting` and its reply box are gone (§4.2).
- **MF-3:** LKT's base is 6 at #1089's merged head: #1089's fix round removes `admitJoiningSession` (LKT:22), with its requirement and its witness. The third outside caller of the supersede is named (§2, §4.2).
- **Shoulds:**
  - S-1: P9b counts the bare `self.keeper` capture (TA:5682) and pins the helper inventory at the implementation base. The seam table gains the lifecycle calls.
  - S-2: the clear's witness is the synchronous submission at publication, then the recorder's order once drained, and `supersedeRecordsClear` moves to the rows it drives.
  - S-3: the `nonsync` cell pins an input-bearing invocation.
  - S-4: the stepping-keeper mutant submits synchronously from the port callback.
  - S-5: a D22 row hands the chain-link cost to #954, and D11 lists the read-borrow case.
- **Nits:** the last turn's "nothing" is scoped to the refused operation, and `.joinFailed`'s flush order is stated against the answer's enqueue.

**Rev 16.1 (2026-12-05)** answers Review r5's scoped read (pullrequestreview-6201600163: 3 must-fix, 8 should, 1 nit). Review confirmed that B1 ships on its own after K2-3. Each point was read at 3c728337:
- **MF-1:** the guard checks `isInSegment || isStepping || isReading`, before it builds the view or calls the keeper. Each seam's test gets a read-borrow case (§4.2).
- **MF-2:** `refuseNestedQuery` doesn't write the mailbox. It makes `refusesDuringStep`'s two writes exactly: the step holds the side (§4.2).
- **MF-3:** the outside callers of the supersede are success-only. A precondition states it, and there is no forced-refusal test (§4.2).
- **Shoulds:**
  - S-a: `generation(of:)` moves with B2 to #954, and B1 adds two reads (§3, D20).
  - S-b: the in-step join's test names its seam (§4.2).
  - S-c: the grep lint's exemptions, and P9 re-run over every `TransportAdapter*.swift` (P9b).
  - S-d: stale text, and the post-K2-3 lint counts.
  - S-e: nested routes use the supplied recording flag.
  - S-f: outside-route fixtures that show the branch.
  - S-g: where `refuseNestedQuery` lives.
  - S-h: the A/B denominator.
- **Nit:** the stepping-keeper mutant is a synchronous port callback.

**Rev 16 (2026-12-05)** splits the plan after the maintainer's decision on #546: "B2 … waits for #954 and is written with its chain API, as #954's first adopter, instead of hand-rolling chain counting, retirement and the act fence first. B1 … goes ahead after K2-3 as planned." Prose only; no design point changes. What moves:
- **Under review now:** B1 (§3) and §4.2's cross-core seam. Each stands alone. §3 names no B2 detail it relies on. §4.2's rows that name §4.3–§4.5 state the seam those deferred sections would use, and each row says what it needs.
- **Deferred to #954, kept as its design input:** §4.1 (the machine's state, which §4.2 reads as context), §4.3–§4.7, B2's lint rows and its host A/B (§2), the decisions N2, N3, N4, N7 and N8 (§5), and B2's risks (§8). They stay in this file unchanged, so #954's plan can cite them, and Review doesn't read them for this GO.
- **Where the seam's code lands:** with its first adopter, the first change that makes the adapter's core step (B2, as #954's first adopter). In B1 the adapter's core never steps, so a guard or a witness there would count nothing (§4.2).
- **P13's cloud run** (job 1083-p13, (a) and (b) verified) is in this revision (Probes). Its (c) stays open and moves with B2 to #954.

**Rev 15 (2026-12-05)** answers Review's re-check at 65e267e2 (pullrequestreview-6201017996: 7 must-fix, 4 should, 5 nits). Each point was read against 3c728337 before it was answered:
- **MF-1:** a refusal inside the supersede now stops the admission. The refusal travels up `supersedeSessions` → `applySessionPerPlayerPolicy` → `admitJoining`, and `admitJoiningSessionIsolated` returns `.notAdmitted` before the member, the slot, the response or the waiter exist. The guard test uses real answer- and `flush`-side violations, with its zero checks scoped to the refused operation (§4.2, §4.3).
- **MF-2:** the supersede's outside-step callers get a row each: the public `registerSession` (`_registerSessionImpl`, TA:1693) and `performJoinQueued`'s fallback `admitJoining` (TA:2405). Each makes a plain query and submits the clear draft at today's point, before the replacement is a member. The recording order is pinned (§4.2.1, §4.3).
- **MF-3:** the queued-event count leaves the query. Each pass of the supersede's loop reads it with `core.read` at today's point, so earlier passes' version bumps are seen as today. A two-session case pins the exact total (§4.3).
- **MF-4:** `act(_:ifCurrent:)`'s pieces are now named:
  - the generation comes from a between-step core read, `TurnCore.generation(of:)` (rev 16.1: deferred with B2 to #954, which may fence with a chain-carried ticket instead);
  - the keeper calls are synchronous, through `keeperCall`, TA's one `keeper.assumeIsolated` (TA's lint count goes 3 → 1). A bridge can't live in LK or KO under the lint, and the call takes no `read` borrow;
  - the test hold sits before the fence (§2, §3, §4.5).
- **MF-5:** retirement:
  - every `perform` returns a non-nil input, so every late completion steps;
  - a chain is counted once, when its first request is filed, and retired once, at its terminal step;
  - the repair has its own count;
  - teardown and `.land`'s end are made consistent (§4.5).
- **MF-6:** the manual lag pass restarts an ended `.lagTimer` key. The bounded helper cancels the wait and then awaits it. The waiter count is read through a query. Every test that touches B2's changes was read at its body. §4.7 lists the bodies that change (two lag tests and eight fixtures that pass the clock at `init`) and the ones that stay, and it corrects two rev 14.2 claims: `ClosedGatePendingFailureTests` has no firstSync case, and `TransportAdapterDisconnectOwnershipTests.swift:111` supersedes nothing. P13 listed three claims that were read but not run. (a) and (b) have since passed on the cloud (job 1083-p13); (c) is B2's first commit.
- **MF-7:** the held-event overflow has three paths, each with its own transition: the phase's emits, the merged commit, and the standalone immediate send. The pins are ones a single answer can show. Main's full check order is cited (§4.2.3).
- **Shoulds:**
  - S-a: the witness moves to the adapter's call site and covers every keeper call, `notePendingFailure` and `recordsSyncStream` included, under a read borrow too.
  - S-b: `refuseNestedQuery`'s contract is spelled out.
  - S-c: the D-rows and §4.5's holds are aligned.
  - S-d: the A/B counts phase entries per window.
- **Nits:** P8 is recorded as passed; P11's fixture is the passing one; the `KeepsEventsTransport` wording, the TA:3077–3083 cites and the pointer legend are fixed; P10's spike files are on the spike branch.

**Rev 14.2 (2026-12-05)** answers Review r2 (cfb9b04f: 6 must-fix, 5 should, 2 nit), with a code-first spike's results (P10: `spike/1083-mf-bce` at 0bf3f292, run on the cloud, 9 of 9 green):
- **MF-A:** the guard's failure route is the keeper's reentry sentinel, so `callOut` ends the land in the same turn at all three nested sites. The refused query doesn't run, and each site's neutral return is named (§4.2).
- **MF-B:** the supersede's adapter-core part is one nested query, run before its loop. Every write of the supersede is listed with its owner and line (§4.3).
- **MF-C:** §4.2.1 is rewritten per route, from P10's measured core states. The witness is at the keeper's entries, on the submission (superseded in rev 15: it sits at the adapter's call site, §4.2.1). `currentStateLocated` and `syncTurnNow`/`syncNow` get rows. §4.2.1 is the seam's one statement; #1084 and #1086 cite it.
- **MF-D:** `SyncLagPolicy` and `SyncStreamRecordingDetail` become `@PlainData` (P11). `.lagClose` carries `closeGrace`. The timer's interval is snapshotted at each start (§4.1, §4.5).
- **MF-E:** every act re-checks its key's generation at the act, on the actor, with no await between the check and the keeper call. P10 ran it: unfenced, the stale act reached the keeper; fenced, it was refused. In-flight acts retire at the worker's real end, not in `handleAbandoned`. The nil-ticket paths keep today's delay and hold. The quiescence helper cancels at its deadline (§4.5, §4.6, N8).
- **MF-F:** the per-emit overflow transition is the one route, with one actor counterpart. Main's freeze-before-backlog order is kept over rev 13's (§4.2.3, N9).
- **Shoulds:**
  - S1: `markFlipped` from an answer is a named exception (§4.2.2, N5).
  - S2: the lint counts are pinned: unchanged, 3 and 7 (§2).
  - S3: the A/B budget is per phase, with a window and measured frame counts (§2).
  - S4: the D-rows are fixed (§6).
  - S5: the adapter takes a `TurnClock` at `init` (§3).
- **Nits:** `query`; three requests and a timer; the README row.

**Rev 14.1 (2026-12-05)** answered Review's NOT GO on rev 14 (a0dadf25: 6 must-fix, 6 should, 1 nit):
- **MF1:** the nested query's precondition (the adapter core is idle) is stated, checked at the three nested call sites by a guard that counts and ends the land, and tested on its `inSegment` branch (§4.2, N1). B1 adds the public read the guard needs (§3).
- **MF2:** a table of every cross-core call on B2's paths, with where it may run and what it makes visible when (§4.2.1). The rule: no keeper call from an answer or a `flush`; keeper calls run in actor code after the query returns, or in a `perform` (N6). Order witnesses besides the sentinel.
- **MF3:** the flip is marked in the answer, through the attempt's own object, before the frames are enqueued, as today (§4.2.2, N5). Witness: #867's test plus a counter at the enqueue.
- **MF4:** D15 names the two exceptions on B2's paths and what B2 does with each (§6).
- **MF5:** the lag policy and the timer's interval are machine state with setter queries, not `Behavior` (§4.1, N3).
- **MF6:** the lag sync and the repair are split into one external act per request, each after a validating step (§4.5, N7); the natural stop and the explicit stop are defined; the test wait leaves out the lag timer (§4.6).
- **Shoulds:** the machine is generic over `State`, backed by compile probe P8 (§3); the settle keeps fresh reads at publish and release (§4.4); §4.1 assigns every var Review listed; §2 lists the gate lints that change; D8, D10 and D17 reworded (§6); the A/B cells and thresholds stated (§2).
- **Nit:** the adapter's executor is TA:127–131.
- **D18**, added to #954's checklist for this review, is answered in §6.

**Issue:** #546.

**Base:** `main` at 3c728337 (#1074, K2-2 4d-5 PR C). Pointers are at that commit:
- "TA" is `Sources/SwiftStateTreeTransport/TransportAdapter.swift`;
- "LKT" is `Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift`;
- "LK" is `Sources/SwiftStateTree/Runtime/LandKeeper.swift`;
- "KD" is `Sources/SwiftStateTree/Runtime/KeeperModel+Drivers.swift`;
- "KO" is `Sources/SwiftStateTree/Runtime/KeeperOwner.swift`;
- "TC" is `Sources/SwiftStateTurns/TurnCore.swift`, "TAc" is `Sources/SwiftStateTurns/TurnActor.swift`;
- "M" is `Sources/SwiftStateTree/Runtime/KeeperMachine.swift`.

**Decided inputs:**
- #555's golden harness stays as the gate, moved onto the core path by K2-3 (the maintainer, 2026-12-05: keep the harness, on the core). Every step here is gated by the golden compare, as in rev 13.
- B1's code waits for K2-3's merge (Main, 2026-12-05).
- **B2 waits for #954** and is written with #954's chain API as its first adopter; §4.5 and its probes (P10, P13) become #954's design inputs (the maintainer, 2026-12-05, #546 issuecomment-7434494815).
- Rev 13's D4 (a) and the machine's representation rule (B0, #666) hold unchanged.

## 1. Why a new revision

Rev 13 wrote B1 and B2 at base 25dbdbe8, before three changes:
- **L2 is done** (#695, #712, #718, #726, #739, #746). The adapter has no sync cycle: no `withSyncState`, no `beginSync`/`endSync`, no backlog retry (TA has none of `backlogDeferredSyncNow`, `backlogRetryScheduled`, `beginSyncRequests`; P5). Every sync on a live land is a keeper turn that calls `runSyncPhaseInTurn` back (LKT:91–106). Rev 13 itself marked the legacy cycle, `.syncCycle`, the backlog retry and decisions 1 and 4 superseded, and said B2's detail "is rewritten against the one sync path after L2's plan is GO". This is that rewrite.
- **The freeze settle is a keeper sync-only turn** (L2d-1, #726). It calls `runSettlePhaseInTurn` (LKT:104–118) from inside the keeper's turn, like the ordinary phase. Rev 13's decision 2 (the settle as an actor loop over `beginSync`/`endSync`, its commit a query in the segment where `beginSync` returned) has nothing left to stand on.
- **The keeper runs on a turn core** (K2, #1074): `LiveLandTurns<State>: TurnActor` (`LiveLandTurns.swift:149`) with `TurnCore<KeeperModel<State>>`, on an executor the land's actors borrow (`LandExecutorHost`, :65, :160–165). The keeper's turn body calls the adapter's phase from inside the keeper core's step, through `callOut` (KD:160–162, LK:8036; `callOut` LK:7707–7728). So once the adapter is a `TurnActor`, B2's commit query runs inside another core's step (§4.2, P1–P3). Rev 13 had the keeper's turn as actor code.

## 2. The gate

Each step's gate is rev 13's §3 gate in its one-mode form (L1 removed the switch), with the harness on the core path:
- the golden harness (#555), every cell compared, green or listed (`ExpectedDifferences.swift`, `RetiredRows.swift`);
- `swift test`, and with `USE_SYNC_TABLES=false` together with `TYPED_LEAF_VALUES=false`;
- the wall-clock cadence suite as CI runs it (`WALL_CLOCK_TESTS=1`);
- E2E for each `TRANSPORT_ENCODING`;
- the wall-clock baseline lowered for the files the step touched;
- `scripts/pre-push-checks.sh origin/main`.

**B1's gate** is the list above, plus the last bullet of the lint list below (the turn rules lint on `AdapterMachine`'s file) and the Mac check that stands in for B1's A/B (end of this section). The other lint rows and B2's host A/B are B2's, **deferred to #954**: they apply to the change that lands the seam's code and B2's machine.

**Lints that change in the same step as the code they pin** (each step's PR names the new counts):
- `scripts/gate-close-census.sh` allows `outputGate.close(` only in `closeAndNoteOutsideTurn`, `runSyncPhaseInTurnResult` and `closeOutputs`. B2 moves `runSyncPhaseInTurnResult`'s in-turn close into the commit answer; the census's allowed list changes to the answer's function in that step.
- `scripts/lint-turns.sh` (`isolated`, :80–81) and `TurnRulesLintTests.isolatedBoundaries` (`Tests/SwiftStateTurnsMacrosTests/TurnRulesLintTests.swift:74–75`) count `assumeIsolated` per file (S2):
  - TA is listed at 3 today: TA:4013 (`recordsSyncStream`), TA:4041 and TA:4179 (`submitSyncStream`). B2 adds two synchronous keeper calls, §4.5's fenced acts (`syncTurnTicket`, `syncTurnNow`). The bridge can't live in the keeper:
    - LK isn't a listed boundary file, so an `assumeIsolated` there fails the lint;
    - KO's clause 2 (`lint-turns.sh:549–552`) takes only `live.assumeIsolated`;
    - an actor-path keeper (`liveTurns == nil`, LK:170) has no core to `forwardSync` to.

    So every synchronous keeper call in TA goes through one helper, `keeperCall(_:)` (§4.2.1's witness), which holds TA's **only** `keeper.assumeIsolated`. The keeper method it calls forwards through `forwardSync` itself when the keeper is on its core (LK:4917, :4937). TA's listed count goes **3 → 1**. The reason becomes "the adapter's synchronous keeper calls (sync-stream submits, whether it records, a fenced act's ticket or sync turn), on their shared executor".
  - LKT is listed at 7 at 3c728337, at K2-3's head 000bec75 and at #1089's head a3dd2546, where `admitJoiningSession` is still at LKT:22 with its `assumeIsolated` and is still a `LandKeeperTransport` requirement (`LandKeeperTransport.swift:117`). The two requirements #1089 removed (`syncNowFromTransport`, `syncBroadcastOnlyFromTransport`) had no `assumeIsolated`. #1089's fix round removes `admitJoiningSession`'s requirement and its witness (r6 MF-3), so the base is **6 at #1089's merged head (`admitJoiningSession` removed in its fix round)**: at its fix-round head 7dc3f3ed the requirement is gone, `admitJoiningSessionInStep` is required with no default, and `lint-turns.sh:80` lists LKT at 6. The PR re-reads it at its base. B2's nested queries run inside LKT's existing `assumeIsolated` bodies (the in-step admission, the phase and the settle), so B2 keeps that count.
  - §4.2's guard adds none: its keeper call is a `nonisolated` keeper method that goes through `forwardSync`, as P10's witness read did, so it stays under KO's one `live.assumeIsolated` (KO:685–692). LK, LKT and KO keep their counts.
  - **The pinned counts after B2**, against the post-K2-3 base: TA 1 (from 3), LKT 6 (unchanged from the post-K2-3 base), KO 1. The PR re-reads them at its base.
  - The PR that changes a count names the before and after.
- The turn rules lint applies to `AdapterMachine`'s file from B1 on (it's a `TurnMachine`).

**B2's host A/B** (deferred to #954 with B2), rev 13 §5's builds, order and judgement, with these cells and thresholds:
- the cells: #554's five EncodingBenchmark cells (`rows-mp`, `rows-json`, `router-mp`, `rows-mp-100`, `json-control`, `ENCODING_BENCHMARK_PERF_WINDOW=iteration`) plus `nonsync`;
- per cell: mean `instructions:u` above base by more than max(0.5 %, 3 × base's spread) is a regression;
- the per-phase cost (S3, S-d): rev 13's +100-instruction budget was for one `core.read` per message. B2 adds one query per phase (an ordinal, a segment, the view's build), so its budget is **+400 instructions per phase entry**.
  - One `iteration` isn't one phase. The workload also steps ticks, and a tick can call the adapter with `includeSync == false`.
  - Such a call still processes its events: the event loop runs before the `includeSync` check (TA:3053–3076). In B2 that prepass is in the phase answer, so **an entry with events and `includeSync == false` makes a query**. An entry with neither events nor `includeSync` returns `.notRequested` before any view or query (S-h).
  - So each measured window counts the adapter's **query-making** phase entries: calls of `runSyncPhaseInTurnIsolated` with `includeSync || !events.isEmpty`, plus settle entries. A counter at the query's call site gives the count, and the benchmark reads it at the window's edges. The budget divides by that count.
  - The frame counts reported per cell are measured in the same window, so frames per phase entry is a measured ratio.
  - `nonsync` may have no query-making entries, so a per-phase figure means nothing there. Its metric is instructions per input. The denominator is the inputs applied in the window, read from the keeper's input counter at the window's edges, and a window with zero inputs fails the run instead of dividing by zero. The benchmark could open that window around ticks alone, so the cell pins an **input-bearing invocation**: the window is opened by the workload's input phase (actions sent through the keeper), and the counter is sampled at both edges (r6 S-3). The threshold rule is the same as for the other cells.
  - Above +400 per phase entry in any sync cell, B2 stops for the maintainer;
- ACKs gain a query each (`.ack`), and the acks sit outside the timed window (`RouterJoin.swift:285–295`). `router-mp`'s timed span doesn't see them, so B2 adds one untimed count: instructions per ack, measured as the difference of two runs with and without acks in a test harness, reported and not judged;
- ServerLoadTest's zero-disconnect bar for both sides; encoded bytes and the patch and event counts equal base's.

B1 gets no A/B: it adds a core that no per-message path reads (P4, P8 for the shape); a Mac check of identical EncodingBenchmark outputs stands in, as for E.

## 3. B1: the adapter conforms to `TurnActor`, with an empty machine

- `TransportAdapter` conforms to `TurnActor` directly, as `LiveLandTurns` does (a generic actor with a borrowed executor, P4). It stores `let core: TurnCore<AdapterMachine>`, built in `init` with the production clock (`SystemTurnClock`, as the keeper's, `LiveLandTurns.swift:183`), and no mailbox (`Mail = Never`); its limits are the keeper core's.
- **`AdapterMachine` is non-generic** (`@PlainData struct`, in its own file in `SwiftStateTreeTransport`; rev 16.3). B1's machine is empty, so it holds no `State`-typed value and needs no parameter, and #1097 §9 asks for a non-generic adapter machine from B1. B2's `State`-typed queries (the state, `SyncTableBroadcastDiff<State>`, the typed tables) go through `LandOps` (#1097), the land's one erasure point, not through the machine's type. Rev 13 §2.2's reason (the stored state holds no `State`-typed value) decides it again. Rev 16's generic shape, which P8 compiled, is superseded (see Probes, P8). The actor `TransportAdapter<State>` stays generic in B1; the rev 16.3 note above says how a landed #1097 step 0 lint treats it.
- Its `Input`, `Effect`, `Output`, `Key` and `Query` are empty in B1 except `Key.land`, which the machine's first step starts (B2's first query) and B5 ends.
- `perform` and `flush` are empty. No call site changes.
- **SwiftStateTurns, additive:** two `package` reads, each with a core test. §4.2's guard and §4.2.1's witness need them from another module of the package, so neither is public. No production code calls them in B1; their first caller is the seam's code, which lands with B2 (rev 16). B1 adds them so that the seam's code needs no SwiftStateTurns change:
  - `TurnCore.isInSegment`, whether a core is inside a segment (today `inSegment` is `@usableFromInline` internal, TC:146);
  - `TurnCore.isReading`, `borrows > 0`: a `read` borrow is open (TC:535–539), and a `query` or a step from inside it stops the process;

  **Deferred with B2 to #954** (rev 16.1, S-a): `TurnCore.generation(of:)`, a key's generation between steps. Its only planned caller is §4.5's fence, and #954 may fence with a chain-carried ticket instead. If #954 keeps it, its contract has to cover four things: nil for a key never started, for an ended key, and for every key after `endAll`; the new generation after a restart; whether it may be called inside a read borrow; and its core test.

  `isStepping` is `package` already (TC:142).
- **The clock** (S5): `TransportAdapter`'s `package init` (TA:1000) takes a `clock: any TurnClock` parameter, defaulted to `SystemTurnClock`, `package`, and builds its core with it. In B1 the core reads no clock (its machine is empty). `setSyncLagClockForTesting` (TA:3425) stays until B2, which replaces it: lag then reads `Turn.now` (§4.1, deferred), so a test passes its clock at `init`.
- **Access:** the conformance is on a `package` actor (E, #673), so the machine and its witnesses stay `package`: every `TurnMachine`/`TurnActor` requirement and every type they mention (P8). No public API change (the reads and the clock parameter are `package`).
- **Gate:** §2; the goldens pass unchanged. A test pins that the core exists and is idle after a join, a sync and a leave (`pendingWork([.followUps, .requests, .timers]) == 0`; `TurnWork`'s options, `Values.swift:125–129`).

## 4. B2: sync and lag move to the machine

**Status (rev 16).** §4.2, with §4.2.1–§4.2.3, is the **cross-core seam** and is under review with B1. §4.1 and §4.3–§4.7 are B2's, **deferred to #954, kept as its design input**: B2 is written with #954's chain API as its first adopter. They stay here unchanged so #954's plan can cite them. §4.2 reads §4.1 as context, for what the adapter's machine holds, and doesn't rely on §4.3–§4.7's detail beyond what each of its rows states.

**B2's acceptance includes #1097's step 8 (rev 16.4).** B2's PR moves the adapter's sync and lag work onto its turn core. The same PR must also:
- erase the actor: `TransportAdapter` becomes a non-generic actor on `LandOps`' factories (#1097 §5);
- remove `TransportAdapter`'s entry from the generic-turn-core allow-list (#1097 §8.1 item 4) in that PR;
- pass the inlinable check with no adapter entry left.

B2 doesn't merge with the actor still generic. It doesn't open before #1097's PR C (steps 4 and 5) has merged; if B2 is ready first, it waits.

### 4.1 What the machine owns (B2: deferred to #954, kept as its design input; context for §4.2)

From the inventory at 3c728337 (P5; each line checked against TA). "Machine" is stored in `AdapterMachine`; "actor" stays on `TransportAdapter` in B2; "view" is read by actor code and passed in the query's `MembershipView`.

| State | TA | Owner | Notes |
|---|---|---|---|
| `syncSkips` | :205 | machine | |
| `lastSyncSeq` | :378 | machine | |
| `syncLag` | :389 | machine | `SyncLagSession` stores `TurnInstant` since B0's plan (rev 13 §2.2); lag reads `Turn.now` |
| lag counters (`syncLagResyncs` … `syncLagDroppedEvents`, `syncLagTimerSyncRequests`) | :393–410 | machine | |
| `syncLagTimerEpoch`, `syncLagTimerSyncRequestedEpoch` | :406, :408 | machine | the `.lagTimer` key's generation (read between steps through `TurnCore.generation(of:)`, deferred with B2 to #954) and one field (§4.5) |
| `syncLagPolicy` | :387 | machine | set after init by `LandManager` (`LandManager.swift:654–656` → `setSyncLagPolicy`, TA:835–836): a setter query `.setLagPolicy` (N3). `SyncLagPolicy` (SyncLag.swift:7) isn't `@PlainData` today; B2 annotates it in place, and gives `decisionsOff` (SyncLag.swift:27) its type, `package private(set) var decisionsOff: Bool = false`: the macro checks only a stored property with a type annotation (P11, run). Its stored fields are `Duration`s, `Int`s and a `Bool`, each `PlainData` (`Duration`: PlainData.swift:94). Adding a conformance to a public type is additive, and the annotation changes nothing a caller sees (P11, MF-D) |
| `syncLagTimerInterval` | :411 | machine | a test setter (`setSyncLagTimerIntervalForTesting`, TA:3435): a setter query. Today the timer reads it **once per start** (`let interval = syncLagTimerInterval`, TA:3527) and its loop reuses that value, so a change applies to the next start. B2 keeps that: the start stores the interval with its generation (`lagTimerIntervalAtStart`), and each re-arm reads that, not the setting (MF-D) |
| `syncEngine` (value part) | :413 | machine | the layout table travels in `CommitTools` (rev 13 §2.1–2.2); the commit calls only the `staged:` overloads (e.g. TA:4580–4585), so planning writes no engine storage (P5) |
| `syncPhaseCommits` | :685 | machine | the commit epoch; the standalone initial sync's behind-commit check moves into `.initialSyncCommit`'s answer |
| `syncFailedPlans` | :820 | machine | counted where a plan throws (TA:3955) |
| `syncStreamDetail` | :860 | machine | has a setter (`setSyncStreamDetail`, TA:231–233): a setter query. `SyncStreamRecordingDetail` (ReevaluationSyncStream.swift:339) is an `OptionSet` over one `Int`; B2 annotates it `@PlainData` (P11, MF-D) |
| `keyScopeResetPending`, `broadcastKeysMayBeDefined` | :765, :771 | machine | not in rev 13's list |
| `carriedDirtyFields` | :776 | machine | |
| the sync-stream sets | :784–797 | machine | |
| `lastSyncFailureLog` | :823 | machine | an instant; reads `Turn.now` |
| `pendingEventManager` | :872 | machine | the settle's publish and release read it with `core.read` (§4.4) |
| `initialSyncsDroppedBehindCommit` | :674 | machine | counted in `.initialSyncCommit`'s answer, with the check above |
| `initialSyncsDroppedStale`, `initialSyncsDroppedLandFailed` | :670, :678 | actor | counted by the actor's re-checks before the query (TA:5453–5470) |
| `inTurnJoinFlips`, `eventsHeldForJoiningSessions` | :661, :687 | actor | counted per flip by `.flipped`'s `flush` (they count actor-owned joins) |
| `framesDroppedLandFailed` | :681 | actor | counted by the outbound enqueue (`TransportAdapter+Outbound.swift:39`), which stays the actor's |
| `heldEventOverflows` | :690 | **removed** | each of the three overflow paths has its own transition (§4.2.3, MF-7): the phase answer's scratch, the merged commit's answer, and a local list in the out-of-phase immediate send. `failHeldEventOverflows` (TA:4299) and `enqueueEventSynchronously`'s `defer` (TA:2950–2952) go |
| `sessionTickets` | :499 | actor | membership (B3); the stamps the commit reads go in the view |
| `joinFlipBudgetForTesting` | :700 | actor | read by `readyInTurnJoins`, which builds the view's joiners |
| `capturesJoinCommits` | :3562 | actor | the test capture in `.flipped`'s `flush` |
| `tracksSyncLag` | :375 | `Behavior` | a `let` set in `init` |

**Query-local, not stored:** `planSyncSeq`, `planResyncPlayers`, `syncOutputRead` and `inTurnSyncStreamDrafts` (TA:382–383, :780, :4009) live only while one plan runs (`runSyncPhase`'s `defer`, TA:3946–3947; the drafts are taken at the phase's end, TA:3039). They become locals of the commit answer.

**Removed:** `backgroundSyncTasks` and `nextBackgroundSyncTaskID` (TA:208–209), `syncLagTimer` (:405), `syncLagTimerSyncsInFlight` and its test waiters (:3710–3713). The core's requests and timers replace them (§4.5), and the test waits move to §4.6.

**Stays on the actor in B2** (membership is B3's; the freeze's control is B5's): `joiningSessions`, `joinWaiters`, `inboundAfterFlip`, held events, `endedSessions`, `inboundClosedSessions`, `initialSyncingPlayers`, `connectionGenerations`, `debugFreezeState`, and the rows marked "actor" above. The commit reads them through a `MembershipView` (rev 13 §3.2) and changes them only through outputs (§4.3).

**The view** (built by actor code right before each query): the joiners, each with its `JoinAttemptEnd` (§4.2.2); the membership stamps (`currentMembershipStamp`) the event queueing and the plan read; `recordsSyncStream` (today `keeper.assumeIsolated { $0.recordsSyncStream }`, TA:4013); `endedSessions` and the writer's `isFinished` for the lag pass; whether the land holds events for joining sessions (`holdsEvents`).

**Tools** (rev 13 §2.1, unchanged): `CommitTools` (the encoders, `perPlayerTables`, the broadcast tables, the layout table, the writer, the output gate) travels in the query's value and is never stored. **`Behavior`** holds only what is fixed at `init`: `tracksSyncLag`, the keeper's `hasPeriodicSync` (a `nonisolated` fixed read, LK:1844), and `syncFailedPlanFollowUpDelay` (a constant, TA:802).

### 4.2 The in-turn commit: a query from inside the keeper's step (the seam: under review)

**What stands alone here** (rev 16). §4.2 is the rule set for any call between the adapter's core and the keeper's, whoever writes the code that makes one:
- the nested query's precondition, and its guard with the refusal route;
- the route table and the submission witness (§4.2.1);
- the flip's mark (§4.2.2);
- the held events and the freeze (§4.2.3).

The commit, the settle and the supersede are its three nested sites. Their machines are B2's (§4.1, §4.3, §4.4, deferred), and the rows here say only what crosses the seam at each site. **Its code** (`nestedQuery`, `refuseNestedQuery`, `keeperCall`/`awaitKeeper` with the witness and its grep lint) lands with its first adopter: the first change that makes the adapter's core step, B2 as #954's first adopter. In B1 the adapter's core never steps, so a guard or a witness there would count nothing. B1 provides the reads the code needs (§3).

The keeper's sync-only turn and its tick turn call `runSyncPhaseInTurn` synchronously inside the keeper core's step, through `callOut` (KD:160–162, LK:8036), on the shared executor (`TransportAdapter.unownedExecutor` is the keeper's, TA:127–131; `assumeIsolated`, LKT:104). In B2 `runSyncPhaseInTurnIsolated` first runs §4.2's guard as its own statement (`guard let refused = nestedQueryRefusal(through:)` returns the neutral output), and only then builds the `MembershipView` and calls `nestedQuery(.syncPhase(read, events, view, tools))`, which calls the actor's `query`. A call of the shape `nestedQuery(.syncPhase(…, view, …))` alone would build the view first, because Swift evaluates the argument before the call (r6 MF-1); the answer runs rev 13's decision 5 (the event prepass with `PhaseScratch`, then the commit's steps 0–7) and returns the `InTurnSyncOutput` the keeper reads today, `keepsEvents` included.

**What that means for the two cores** (decision N1):
- **No trap.** Each core's step guards count its own borrows (TC:536, :639–640, :703–705), so a query on the adapter's core from inside the keeper core's step isn't refused by either (P2 by reading; P3 ran it).
- **The precondition: the adapter core is idle.** `TurnActor.query` runs the answer's segment before it returns only when the core isn't inside a segment (TAc:105–121): "Called from inside a batch …, it leaves when that batch drains, after the return." A write borrow traps instead. So the keeper sees the phase's flips, held events and closes in the same turn only if no adapter segment is running when the keeper's `callOut` queries. That is true when nothing runs the keeper synchronously from an adapter segment, which §4.2.1's table makes a rule.
- **The guard.** The three nested queries go through one helper, `nestedQuery(_:)`: the sync phase here, the settle (§4.4), and the supersede inside the keeper's in-step join (§4.3). It checks `core.isInSegment || core.isStepping || core.isReading` (B1's reads plus `isStepping`) **first**, before it builds the view or makes any keeper call (MF-1). So the guard is a **separate first statement** at each site, not a check inside `nestedQuery` behind an argument already built (r6 MF-1): `nestedQueryRefusal(through:) -> LandFailure?` runs and returns, then the site builds its query's arguments, then `nestedQuery` queries. The phase, the settle and the in-step supersede all use that order. Built first, the view would call `recordsSyncStream` while the adapter is busy, which the witness would count before the refusal. P10 measured two of the states on a keeper step: from inside the adapter's `flush`, `adapterInSegment=true`; from inside an adapter answer, `adapterStepping=true` (a query there traps, TC:703). The third is an open `core.read` borrow. It leaves both of the others false, and `stepAnswer` traps on it (`fatalError("TurnCore: a step was entered while a read is open")`, TC:702–705).
- **Its failure route is the keeper's reentry sentinel** (MF-A). A violation is counted on the adapter (`nestedQueryRefusals`) and calls one `nonisolated` keeper method through `forwardSync`: `LandKeeper.refuseNestedQuery(through entry: String) -> LandFailure`. On the core it is `LiveLandTurns.refuseNestedQuery(through:)` (S-b).
  - **Where it lives** (S-g). The `LandKeeper` entry goes in `LandKeeper.swift`, beside the other synchronous `package` entries that forward with `forwardSync` (`syncTurnTicket`, LK:3465 at K2-3's head, 000bec75). The facade rule (`lint-turns.sh` `facade`) covers only `KeeperOwner.swift`'s `LandKeeper` extensions. If K2-3's merge has moved those entries into the facade, `refuseNestedQuery` goes with them as one forwarding expression. The core twin goes in `KeeperOwner.swift`'s `extension LiveLandTurns`, beside `refusesDuringStep` (KO:44–49), which isn't a facade entry.
  - It opens with `precondition(core.isStepping)`. Every nested site runs inside the keeper's `callOut`, so the keeper's core is stepping, and a call from anywhere else is a bug. `refusesDuringStep` guards the same way (KO:44–49).
  - It returns the `LandFailure` the sentinel reported (`sentinel.noteRefusal(through:)`'s `reported`). The phase and the settle need that value for their neutral returns.

  It makes `refusesDuringStep`'s two writes exactly (KO:44–49, "the keeper's `noteReentry` without the mailbox"), and nothing else (MF-2):
  - `let reported = sentinel.noteRefusal(through: entry)`, which raises `reentryViolations`;
  - `sentinel.closeGate(store.attachedGate.port ?? store.boundRequester.port, for: reported)`, which reads the gate from the side's two boxes so that nothing borrows the side the step holds.

  No mailbox write: the keeper's core is stepping (the precondition), and a mailbox write would borrow the held side and trap. It isn't needed: `noteRefusal` raises the count, and `callOut` ends the land in this turn.

  Every nested site runs inside the keeper's `callOut` (KD:160–162 and LK:8036 for the phase, LK:9512 for the settle, M:1867 for the in-step join). `callOut` compares `reentryViolations` after the call and returns `.refused`, so the keeper ends the land **in the same turn**, before it reads the call's answer (LK:7720–7725). A `LandFailure` sent through `submitLandFailure` would not: it is a `sendNoted` (KO:604–606) and queues behind the running step.
- **The refused query doesn't run.** The site returns a neutral value that `callOut` discards:
  - the phase returns `InTurnSyncOutput(.landFailed(reported), syncStream: [])`;
  - the settle returns `InTurnSyncOutput(.landFailed(reported), syncStream: [], settle: .failed(reported))`, the shape `runSettlePhaseInTurnIsolated` returns today (TA:6591–6608), not a bare `InTurnSettleCommit` (S-b);
  - the in-step join returns `.notAdmitted` with no drafts, and the refusal **stops the admission** (MF-1, below).

  So **the refused adapter operation** commits nothing, flips nothing, enqueues nothing and admits no one. The land's last turn as a whole can still do some things (r6 nit). The keeper may already have inserted the join's entry. The failure records a terminal entry. And frames already in the writer still drain.
- **The supersede's refusal travels up a `Void` chain** (MF-1). The supersede's query sits three calls below the admission: `admitJoiningSessionIsolated` (TA:2088) → `admitJoining` (TA:1829) → `applySessionPerPlayerPolicy` (TA:1662) → `supersedeSessions` (TA:2037). The last two return `Void` today, and `admitJoining` goes on after the policy call: it registers the member (TA:1838), allocates the slot (:1845), encodes the response through `joinResponse` (:1848), and starts the waiter (:1857). So B2 changes the chain's return types:
  - `supersedeSessions` returns `SupersedeOutcome` (`.done` or `.refused(LandFailure)`). The query runs before its loop (§4.3), so a refusal returns before any of the loop's writes.
  - `applySessionPerPlayerPolicy` returns that outcome.
  - `admitJoining` returns `Int32?`, nil on a refusal. It returns before `registerPlayer`, so no member, no slot, no response and no waiter.
  - `admitJoiningSessionIsolated` maps nil to `.notAdmitted`. The expected admission it removed first (TA:2089) stays removed, as with any admission the keeper ends: the land ends in this turn, and `performJoinQueued` gets the land's failure from the keeper's join.
  - **The outside callers are success-only** (§4.2.1, MF-2; r5 MF-3). There are three call paths (r6): the public `registerSession` → membership queue → `registerSessionCheckingKeeper` → `_registerSessionImpl` (TA:1534); `performJoinQueued`'s fallback `admitJoining`, after the keeper's join reply (TA:2371); and `performJoinQueued` → `_registerSessionImpl` after the admission (TA:2410 at #1089's head). Each runs from the membership queue's task, which no synchronous adapter segment spans. They make a plain `query(.supersede(…))` with no `nestedQuery` guard, outside any keeper step, so the outcome is always `.done`. Each states it with `precondition(outcome == .done)`, and there is no forced-refusal test: forcing the guard there does nothing, and forcing `refuseNestedQuery` would hit its keeper-step precondition. No cleanup path is defined, because none is reachable. Rejected: a synthetic outcome injected below the sentinel. It would need a cleanup for state each caller has already written (`_registerSessionImpl` renews the ticket and clears lag state first; the fallback runs after the keeper's entry and `memberJoinAttempts`), for a path no input can reach.
- **Its tests** (MF-1). Each violation is real: the keeper's turn really runs from an adapter step, through a test seam that calls the keeper synchronously, not through a flag that fakes the core's state. Three seams, one per state:
  - from an adapter `flush` (the core is in a segment);
  - from an adapter answer (the core is stepping);
  - from inside an adapter `core.read` closure (a read borrow is open; r5 MF-1). The guard refuses there before anything queries, so the read doesn't trap.

  **The synchronous keeper entries the seams use** (S-b):
  - **phase and settle:** the keeper's existing synchronous `package` entries that step an idle keeper inline: `syncTurnNow(via:reason:)` for the phase, `settleTurn(via:fence:)` for the settle (LK:1759 at K2-3's head, 000bec75). Each forwards with `forwardSync`.
  - **in-step join** (r6 MF-2): the real async join, `performJoin`, with no new keeper entry. Rev 16.1's `joinInlineForTesting` is withdrawn. Its reply box had no assured completion: a closed intake drops a callerless `send` before `finishJoin`, a join that reaches `.awaitLeave` needs a caller (`KeeperMachine.swift:2611–2625`), a resolver moves the admission past the busy window, and `finishJoin` would change for a test.
    - **The busy state comes from inside the real admission callback.** The adapter's `admitJoiningSessionIsolated` gets a test hook at its first statement, before the admission, using the port-callback pattern the keeper's tests already use (a hook the keeper's `callOut` invokes synchronously on the shared executor). The hook enters the adapter's core synchronously in one of the three states: a test query whose answer runs the admission (stepping), a test input whose `flush` runs it (in a segment), or a `core.read` closure that runs it (read borrow). The admission's supersede then meets the guard in that state.
    - **The fixture is real.** The land has no join resolvers, so the admission runs in the join's own step. A first `performJoin` of the same player makes the member the supersede would replace, and the joining session has a real response closure. So the zero-response and zero-waiter checks can catch a regression.
  - **What the join test observes** (S-b):
    - **at the callback boundary**, through a test capture in `admitJoiningSessionIsolated`: the admission is `.notAdmitted`, with +0 adapter writes (members, slots, response calls, waiters), and the superseded member is still a member;
    - **the keeper's caller**, `performJoin`'s real reply: the land's failure (`JoinError.landShuttingDown`). The keeper discards the callback's result and starts the failure teardown;
    - **later membership reads** see the teardown, not the refused admission.

  Each seam drives each nested site:
  - the sync phase;
  - the settle;
  - the in-step join with a superseded session present.

  Every zero check is **scoped to the refused operation**. It is a delta read across that one call, because the fixture commits and enqueues before it (the join that makes the old session, its firstSync). Checked for each:
  - one counted refusal (`nestedQueryRefusals` +1) and `reentryViolations` +1;
  - **zero view builds** (a `MembershipView` build counter, +0) and **zero keeper calls besides the refusal** (the witness, +0), in every busy state (r6 MF-1);
  - `keeperCallsFromAdapterStep` +0: the refusal is exempt from the witness (§4.2.1);
  - the land ended in that turn;
  - for the phase and the settle: +0 commits (`syncPhaseCommits`), +0 flips, +0 frames enqueued;
  - for the join: the admission is `.notAdmitted`. The new session is no member, no slot is allocated for it, the response closure was called 0 times, and `joinWaiters` holds no entry for it. The old session is still a member, because nothing was superseded.

  The mutant that drops the guard fails the phase case: the query then answers with its outputs still queued (TAc:105–121), and the flip shows up in the batch's drain after the return. The mutant that drops the join's propagation (MF-1) fails the join case: the member and the waiter exist. P3 covered the idle branch, and P10 the core states at each route.
- **Effects and timers the answer files** start from inside the keeper's step. They act only after the keeper's step yields the executor (a `perform` runs in its own task; a timer's sleeper wakes later), and the answer installs no hold that suspends anything. P3 (c) and (d): a request and a timer filed by a nested answer run, and their inputs come back to the inner core after the outer step. P3's timer ran on the test clock; B2's lag-timer test is the first to arm a real sleeper this way.

Rejected: answering a value and applying the outputs after the keeper's turn. Rev 13 §3.2 ("Bridges") says why: the keeper reads the phase's effects (flips, `keepsEvents`, `hasJoinsAwaitingSync`) in the same turn.

#### 4.2.1 Cross-core calls on B2's paths: the seam (decision N6)

This section is the one statement of the cross-core seam between the adapter's core and the keeper's. #954's D18 row, #1084 (#953) and #1086 (#1076) cite it.

**The four routes, measured.** P10 ran a keeper and an adapter stand-in, two `TurnActor`s on one executor, and read both cores' states at each place B2's code can make a keeper call:

| Route | `adapterStepping` | `adapterInSegment` | `keeperStepping` | What that means |
|---|---|---|---|---|
| from an answer of a nested query | true | false | true | `query` on an idle core steps the answer before any segment (TAc:116–121), so `isInSegment` can't see it |
| actor code right after a nested query returns | false | false | **true** | still on the keeper's `callOut` stack: the keeper's step is running |
| from the adapter's `flush` | false | true | true | when the keeper was run from that flush |
| actor code outside any step (an adapter entry, a `Task`) | false | false | false | nothing steps |

Two consequences, each a rule:
- **"After the query returns" is outside the keeper's step only on outside routes.** On the three nested sites (the phase, the settle, the supersede), the code after the query still runs inside the keeper's step. There, `submitSyncStream` is refused (`refusesDuringStep`, KO:612–617), and `submitLandFailure` silently queues behind the step (KO:604–606).
- **No keeper call from an answer or a `flush`, on any route.**

**The rule, per route:**
- **Nested phase and nested settle:** keeper work goes back in the return value. Drafts go in `InTurnSyncOutput`'s drafts, and failures in `.landFailed` / `.failed`. The keeper records them in its turn, as today.
- **Nested supersede (the in-step join):** clears go to the in-step join's sink (`SyncStreamClearSink`, TA:4183–4188), returned as `InStepJoinAdmission.syncStreamDrafts`, as today. Nothing is submitted.
- **Outside routes only:** actor code submits right after the query returns, in the same segment. The outside supersedes (MF-2) are the exception: they submit at today's point, after their loop (the rows below).

| Call | Today | Route in B2 | Where it may run in B2 | Visible to the keeper | Witness |
|---|---|---|---|---|---|
| `recordsSyncStream` read (`keeper.assumeIsolated`, TA:4013) | in the commit | **outside routes only** (S-e) | actor code, into the view, before the query. On the nested routes no keeper read is made: while the keeper steps, `recordsSyncStream` reads the last step's mirror. The phase and the settle use the `recording` they are passed, and the in-step admission uses the `recordsSyncStream:` flag its call carries (LKT's `admitJoiningSessionInStep`) | now (fixed during the land's life) | lint count (§2) |
| `submitSyncStream`, a standalone initial sync's `.legacyCycle` drafts (TA:4041) | in the commit's `defer`: steps an idle keeper at once | outside (`_syncStateForNewPlayer`, an adapter entry) | `.initialSyncCommit`'s answer returns the drafts; the actor submits them right after the query returns, in the same segment | at that submit, before any other adapter segment: commit order stays stream order | a standalone firstSync followed by an in-turn phase: the recorded stream lists the firstSync's entries first |
| `submitSyncStream`, a disconnect's clear (TA:4179) | in the clear: steps an idle keeper | outside (the disconnect, after `keeper.leave`) | `.playerCleared(outsideTurn: true)`'s answer returns the draft; the actor submits it after the query returns | at that submit | the disconnect-clear stream test |
| a supersede's clear | to the sink (TA:4183) | nested (the in-step join) | the supersede's query returns the draft; actor code appends it to the sink (§4.3) | in the keeper's step, with the admission | the supersede stream test, P10's `clearsToSink=true` |
| a supersede's clear, **public `registerSession`** (MF-2) | `_registerSessionImpl` (TA:1693) calls the policy with no sink, so `recordSyncStreamClear(_, into: nil)` submits through `keeper.assumeIsolated { submitSyncStream }` (TA:4170–4179) after the loop, before `registerPlayer` publishes the replacement (TA:1694) | outside (an adapter entry, in the membership queue, after its keeper check) | a plain `query(.supersede(…))` before the loop (no `nestedQuery`: no `callOut` encloses it). Its answer returns the draft, and the actor submits it through `keeperCall` (TA's one `keeper.assumeIsolated`, §2) **after the loop and before `registerPlayer`**, today's point | at that submit, which steps an idle keeper at once (KO:610–617) | a register-supersede case on a recording keeper: the recorded stream holds the clear before the new session's firstSync entries, and the clear's position relative to the old session's last entries is the same as on main. Suites that reach it today and assert the order: `leaveRecordReplays`, `supersedingJoinWithOnJoinRecordsItsClear` (§4.7). `supersedeRecordsClear` drives `performJoin`, so it's credited to the in-step and fallback rows instead (r6 S-2); `SupersedeCloseOrderTests` and `PerPlayerSyncTablesScenarioTests.swift:536` reach it without a recorder |
| a supersede's clear, **`performJoinQueued`'s fallback** (MF-2) | the fallback `admitJoining` (TA:2405), after the keeper's join returned, with no sink: submitted as in the row above | outside (actor code after the join's `await`) | as the row above: a plain query before the loop, then the draft submitted after the loop and before `admitJoining`'s `registerPlayer` | at that submit | a fallback admission (the keeper didn't admit in its step) with an old session of the player: the same order checks as the row above |
| `notePendingFailure` and `submitNotedFailure`, through `failOutsideTurn` (TA:5879–5890) | after an out-of-phase event loses its frame (TA:2934) and after a firstSync fails (TA:5508) | outside | the answers of `.mergedEvent` and `.initialSyncCommit` return the failure; the actor runs `closeAndNoteOutsideTurn` right after the query, then awaits the submit, as today | the note at once (the keeper's next step ends the land first); the wake at the submit | `ClosedGatePendingFailureTests`' out-of-phase event cases (:230, :257, :277), read unchanged (§4.7); the file has no firstSync case, so B2 adds one for the firstSync failure's note and wake; the gate-close census (§2) |
| an in-turn phase's or settle's failure | `.landFailed` (TA:3058–3066, :3113–3121) / `.failed` | nested | returned in the output, unchanged | in the same keeper turn | the in-turn failure tests unchanged |
| `refuseNestedQuery` (§4.2's guard) | none | nested, on a violation | in `nestedQuery`, before the refused query | `callOut` ends the land in that turn | §4.2's guard test |
| `currentStateLocated` (TA:5444) | the initial sync's read, before its query | outside | unchanged: actor code before the query | now | the initial sync tests |
| `syncTurnNow` / `syncNow` (TA:3322, :3375) | `syncNow`'s request of a sync-only turn | outside (the caller's task) | unchanged | as a keeper entry | the `syncNow` tests |
| `syncTurnTicket`, `syncTurnNow` (the repair, the lag sync, TA:3391–3395, :3701–3706) | in background `Task`s | a worker's act | each in its own `perform`, which hops once to `act(_:ifCurrent:)`; after the hold and the fence, `act` calls the keeper synchronously through `keeperCall` (§4.5, N8, MF-4) | as a keeper entry, after the adapter's step | §4.5's fence tests |
| `hasPeriodicSync` | `keeper.hasPeriodicSync` reads | any | `Behavior` | fixed | none needed |
| lifecycle calls: `requestJoinSyncTurn` (TA:223, :2440, :6705), `debugDrain` (:6505), `settleTurn` (:6525), `debugResume` (:6668) (r6 S-1) | awaited from adapter entries and the freeze/resume path | outside | actor code through `awaitKeeper`, never from an answer or a `flush` | as keeper entries, after any adapter step | the submission witness |
| the lag close (TA:3916–3924), the inbound drains, the join waiters' resume | from the commit or its `flush`: a `Task`, a continuation | any | `flush` (each starts a task or resumes a continuation; none calls the keeper synchronously) | after the step, in their own tasks | the submission witness |

**The outside rows' fixtures show their branch** (S-f). `supersedeRecordsClear` (`SyncStreamProducerTests.swift:202`) and the leave and replay tests run through `performJoin` or a router join, so their marker order could pass while one outside branch's submit was broken. So each outside row gets its own fixture, driven through that row's entry, with a per-branch submit counter (`outsideSyncStreamSubmits[branch]`) beside the recorded order:
- public `registerSession`;
- `performJoinQueued`'s fallback (a keeper that didn't admit in its step);
- the standalone initial sync;
- the disconnect's clear.

Each fixture asserts two things (r6 S-2). Its branch's counter moved by one and the others by zero. And for the supersedes, the clear comes **before the replacement membership is published**. The keeper numbers and submits the clear synchronously, but a task applies it to the recorder actor afterwards, so the recorder can rightly lag the publish. So the order is checked in two places:
- **At the publish**, through a test capture at `registerPlayer`'s first observable effect: the keeper's synchronous submission trace already holds the clear (its sequence number), and the branch counter has moved;
- **After draining the recorder** (`waitForSubmissions`): the recorded stream holds that clear, identified by its sequence number, before the new session's `firstSync` entries.

**The submission witness** (MF-C, S-a). It sits **at the adapter's call site**, where the caller is known, not at the keeper's entries. Every keeper call in TA goes through one of two helpers: `keeperCall(_:)` for a synchronous call (it holds TA's one `keeper.assumeIsolated`, §2) and `awaitKeeper(_:)` for an awaited one. In debug builds each helper, before the call, reads the adapter's own core and counts a call made while that core `isStepping`, `isInSegment` or `isReading` (`keeperCallsFromAdapterStep`):
- **Attributed to the calling adapter.** A keeper-side witness would read "the attached adapter", but the first ticket request can bind a keeper that has no adapter attached yet (`bindSyncRequester`, LK:4920). The helper needs no binding.
- **Every keeper call goes through it**, the ones rev 14.2 left out included:
  - `submitSyncStream`, `submitLandFailure`, and §4.5's acts (`syncTurnTicket`, `syncTurnNow`);
  - `notePendingFailure` (LK:755), called synchronously by `closeAndNoteOutsideTurn` (TA:5890);
  - the `recordsSyncStream` read (LK:4533, TA:4013);
  - `currentStateLocated`, `hasPeriodicSync` and `syncNow`'s `syncTurnNow`.

  A grep lint pins it: TA has no `keeper.` / `keeper?.` reference outside the two helpers and the guard's `refuseNestedQuery` call (exempt, below), and the PR states the count. **Two more explicit exemptions** (S-c), neither a call into the keeper's isolation:
  - `nonisolated var unownedExecutor { keeper.unownedExecutor }` (TA:130);
  - `init`'s `precondition(keeper.isLive, …)` (TA:1025).

  P9b (Probes) scanned every `TransportAdapter*.swift` file at 3c728337. All 38 references are in `TransportAdapter.swift`: one is inside a log string (TA:1381), two are the exemptions, and **35 are calls the helpers take over**. They are the join, leave, action and event entries, the sync and freeze/settle paths (TA:6505–6705), the lag and repair, and the reads `hasPeriodicSync`, `failure` and `isDraining`.
- **A read borrow counts.** A positive `core.read` borrow is a third state: a keeper call there can't step the adapter back, because a `query` from inside a `read` stops the process (TC:535–539). So the helper counts `isReading` as well. The rule that goes with it: no keeper call from inside a `read` closure. B2's reads (the settle's publish and release, §4.4; the supersede's count, §4.3) call no keeper.
- **Exempt:** `refuseNestedQuery`. It is the guard's own route, made only during an adapter step and only on a violation, and counted by the guard (`nestedQueryRefusals`). So the guard test expects the witness at +0 and the refusal count at +1.

B2's suites assert the witness stays zero across tests that exercise every row. It is at the submission, not at the keeper's step entry, because a queued send (`sendNoted`) steps later, outside the adapter's step, where an entry-side count would miss it. Mutants:
- a submit moved into `flush`: the witness counts one;
- **a failure sent from an answer** (`submitLandFailure` inside `.mergedEvent`'s answer): the witness counts one. `.mergedEvent` runs on an outside route, where `sendNoted` can step an idle keeper inline. So the mutant runs twice:
  - **idle keeper:** the failure steps at once, inside the adapter's answer, which the witness counts, and the keeper's land ends before the answer returns;
  - **stepping keeper** (r6 S-4): a keeper step's synchronous port callback, which `callOut` invokes on the shared executor, calls the mutant's **synchronous** entry: the adapter answer that submits the failure, not the async `sendEvent`, whose task would let the keeper's step end first. The test confirms the keeper's core is stepping when the failure is submitted (a capture of `isStepping` at the submission), and that the failure applies only after the outer step: the land is live when the callback returns and has failed once that step ends. The witness counts it all the same.

With the sentinel, this covers both directions: an adapter call into a keeper body (the sentinel) and a keeper call from inside an adapter step (this witness).

#### 4.2.2 The flip is marked before publication (decision N5)

Today the commit marks each flipped attempt (`joining.inTurn?.attemptEnd?.markFlipped()`, TA:4447–4449) before it enqueues the frames (TA:4482): "once the client holds it, the router must already answer a second join as joined (#867)". In B2 the commit, and its enqueue, run in the answer, and the joins stay the actor's. So the view carries each flipping joiner's `JoinAttemptEnd` (a lock-backed `@unchecked Sendable` class, `JoinTimeout.swift:131`, :143), and the answer calls `markFlipped()` on it before it enqueues, in today's order. The rest of the flip (the join waiter's resume, `inTurnJoinFlips`, the held-events count, the test capture) stays `.flipped`'s `flush`, which runs before the query returns. Nothing outside the adapter observes those before the writer's consumer does.

**A named exception to the turn rules** (S1). `markFlipped()` from inside an answer is a write the router sees: `JoinAttemptEnd` is a lock-backed class, and `LandRouter.swift:880` reads `isFlipped`. Neither the machine-file lint nor `@PlainData` sees a call made through an object in a query's payload. So B2 records it in `docs/turns/README.md` and its `.zh-TW.md` (the bilingual rule), next to the other exceptions, with:
- the call: one per flipping joiner, in the answer, before that joiner's frames are enqueued;
- why it is there: the router must answer a second join as joined once the client can hold the response (#867);
- its witness: `joinResponsesBeforeFlip` below.

Witnesses: #867's test, `joinAfterResponseBeforeRouterFlip` (`HandshakeFrameLimitTests.swift:703`), unchanged; and a counter at the enqueue, `joinResponsesBeforeFlip`, which counts JoinResponse frames enqueued for an attempt not yet marked flipped. B2's join tests assert it stays zero; a mutant that marks in `flush` makes it non-zero deterministically (the timing test alone could pass by luck).

Rejected: an ordered publication product, an output `.publish(attempt, frames)` whose `flush` marks and enqueues in one shell operation. It keeps the order and removes the exception, but it moves the enqueue, and the output gate's check before it, out of the answer, where rev 13's decision 5 places the commit's gate check and enqueue together. (Rev 14.1 gave the gate-close census as the reason. That was wrong: the census counts `outputGate.close(` only, not the enqueue.) If the maintainer prefers no exception, this is the alternative, and only the enqueue's position changes.

#### 4.2.3 Held events and the freeze in the answer (decision N9, MF-F, MF-7)

**Today's overflow, three paths.** An event held for a joining session that goes over the bound fails that session's join "once the emit is done, never inside the target resolution (#69)" (TA:2948–2949). The three paths:
- **In-phase, not merging** (`json`, `opcode`, or a hybrid encoding). `runSyncPhaseInTurnResult`'s loop (TA:3054–3075) → `enqueueEventSynchronously` (TA:2943) → `sendEventImmediately` (TA:3151) → `sessionIDs(for:holding:)` (`TransportAdapter+Outbound.swift:137–156`) → `holdOrDropEvent` (TA:4279).
  - An overflow appends to `heldEventOverflows` (:4285).
  - Each `enqueueEventSynchronously` call's `defer` (:2950–2952) fails those joins when that one emit returns.
  - So the next emit already sees the join failed: `holdsEvents` is false (TA:4245–4248), and its event for that session is dropped and counted.
- **Out-of-phase, not merging.** `sendEvent` (TA:2926) takes the same chain, from actor code outside any turn, with the same `defer`.
- **Merging** (`.messagepack`, `eventsMerge`). Emits queue bodies (`queueForMergedSend`), and nothing is held at the emit. The commit then decides:
  - before planning, it leaves out of the flips each joiner that the plan's targeted events would take over the bound (`heldEventFrames` + `heldEventsWouldOverflow`, TA:4529–4535);
  - after the plan's enqueue, it holds the frames, collecting the overflowed sessions (TA:4415–4420), and fails them.

**B2, one transition per path.** `heldEventOverflows`, `failHeldEventOverflows` and the `defer` go (§4.1). Each path decides its overflow where its events are resolved:
- **In-phase, not merging: the phase answer.** Its prepass tracks each joiner's held count and bytes in `PhaseScratch`, seeded from the view. At each emit it decides hold, drop or overflow. On an overflow it marks the joiner failed in the scratch, so the answer's **later emits** see `holdsEvents` false and drop (today's per-emit `defer`), and **join selection** leaves the joiner out. It emits `.joinFailed(session, .eventOverflow, dropped:)`. That output's `flush` is the actor counterpart: it discards the held frames and fails the join, as `failInTurnJoin` does.
- **Out-of-phase, not merging: actor code, a local list.** This path runs on actor state (held events stay on the actor in B2, §4.1) outside any turn. `sendEventImmediately` collects the sessions its target resolution overflowed in a local array and, before it returns, calls `failInTurnJoin(sessionID:reason: .eventOverflow)` for each. That is the same point as today's `defer`: after the target resolution, before the next emit. No field survives the call. The `.immediateEvent(sessions)` query (§4.3) is made after that, with the sessions that took the frame.
- **Merging: the commit's answer.** Today's two steps keep their order inside the answer:
  - the joiners the plan's targeted events would overflow are left out of the flips;
  - after the plan, each overflowed joiner gets a `.joinFailed(session, .eventOverflow, dropped:)`. The answer enqueues the plan's frames (§4.2.2), and `.joinFailed` is emitted after them, so its `flush` runs after the answer has enqueued them, as today.

**The freeze before the backlog.** Main's full check order after the emits (TA:3077–3083):
1. `includeSync` (:3077), else `.notRequested`;
2. the writer finished (:3079), else `.skipped`;
3. the freeze (:3080–3082): "a frozen phase always leaves its sync to the resume, also while the writer still holds the settle's frames";
4. the writer's backlog (:3083).

Rev 13's decision 5 put the freeze's deferral after the backlog check. B2 **overrides rev 13** and keeps main's order: a frozen phase returns `.skipped` with `.syncDeferredByFreeze`, and counts no backlog skip.

Pinned (each pin is something a single answer can show; all its emits run inside one `stepAnswer`, and `flush` runs after it, TAc:116–121):
- **The scratch's decision order** (in-phase, not merging): two joiners A and B, and three emits to A and B, where the second takes A over the bound. In that answer:
  - the third emit's event for A is dropped, not held;
  - B's are held;
  - `plan.flips` holds B and not A;
  - the outputs contain one `.joinFailed(A, .eventOverflow, …)`.
- **The flush order, on its own:** a hand-built output list `[.eventHeld(B, …), .joinFailed(A, …), .flipped(B, …)]` flushed in one batch. A's held frames are discarded and counted, A's waiter resolves `.eventOverflow`, and B's held frames follow B's firstSync.
- **Exact drop accounting**, the same fixture with A holding `k` events before the phase: `eventsDroppedForJoiningSessions` rises by exactly `k + 2`, today's total:
  - `k + 1` at the overflow (TA:4264: held plus the overflowing frame);
  - 1 for the third emit, dropped after the fail;
  - 0 more from `failInTurnJoin`'s discard, since the overflow emptied the held list.

  The test runs on main first, and its expected total is the number main gives.
- **The out-of-phase path:** the same three emits as three `sendEvent` calls. The join fails between the second and the third call (A's waiter has resolved when the second returns), with the same `k + 2`.
- **The merged path:** a joiner the plan's targeted events would overflow is not flipped and is failed after the plan's frames were enqueued, with today's drop count.
- **A frozen phase with a busy writer:** `.skipped`, the deferral output, and `syncSkips.outboundBacklog` unchanged.

### 4.3 Bridges (B2: deferred to #954, kept as its design input)

Rev 13 §3.2's two bridge lists hold, minus the legacy cycle:
- **Outputs, machine to actor:** `.flipped(session, attempt)`, `.drainsStarted(sessions)`, `.initialSyncCommitted(session)`, `.initialSyncFollowUp`, `.eventHeld`, `.joiningEventsDropped`, `.joinFailed(session, .eventOverflow, dropped:)`, `.ceilingDropped`, `.syncDeferredByFreeze`, `.lagClose(session, generation, code, closeGrace)`, plus `.lagViewNeeded` (§4.5). Emission and flush order as rev 13's decision 5. No output's `flush` calls the keeper (§4.2.1).
- **Queries, actor to machine,** each at today's call site in the same segment: `.sessionEnded(session)` (disconnect, TA:1356, before any await), `.ticketRenewed(session)` (rebind, TA:1691), `.playerCleared(player, outsideTurn:)` (disconnect after `keeper.leave`, TA:1401–1403), `.supersede(…)` (nested, below), `.teardown` (TA:1730), `.ack(session, seq)` (`onSyncAck`, TA:3508), `.mergedEvent(…)` (`sendEvent` out of phase, TA:2926), `.immediateEvent(sessions)` (rev 13's out-of-phase immediate send), and the setters `.setLagPolicy`, `.setLagTimerInterval`, `.setSyncStreamDetail` (§4.1). An answer that carries keeper work back (drafts, a failure) hands it to the actor code that made the query (§4.2.1).

**The supersede** (MF-B, MF-1, MF-2, MF-3). `supersedeSessions(of:keeping:clears:)` (TA:2037) has three callers at 3c728337, all through `applySessionPerPlayerPolicy` (TA:1662):

| Caller | TA | Core state | The machine part | The clear draft | A refusal |
|---|---|---|---|---|---|
| the in-step join: `admitJoiningSessionInStep` (LKT:43) → `admitJoiningSessionIsolated` (TA:2088) → `admitJoining` (TA:1829) | :1837 | inside the keeper's step (P10: `keeperStepping=true`) | `nestedQuery(.supersede(…))`, with §4.2's guard | into the in-step join's sink, as today | possible: propagated, `.notAdmitted` (§4.2) |
| the public `registerSession` → `_registerSessionImpl` | :1693 | outside any step: an adapter entry, in the membership queue | a plain `query(.supersede(…))` | submitted through `keeperCall` after the loop, before `registerPlayer` (TA:1694) | can't happen outside a step; handled and asserted unreachable (§4.2) |
| `performJoinQueued`'s fallback `admitJoining` | :2405 | outside any step: actor code after the keeper's join returned | a plain `query(.supersede(…))` | submitted through `keeperCall` after the loop, before `admitJoining`'s `registerPlayer` (TA:1838) | as the row above |

`_registerSessionImpl` serves both the public `registerSession` and the library's `performJoinQueued` after its admission. Both reach it outside any step, so the second row covers both. The clear's submit keeps today's point on the outside routes: `recordSyncStreamClear(_, into: nil)` submits it inside the supersede, after the loop (TA:2068, :4170–4179), and the replacement becomes a member only after the supersede returns. So in the recorded stream the clear precedes the new session's firstSync entries. §4.2.1's rows pin that order.

Its writes at 3c728337 (TA:2037–2070), by owner in B2:

| Write | TA | Owner in B2 |
|---|---|---|
| the queued targeted events counted with the held ones (`failInTurnJoin` → `discardHeldEvents(includingQueued: true)` reads `pendingEventManager`) | :2046, :1939, :4311 | **actor**, reading the machine per pass (below) |
| `failInTurnJoin`: held events, deferred inbound, `joiningSessions`, the waiter | :2046 | actor |
| `inboundAfterFlip` drain, `inboundDroppedForJoiningSessions` | :2047–2049 | actor |
| membership invalidate and unregister, `sessionTickets.end` | :2050–2052 | actor (B3) |
| `syncLag.removeValue` | :2053 | **machine** |
| `connectionGenerations`, `endedSessions`, `memberJoinAttempts`, `supersededSessionCount` | :2054–2057 | actor |
| the close behind queued frames | :2064 | actor (the writer) |
| `syncEngine.clearCacheForDisconnectedPlayer` | :2066 | **machine** |
| `perPlayerTables?.clear` | :2067 | tools (passed in the query) |
| `recordSyncStreamClear`: the stream sets, the clear draft | :2068, :4170–4180 | **machine** (sets, draft) + actor (the sink or the submit) |
| `initialSyncingPlayers` | :2069 | actor |

**The machine's writes are one query**, `.supersede(player, superseded, recordsSyncStream, tools)`, made once, after the guard at TA:2039 and before the loop: nested on the first row's route, plain on the others. Its answer:
- removes each superseded session's `syncLag`;
- clears the engine's cache and the per-player tables;
- updates the stream sets;
- returns the clear draft.

**The queued-event count stays in the loop** (MF-3). Each pass of today's loop calls `invalidateMembership` (MembershipCoordinator.swift:153–157), which bumps the player's membership version. So in pass 2, a `.player` or `.players` event stamped before pass 1 is already stale (`PendingEventManager.swift:143–160`) and isn't counted for the second session, while a `.session` event still is. A count made before the loop would count that `.player` event once per session. So B2 keeps the count where it is:
- `discardHeldEvents(of:includingQueued:)` (TA:4311) reads it in each pass, before that session's invalidation, as `core.read { $0.pendingEventManager.pendingTargetedEventBodies(…) }`, with the actor's membership coordinator passed in for the stamp checks;
- the read is between steps of the adapter's core on every route: on the nested route the keeper's core is stepping, not the adapter's;
- it calls no keeper (§4.2.1's rule for `read`).

The rest of the loop runs as today, so each pass sees the version bumps of the passes before it. Moving the query's writes before the loop changes no observable order:
- the machine's state and the actor's are disjoint (§4.1);
- no actor write in the loop reads `syncLag`, the engine's cache, the tables or the stream sets, and the query doesn't touch `pendingEventManager`, which the loop's count reads;
- nothing between them leaves the segment.

**A refusal stops before any write** (MF-1). The query is the supersede's first act after the guard. A refused nested query returns `.refused(failure)` before the loop, so no session is failed, unregistered or closed, and the refusal propagates up the chain to `.notAdmitted` (§4.2).

Rejected: one query per machine write, at its current line. That means four nested queries in one step for one supersede, each with the guard, for no ordering benefit. The count, the one read whose answer depends on the loop's order, is a `read`, not a query.

**Tests.**
- **Every write:** B2's supersede test populates every row (a held event, a queued targeted event, a deferred inbound frame, a lag session, a generation, an ended-session mark, a join attempt, an initial-sync mark) and checks each one's value after the supersede. P10's fixture populated only `perPlayerTables`; the table above is from reading TA:2037–2070.
- **The count:** two old sessions s1 and s2 of player P, both in-turn joins (the queued count applies only to those, TA:4311–4320), on a merging land. Queued before the supersede: one `.player(P)` event, one `.session(s1)` and one `.session(s2)`. A third join of P supersedes both. Today's total is 3:
  - s1's pass: the `.player` event and s1's;
  - s2's pass: s2's only, since the `.player` event's stamp went stale at s1's invalidation.

  The test pins `eventsDroppedForJoiningSessions` +3 (+ the held events, none here), and the mutant that counts before the loop gives 4. The test runs on main first.
- **Each caller's route:** the three rows above, each with a recording keeper, assert where the clear lands (the sink, or a submit before the replacement's registration) and the recorded order.

The disconnect's clear (`.playerCleared(outsideTurn: true)`) is a query from actor code outside any step. The other queries in the list above are also made from actor code outside any adapter step.

### 4.4 The settle, the initial sync and `syncNow` (B2: deferred to #954, kept as its design input)

- **The settle** (decision N2): `runSettlePhaseInTurnIsolated` (TA:6591) calls `nestedQuery(.settleCommit(read, settle, view, tools))`, the same nested shape and guard as §4.2. The empty-land copy and the generation fence (`InTurnSettle.generation`) move into the answer in today's order. `debugFreezeKeepsEventsUnsent` (TA:6643–6645) isn't read in the settle's phase today: it is read at the publish (TA:6555) and at the release (TA:6665), after suspensions, so whichever runs sees the events still queued. B2 keeps both reads where they are, fresh, each as `core.read { $0.pendingEventManager.hasAnyEvents } && !hasPeriodicSync`; no value captured by the settle stands in for them. The freeze's control (count, generation, `deferredSyncNow`, the resumes) stays on the actor until B5; `.syncDeferredByFreeze` is its only bridge from the commit. Rev 13's decision 2 is superseded.
- **The standalone initial sync** (`_syncStateForNewPlayer`, TA:5425) keeps rev 13's `.initialSyncCommit` query, called from actor code outside any step after its awaits and the actor's re-checks (the ticket and membership, TA:5448–5459; the closed gate, TA:5462–5470). The behind-commit check (TA:5480–5490) moves into the answer, which reads `syncPhaseCommits` there. The answer returns the drafts and any failure to the actor (§4.2.1). Its behind-commit follow-up is §4.5's repair.
- **`syncNow`** (TA+Sync.swift:6 → TA:3320) and `syncNowReportingOutcome` stay as they are: they request a keeper sync-only turn and await it (`keeper.syncTurnNow`), and that turn's phase is §4.2's query. No machine input. (`syncBroadcastOnly` has no public entry left; its witness goes with K2-3's step 5, P6.)

### 4.5 Follow-ups and the lag timer: one external act per request, fenced at the act (decisions N7, N8; B2: deferred to #954, kept as its design input)

Today both are adapter `Task`s (P5): `startBackgroundSync` (TA:3326) for the repair and the lag sync, and a looping `Task` with `safeTaskSleep` for the lag timer (TA:3527–3537). On the core, every act on the keeper after an await is its own request, filed by a step that re-validated what the act depends on, and its completion comes back as an input (Elm's `Cmd`/`Msg`, gen_server). A worker never does two acts with an await between them.

**The fence is at the act, not at the filing** (N8, MF-E). Ending a key abandons its requests, but a core worker's cancellation is cooperative (TAc:1103–1110): the worker still runs to its act. P10 ran that:
- **Unfenced.** A request filed under generation 1, then the key restarted (generation 2) while its worker was held before its act: the worker still called the keeper (`keeper=[1]`), with `Task.isCancelled` true at the act.
- **Fenced.** Same sequence; the act was refused (`keeper=[]`, `staleActsRefused=1`).
- **Fenced, current generation.** The act went through, and its completion stepped.

So a filing step's check doesn't stop a stale act. Today's lag sync checks its epoch on the actor, then makes the call with no actor work in between (TA:3704–3706). That call is an `await` hop into the keeper (`await keeper.syncTurnNow(via:…)`), not a synchronous call in the same segment. B2 makes it synchronous, which is stronger, through **`act(_:ifCurrent:)`** (MF-4). Every request's `perform` is `@concurrent nonisolated` (TAc:32) and calls `await adapter.act(kind, ifCurrent: generation)`, one hop onto the adapter's actor, on the executor it shares with the keeper. The request carries the generation it was filed under. `act` then runs, in order:
1. **The test hold, first.** In debug builds, the hold point the act's kind names (`.failedPlanFollowUp` for the repair's hold, `.syncLagTimerSync` for the lag's hold, and a new `.adapterActBeforeFence` for the ticket and sync acts) is awaited here, before anything is checked. A hold can suspend, so a check made before it wouldn't cover what comes after. Nothing below suspends.
2. **The generation, between steps.** `core.generation(of: key)`, the `package` read that B1 adds (§3). It reads the key's current generation from the core's runtime (as `Turn.generation(of:)` does in a step, Turn.swift:143) without a borrow. It is nil when the key isn't live. `act` runs as its own actor job, so the adapter's core is between steps there; the read stops the process if it isn't, as `read` does. If the generation is not the request's, `act` counts `staleActsRefused` +1, calls nothing, and returns `.refusedStale`.
3. **The act, synchronous, in the same segment.**
   - A hold kind has nothing more to do (the hold was step 1).
   - A ticket or sync kind calls the keeper through `keeperCall { $0.syncTurnTicket(via: self) }` or `keeperCall { $0.syncTurnNow(via: self, reason:, ticket:) }`. `keeperCall` is TA's one `keeper.assumeIsolated` (§2); on the core path the keeper method forwards through `forwardSync` (LK:4917, :4937). No `core.read` borrow is open at the call: step 2 took none, and `act` reads nothing else from the machine.
   - The keeper's sync-only turn calls back into the adapter's phase (§4.2), a nested query on an idle adapter core, which the guard allows.
4. **The result** goes back as `perform`'s input: `.acted(chain, kind, generation, outcome)`.

This applies to all six acts: the repair's ticket, hold and sync, and the lag's ticket, hold and sync. Every hold goes through `act`, with no keeper call and the fence after the hold (S-c: rev 14.2 had `.repairHold`'s `perform` as "the hold only", which this replaces). This is #954's D20.

**Retirement: once per chain, at its terminal input** (MF-E, MF-5). `handleAbandoned` steps when a request closes, while its worker may still be held or have a keeper call in flight. P10: `workerEndsAtAbandon=0`, and the worker's end arrived afterwards as a late result. The core delivers a late result only when `perform` returned an input: `handleLateResult` runs `if let input { core.stepStale(input) }` (TAc:452–456, `stepStale` at TC:676–682). So:
- **Every `perform` returns a non-nil input on every path.** `act` always returns an outcome (`.ticket(t)`, `.held`, `.synced(result)`, `.refusedStale`), and a cancelled worker still runs `act`, whose fence refuses. So `perform` returns `.acted(…)` in every case, with no `nil` and no early return. A test pins it: a worker cancelled at each of the three points (before the hop, at the hold, after the fence) produces a late result.
- **A chain is counted when its first request is filed, and only if the filing succeeded.** `turn.request(_:for:)` returns nil when the key isn't live (Turn.swift:160–167); then nothing is counted. On success the step records the chain, `openLagChains[chain] = generation` or `openRepairChains.insert(chain)`. The machine's `lagSyncsInFlight[generation]` is the count of `openLagChains` under that generation.
- **A chain is retired at its terminal input, exactly once.** The terminal input is the one whose step files no successor:
  - the last act's completion;
  - a nil ticket after the hold;
  - a `.refusedStale` outcome;
  - a completion for a generation that is no longer current (stepped by `handle`, the chain then ends);
  - a late completion of an abandoned request (stepped by `handleLateResult`);
  - a successor's filing that returned nil (the key ended in between).

  Retiring is `openLagChains.removeValue(forKey: chain)` (or the repair's `remove`), so a second terminal input for the same chain, which shouldn't happen, changes nothing. `lagSyncRequestedGeneration` is cleared in the same step if it still names the chain's generation.
- **Never in `handleAbandoned`.** It keeps today's meaning: the count drops when the callback returns (TA:3693–3696's `defer`), which `TransportAdapterSyncLagTests.swift:484` waits for.
- **The repair is counted too** (MF-5 (c)). `openRepairChains` holds each repair from its ticket's filing to its terminal input, by the same rule. Ending its `.followUp(n)` key at teardown abandons the request. The worker, held at `.failedPlanFollowUp` or in its keeper call, still returns, and its late result retires the chain. So `.backgroundIdle` (§4.6) is released only after that, never at the key's end.

**Which key ends when** (MF-5 (d)). B2 has no `endAll`. `.land` is started by B2's first query and stays live through B2. B5 ends it (§3), and nothing in B2 is filed under it. B2's keys end explicitly:
- `.followUp(n)`: at the repair's terminal step, or at teardown (the `.teardown` query, TA:1730, ends every live `.followUp(n)`);
- `.lagTimer`: at the explicit stop (`stopSyncLagTimer`, below).

So "land end" in §4.5's table means teardown's explicit ends, not an `endAll`.

**The repair** (`startDelayedFollowUpSync`, TA:3387–3396: ticket, sleep 100 ms, hold `.failedPlanFollowUp`, then `syncTurnNow(.behindCommitRepair, ticket:)` if the ticket isn't nil):
1. The answer's `.initialSyncFollowUp` starts key `.followUp(n)` and files `.repairTicket` under it (`turn.request(_:for:)`). `perform`: `act(.ticket, ifCurrent:)`.
2. Its completion's step arms `turn.timer(at: turn.now + syncFailedPlanFollowUpDelay, for: .followUp(n), .repairDelayed(ticket))`, **with a nil ticket too**: today a nil ticket still sleeps and holds, then returns (TA:3392–3394), so B2 keeps that, and no hold test changes. The ticket is taken before the delay, as today (TA:3389–3391, N4).
3. The timer's step files `.repairHold(ticket)`. `perform`: `act(.hold(.failedPlanFollowUp), ifCurrent:)`, the hold then the fence, with no keeper call.
4. Its completion's step ends the key on a nil ticket. Otherwise it files `.repairSync(ticket)`; `perform`: `act(.sync(ticket), ifCurrent:)`. That request's completion ends the key.

Each of the four steps retires the chain if it is terminal (above). The timer of step 2 is on the test clock; ending the key cancels it (no worker), and the chain retires in that step.

**The lag timer** (TA:3518–3537, 3644–3684). The `.lagTimer` key's generation is today's `syncLagTimerEpoch`:
- **Start** (`startSyncLagTimerIfNeeded`): a commit that starts tracking with no timer armed, and the policy's decisions on, starts `.lagTimer` (a new generation, as today's `epoch += 1`). It stores `lagTimerIntervalAtStart`, the interval read now, as TA:3527 does, and arms `turn.timer(at: turn.now + lagTimerIntervalAtStart, for: .lagTimer, .lagWake)`.
- **A wake** emits `.lagViewNeeded`. The actor's `flush` builds the view (`endedSessions`, the writer's `isFinished`) and calls `query(.lagTick(view))`. A query from `flush` between steps is allowed (TAc:105–115) and answers in place. The answer decides closes (`.lagClose`, carrying the policy's `closeGrace`, which the close's `Task` reads today at TA:3917) and whether to sync. Then it re-arms with `lagTimerIntervalAtStart`, unless `syncLag` is empty or the writer finished. The query from `flush` is one per wake, and its answer emits no `.lagViewNeeded`, so it can't loop (#1086's E2).
- **The natural stop** (TA:3655–3658: `syncLag` empty or the writer finished) arms no timer and leaves the key live, as today it clears `syncLagTimer` and leaves the epoch. A lag sync in flight stays current. The next start begins a new generation and snapshots the interval again.
- **The explicit stop** (`stopSyncLagTimer`, TA:3644–3648, called at teardown, LKT:143) is a setter query, `.stopLagTimer`, that ends the key, as today's epoch bump does. Every request in flight under it is abandoned: its worker's act is refused by the fence, and its late completion retires it.
- **The manual pass** (`syncLagTimerPassForTesting()`, MF-6 (a)) is a query, `.lagPassForTesting(view)`. Today a pass after the stop runs under the bumped epoch and requests (`TransportAdapterSyncLagTests.swift:506–508` expects `before + 2`). So the pass's answer, when `.lagTimer` isn't live, starts it first: a new generation, with the interval snapshotted, and **no timer armed**. It then runs `.lagTick`'s decisions with `rearm: false`. On a live key it runs the decisions under the current generation, also without arming. It returns what today's pass returns (TA:3654–3658, :3685): false when `syncLag` is empty or the writer finished, else true, whether or not it filed a request. So on a `.off` adapter, whose timer never starts (TA:3528), the pass still returns true (`TransportAdapterSyncLagTests.swift:323`). `syncLagTimerRunningForTesting` keeps today's meaning, "a timer is armed" (today `syncLagTimer != nil`, TA:3641), not "the key is live", so a manual pass leaves it false (:290, :295). Without the restart, `turn.request(…, for: .lagTimer)` would return nil (Turn.swift:160–167): the test's `newGate.waitForArrivals(1)` would hang and its request count would stay at `before + 1`.

**The lag sync** (`runSyncLagTimerSync`, TA:3692–3707: epoch check, ticket, hold, epoch check, then `syncTurnNow` if the ticket isn't nil):
1. `.lagTick`'s answer files `.lagTicket` under `.lagTimer` (`perform`: `act(.ticket, ifCurrent: generation)`) when three things hold: it wants a sync, the land has no periodic sync, and `lagSyncRequestedGeneration != generation`. It sets that field and, if the filing returned an ID, records the chain in `openLagChains` (§4.5's retirement rule). Today's first fence, "a stale callback takes no ticket, so it can't bind a requester on a keeper never attached", is the act's fence. P10's unfenced case is exactly that binding.
2. Its completion's step (the key still at that generation; else the chain ends there and retires) files `.lagHold(ticket)` **with a nil ticket too**: today a nil ticket still holds (TA:3702–3705). `perform`: the hold `.syncLagTimerSync`, through `act(.hold, ifCurrent:)`.
3. Its completion's step is today's second fence ("the timer restarted meanwhile"), in the step and again at the act. A nil ticket ends here. Otherwise it files `.lagSync(ticket)`; `perform`: `act(.sync(ticket), ifCurrent:)`.
4. The chain's terminal input, whichever it is (§4.5's list, the late completion included), retires it once: it removes the chain from `openLagChains`, which lowers `lagSyncsInFlight[generation]`, and clears `lagSyncRequestedGeneration` if it still names this generation.

"One in flight per generation, another after it retires" is today's rule: `syncLagTimerSyncRequestedEpoch` is set at the request and cleared when the callback ends (TA:3693–3696), and a pass of a newer epoch requests even while an older one runs. B2 keeps it, with the field above and the retirement rule.

| Today | B2 | D7 scheduling | Exits (D1) |
|---|---|---|---|
| Behind-commit repair | three requests and a timer on `.followUp(n)` | `turn.timer(at: now + 100 ms, …)`, today's delay | nil ticket: delay and hold, then the key ends, no turn; teardown: the `.teardown` query ends the key, the fence refuses the act, and the late completion retires the chain; a stale ticket is the keeper's to refuse |
| Lag timer | a timer on `.lagTimer`, re-armed per wake with the start's interval | `turn.timer(at: now + interval, …)` | natural stop: no re-arm, key stays; explicit stop (also at teardown): `.stopLagTimer` ends the key; manual pass: restarts an ended key, arms nothing |
| Lag sync | three requests under `.lagTimer`, one act each, each fenced | `turn.request(_:for:)`, filed in the step | a new generation or the explicit stop: abandoned, act refused, retired at the late completion; nil ticket: hold, then no turn |

Tests for the fence, for both acts that call the keeper (ticket and sync), on the test clock with the hold at `.adapterActBeforeFence`, which is before the fence:
- a restart between filing and acting: the act is refused, `staleActsRefused` +1, and the keeper saw no call;
- a teardown (the explicit stop) between filing and acting: the same;
- the current generation: the act goes through.

The retirement tests:
- a restart while a lag sync's worker is held: `lagSyncsInFlight[old]` stays 1 until the worker's late completion, then 0;
- the same for a repair held at `.failedPlanFollowUp` across teardown: `.backgroundIdle` isn't released until its late completion;
- a request whose `perform` was cancelled at each point (above) still retires.

The mutants:
- retiring in `handleAbandoned` fails the first two;
- a `perform` that returns nil when cancelled fails the third (its chain never retires, and the bounded wait times out);
- counting a chain whose filing returned nil leaves a count that never drops, and fails the manual-pass test after a stop.

`TransportAdapterSyncLagTests`' cases change as §4.7 lists.

### 4.6 Holds and test waits (B2: deferred to #954, kept as its design input)

Rev 13 §3.2's hold list, minus the legacy driver's: `failedPlanFollowUp` and `syncLagTimerSync` run inside `act`, before its fence (§4.5); `syncLagClose` and `syncLagClosed` stay on the close `Task` (TA:3920–3924); `initialSync` and `initialSyncAfterRead` stay on the actor's path. B2 adds `.adapterActBeforeFence`, for the fence tests. A timer test steps the test clock (the adapter's `init` clock, §3) and waits for the timer step's apply milestone.

**The quiescence wait.** `waitForQuiescence([.followUps, .requests, .timers])` would count the lag timer, which re-arms while any session is tracked, so on a tracked land it never returns. Today's wait (`waitForSyncQuiescenceForTesting`, `TransportAdapter+Outbound.swift:215–232`, and `waitForBackgroundSyncsForTesting`, TA:3342) waits for `backgroundSyncTasks`, never for the timer. B2's wait is a barrier wait on the adapter's core (#953's pattern), `.backgroundIdle`. It is released by the first step that leaves `openRepairChains` and `openLagChains` both empty, retired as §4.5 says. Key liveness plays no part, so a key ended at teardown while its worker still runs doesn't release it (MF-5 (c)). `waitForBackgroundSyncsForTesting()` (TA:3342) keeps its name, signature and meaning: it loops until cancelled, waiting on `.backgroundIdle` and then on the keeper's requested sync work, as today. So its callers (`TransportAdapterRequestedSyncTurnTests.swift:222`, :266, `TransportAdapterTargetedEventOnceTests.swift:245`, and the NIO differential runner's `DiffRunner.swift:440`, :664) don't change. Its barrier wait is the `.cancelsCall` kind, so a `withinHangBound` around it is withdrawn on cancel. The per-generation milestone (`waitForSyncLagTimerSyncsForTesting(epoch:)`, TA:3730) becomes the key `.lagSyncRetired(generation)`, released when that generation's count reaches zero. Both are test waits in the machine's barrier, `.cancelsCall`.

**The bound must cancel, then await** (MF-E, MF-6 (b)). Today's helper `completes(by:)` (`TransportAdapter+Outbound.swift:237–250`) resumes `false` at its deadline but leaves the operation's `Task` running. A `.cancelsCall` barrier wait inside it is never withdrawn, stays parked, and is counted by `waiterCount`. Cancelling alone isn't enough, because the withdrawal is asynchronous: `onCancel` sets a flag and starts `Task { await self.callerCancelled(id) }` (TAc:99–102). B2 adds a second helper for the core's barrier waits, `completesCancelling(by:)`:
- at the deadline, it cancels the operation's `Task` and then **awaits** `task.value` before returning `false`;
- the barrier wait throws its `CancellationError` only after `callerCancelled` removed its entry (`removeBarrier`, TAc:302–325), so when the task's value arrives the waiter is gone;
- a `.cancelsCall` wait always ends on cancel, so the await is bounded.

The keeper's requested-turn wait isn't a barrier wait, so it keeps today's `completes(by:)` (TA:3348–3349), which leaves a hung operation running instead of blocking.

The test: a wait that times out, then `waiterCount(on: .backgroundIdle) == 0` right after the helper returns. `waiterCount(on:)` is on `Turn` (Barrier.swift:253), a step's view, so the test reads it through a test query, `.waiterCountForTesting(.backgroundIdle)`, whose answer returns `turn.waiterCount(on:)` (MF-6 (c)). The test also reads a flag the operation sets when it returns, right after the helper returns: true by construction with the helper above. The mutant that cancels without awaiting leaves both checks to a race with the `callerCancelled` hop, which no hold point in SwiftStateTurns can force. So that mutant can't be made to fail reliably; the review checks it in the helper's code, and the PR says so.

### 4.7 The tests B2 changes, and the ones it doesn't (MF-6) (B2: deferred to #954, kept as its design input)

Rev 14.2 called several tests unchanged without checking their bodies. Every test that touches B2's changes was read at 3c728337 against them:
- the clock passed at `init`;
- the lag timer as a key, with the stop ending it;
- the chains in place of `Task`s;
- the holds inside `act`;
- the overflow transitions;
- the setters as queries;
- the supersede's query.

Assumptions under the verdicts: `init`'s `clock:` defaults to `SystemTurnClock` (§3), and the test API B2 keeps has the same signatures:
- `waitForSyncQuiescenceForTesting() -> Bool`, `waitForBackgroundSyncsForTesting()` and `syncLagTimerPassForTesting() -> Bool`;
- `setSyncLagTimerIntervalForTesting(_:)` and `syncLagTimerSyncRequests`;
- the hold points `.failedPlanFollowUp` and `.syncLagTimerSync`.

**Bodies that change** (B2's PR lists each, with its diff):

| Test | Line | Edit |
|---|---|---|
| `TransportAdapterSyncLagTests` fixture (`makeFixture`) | :192, :217 | the manual clock is created before the init and passed as `clock:`; :217's `setSyncLagClockForTesting` goes. `SyncLagManualClock` (:68) conforms to `TurnClock` as `CoreDiffClock` does (`KeeperCoreDifferentialTests.swift:95–131`: `now` moves only by `advance`, a sleep returns when `now` reaches its instant). :218's interval stays: it runs before the join that starts the timer |
| `lagTimerMarkIsKeyedByEpoch` | :501 | `syncLagTimerEpochForTesting` is the key's generation, nil while the key is ended, so `let oldEpoch = try #require(await f.adapter.syncLagTimerEpochForTesting)`. Its :506–509 run unchanged under the manual pass's restart (§4.5): the pass after the stop starts a new generation and requests, the second pass doesn't, and the old chain's act is refused after `oldGate.open()`, so the keeper's count at :529 is +1 as today |
| `PPRowsRun.init` (`PerPlayerSyncTablesRowsTests.swift`) | :98, :112 | the clock passed at init; :112 goes |
| `PPScenarioRun.init` (`PerPlayerSyncTablesScenarioTests.swift`) | :178, :193 | the same |
| `RowAddressingRun.make` / `mergedResync` (`RowAddressingAdapterTests.swift`) | :173, :714–716 | `make` takes `clock:`; :716 goes |
| `SyncLagCloseDecidedLogTests.makeFixture` | :101, :117 | the clock passed at init; :117 goes |
| `recordSyncLagCase` (`SyncLagReplayTests.swift`) | :69, :75 | the same |
| `SyncStreamFixture.make` / `resyncSeedIsRejoin` (`SyncStreamProducerTests.swift`) | :57, :71, :89, :96, :238–239 | `make` takes `clock:`; :239 goes |
| `VerifierFixture.make` / `resyncReplays` (`SyncOutputVerifierTests.swift`) | :661–662 | `make` takes `clock:`; :662 goes |

**The repair on a manual clock** (an open check, P13). The fixtures above that adopt the manual clock also put the repair's 100 ms delay on it: today it is real time (`safeTaskSleep`), and in B2 it is a core timer on the injected clock (§4.5). A repair filed in those fixtures then waits for an `advance`. `PPScenarioRun` holds its repairs at `.failedPlanFollowUp` and opens them in `finish()` (:196, :199), and its cases advance by 1.5 s and 0.6 s (:442, :445). So where the repair now runs relative to the reads they compare may move. B2's first commit runs each of these fixtures' suites on the new clock before anything else in B2. Wherever a repair is pending at a wait, the fixture advances by `syncFailedPlanFollowUpDelay` at the point where today's 100 ms passed, and the PR names each such advance. The frames compared must stay byte-equal to main's.

**Bodies that stay, read:**
- **Fixture only** (the edit above), no use of what B2 changes. Their holds are `.syncLagClose` and `.syncLagClosed`, which stay on the close `Task`:
  - :246, :260, :331, :352, :408, :423, :532, :554, :572, :606;
  - :678, :708, :725, :739, :776, :829, :839.
- **Through the manual pass or the timer, with the key live:** `timerClosesUnresponsive` :370, `inboundClosedAtDecision` :650, `timerRequestsSync` :384 (pass, quiescence, request count) and `disconnectDuringTimerSync` :464. A disconnect doesn't end the key, so the held sync still runs after `gate.open()`.
- **`lagOffMakesNoDecision`** :287, under the pass's return and the running flag above.
- **Supersedes that don't assert the clear's order:**
  - `secondSessionSupersedesForLag` :441 and `supersedeRemovesLagState` :809;
  - `secondSessionPin` (`PerPlayerSyncTablesScenarioTests.swift:536`, frame counts only);
  - `SupersedeCloseOrderTests` (:98, :260, :309, :382: the writer and transport closes against frames, with no recorder; the close is still queued inside the loop);
  - `TransportAdapterRegisterSessionTests` :155, :212, :516;
  - `TransportAdapterDisconnectOwnershipTests.swift:111`. There the second session registers after the first one's disconnect emptied the membership, so it supersedes nothing; rev 14.2 named it wrongly as a supersede case.
- **Supersedes that do assert the clear's order:**
  - `supersedeRecordsClear` (`SyncStreamProducerTests.swift:202`, `[.seed, .clear, .seed]`);
  - `leaveRecordReplays` (`SyncStreamLeaveReplayTests.swift:298`: `["seed","clear","seed-rejoin"]`, sorted stream indices, `reentryViolations == 0`);
  - `supersedingJoinWithOnJoinRecordsItsClear` :274.

  They stay because the outside routes submit the draft at today's point (§4.3), through `keeperCall`, before `registerSession` returns. The plain query runs on the adapter's core and never enters the keeper.
- **`inStepAdmissionReturnsTheClear`** (`SyncStreamLeaveReplayTests.swift:222`): its helper calls `admitJoiningSessionInStep` synchronously (:212–214). The nested query is synchronous, so the helper compiles and the sink's draft count is the same.
- **The held-event overflow:**
  - `overflowFailsTheJoin` (`TransportAdapterJoinHeldEventsTests.swift:332`: after one `stepTickOnce`, the join failed, never flipped, and 3 events dropped);
  - `overflowIsMappedAndCleanedUp` (`LandRouterJoinEventOverflowTests.swift:30`).

  Neither asserts when the join fails relative to a later emit. Both need the failure decided before the same turn's flip is planned, which §4.2.3's scratch gives on the in-phase path.
- **`ClosedGatePendingFailureTests`:**
  - its out-of-phase event cases (`sendEventNotesItsFailure` :230, `tickAfterTheNoteSkipsTheHandler` :257, `syncOnlyTurnAfterTheNoteRunsNoPhase` :277) hold at `.failureSubmit` and send to `.all` with no joiner, so nothing is held;
  - the file has **no firstSync case** at 3c728337, which rev 14.2's row claimed, so §4.2.1's witness for the firstSync failure is a new B2 test.
- **Other tests:**
  - `joinAfterResponseBeforeRouterFlip` (`HandshakeFrameLimitTests.swift:703`): its hold is the router's `.flipWaitResumed`, and a successful join's response and flip don't move;
  - `holdFailedPlanFollowUps` (`SyncOutputVerifierTests.swift:293–297`) installs the hold and never waits on it;
  - `cycleCommitsDuringFirstSyncRead` (`InitialSyncBehindCommitTests.swift:93`) runs on the default system clock, so its repair fires in real time as today;
  - the quiescence waits at `JoinPendingInboundTests.swift:811`, :828 and `TransportAdapterSyncDirtyWindowTests.swift:266`;
  - the callers of `waitForBackgroundSyncsForTesting` (§4.6).

No test reads `heldEventOverflows` (private, TA:690), `backgroundSyncTasks` or `syncLagTimerSyncsInFlight`. `setSyncLagTimerIntervalForTesting` is always called before the join that starts the timer, so the snapshot at the start sees it.

## 5. Decisions

Under review with the seam (rev 16): N1, N5, N6 and N9 (§4.2). Deferred to #954 with B2, kept as its design input: N2 (§4.4), N3 (§4.1), N4, N7 and N8 (§4.5). §4.2 names the settle as a nested site; that holds if #954's B2 keeps N2.

**N1: the commit query runs nested in the keeper's step, with its precondition guarded.** §4.2. P3 verified the idle branch (no trap, the flush before the return, the request and timer), and P10 the core states at each route. The precondition, that the adapter core is neither in a segment nor stepping at the query, is checked by `nestedQuery`'s guard at all three nested sites. A violation goes through the keeper's reentry sentinel, so `callOut` ends the land in that turn and the refused query doesn't run. It is tested on its violating branch. *Recommended.* The alternative (a deferred apply) loses the in-turn reads.

**N2: the settle's commit is a nested query too.** §4.4. *Recommended.* Keeping it actor code until B5 would leave the commit's state written from two places in B2.

**N3 (revised): configuration that changes after `init` is machine state with setter queries; only what is fixed goes in `Behavior`.** §4.1. Rev 14's "fixed configuration in `Behavior`" was wrong: `TurnCore.behavior` is a `let`, and `LandManager` sets the lag policy after the adapter's `init` (`LandManager.swift:654–656`). *Recommended:* setter queries, so `LandManager`'s order doesn't change. The alternative, passing the policy to `init` and reordering `LandManager`, moves a call site outside B2's files. Tools stay in the query value: `perPlayerTables` and the broadcast tables are non-`Sendable` classes.

**N4: the repair keeps "ticket before delay".** §4.5. *Recommended:* the ticket's request completes before the timer is armed, so a repair armed under an older binding still retires without a turn, as the comment at TA:3389 requires.

**N5: the flip is marked in the answer, before the enqueue, as a named exception to the turn rules.** §4.2.2. *Recommended:* today's order with the attempt's own object, recorded in `docs/turns/README.md` with its witness; the rest of the flip stays a `flush` output. The alternative, an ordered publication output, is stated there.

**N6: no keeper call from an answer or a `flush`; per route, where keeper work goes.** §4.2.1. *Recommended:* on the nested routes, keeper work goes back in the return value the keeper reads in its turn (the output, the sink); on outside routes, actor code submits right after the query returns. P10 showed why the route matters: code after a nested query still runs inside the keeper's step. The witness sits at the adapter's call site (`keeperCall`, `awaitKeeper`), where the caller is known, and counts a keeper call made while the adapter core steps, is in a segment or holds a read borrow (§4.2.1; rev 15 moved it from the keeper's entries).

**N7: one external act per request.** §4.5. *Recommended:* ticket, hold and turn are separate requests, each filed by a step that re-validated the key's generation.

**N8: each act re-checks its key's generation at the act; in-flight counts retire at the worker's end.** §4.5. *Recommended:* the `perform` makes its keeper call through an actor method that reads the generation and calls in one segment, as today's TA:3704–3706. P10: without it a stale act reached the keeper; with it, refused. The count drops at the completion or the late completion, never in `handleAbandoned`.

**N9: one route for a held event's overflow; the freeze before the backlog.** §4.2.3. *Recommended:* the answer's per-emit transition emits `.joinFailed`, whose `flush` is the one actor counterpart; main's freeze-first order overrides rev 13's.

## 6. #954's design inputs (D1–D21)

Rev 16: B2 is now #954's first adopter, so these answers, with §4.1 and §4.3–§4.7, are inputs to #954's plan, not commitments of this one. The rows that cite §4.2 (D18 among them) are the seam under review.

| ID | B1/B2's answer |
|---|---|
| D1 | **Handled, §4.5:** each async link (repair ticket, repair hold, repair sync, lag ticket, lag hold, lag sync) is a request under a key with the core's generation, its act fenced at the act (N8). Every exit is listed in §4.5's table; an abandoned request's act is refused and it retires at its late completion. |
| D2 | **Not applicable:** B2 adds no long flow; the repair and the lag sync are steps on one key each, with no phase beyond the key's generation. |
| D3, D4 | **Not applicable:** the machine uses the core's plain API, not #954's flow syntax. |
| D5, D6 | **Not a new join path, but two join steps move, and the contracts stay.** B2 moves the flip's mark into the commit's answer (§4.2.2) and the supersede's machine part into a nested query inside the in-step join (§4.3). B3 moves membership. D5: the join-interleaving suites stay green at every B2 step, and B2's PR lists them with their results: #943's, #940's and #860's cases, and T6, Tk and T8 (their bodies are checked in §4.7). B2 adds a join exit, and each new exit gets an assertion (S-c):
  - **a refused admission** (§4.2, MF-1): `.notAdmitted`, with no membership, no slot, no response, no waiter, and the old session still a member;
  - **the held-event `.joinFailed`** on each of §4.2.3's three paths: the joiner isn't flipped, its waiter resolves `.eventOverflow`, and the drop count is exact;
  - **the outside-step supersedes** (§4.3's second and third rows): the clear's recorded order and the old session's end.

  D6: the join's cancel contract is untouched. No cancel, re-check or ticket of the join moves; the in-step join's refusal (`refusesResolvedJoin`) and `failInTurnJoin` stay actor code; and the supersede's query runs after the join's admission decided, as today's `supersedeSessions` does. A refusal now ends an admission before its waiter exists, so no waiter can be left without a result. |
| D7 | **Handled, §4.5:** `turn.timer(at: turn.now + 100 ms, for: .followUp(n), _)` for the repair's delay, `turn.timer(at: turn.now + interval, for: .lagTimer, _)` for the lag timer, `turn.request(_:for:)` filed in the step for every act (Turn.swift:160, :217); no polling re-check. |
| D8 | **Handled, §4.2 and §4.5:** a nested answer's segment arms timers and launches workers synchronously inside the keeper's step. The core's sleeper is a detached task, so it can start, and even sleep, while the keeper still steps; its wake hops to the adapter actor, which shares the keeper's executor, so the timer's step runs only after the keeper's step yields it. A worker's act hops to the actor too (N8). The answer installs no hold that suspends. B2 adds no `continueBatch`, `.afterBatch`, due-now timer or self-fed mail, and doesn't rely on the launch budget (#1074). |
| D9 | **Not applicable:** no budget policy changes. |
| D10 | **Handled as a test:** (a) a ready joiner left out of `plan.flips` by the flip budget (`joinFlipBudgetForTesting`) is a legitimate leftover: `hasJoinsAwaitingSync` (TA:2010, actor-owned in B2) asks for another join-sync turn, and those turns stop once every leftover has flipped. B2 tests both: budget leftovers re-arm until they flip, then the turns stop; and a join that isn't eligible (not consumed, not registered, or not current) doesn't re-arm. (b) On main, `keepsEvents` is always false after a committed phase (P7, run and read), so the keeper's kept-events turn is unreachable from this adapter. B2 computes `keepsEvents` the same way in the answer and keeps the port condition, with a test that pins it false after a committed merged phase for every target shape. Removing the port condition and the keeper's `.keptEvents` turn is a separate change, filed as an issue once this plan is GO: it changes the keeper and its fakes, not the adapter. |
| D11 | **Handled:** the machine's steps are tested by name against a built state with the test clock (the adapter's `init` clock, §3). Each query and each output gets its witness row from rev 13's decision 5 list. Three pieces are test support designed with the API: §4.2's guard (with its sentinel route and its real violations from an answer, from a `flush` and from inside a `read` borrow), §4.2.1's submission witness (at the adapter's call site, `keeperCall` and `awaitKeeper`, counting `isStepping`, `isInSegment` and `isReading`), and §4.5's fence counter (`staleActsRefused`, with the hold before the fence). |
| D12 | **Handled:** B2's new tests run on one CPU (the strict pool) as well as CI's default (#1077's method). |
| D13 | **Handled, §4.6:** B2's test waits are barrier waits on the adapter's core, not hand-rolled waiter tables. Their bound cancels and then awaits, so a timed-out wait has been withdrawn when the helper returns, and the waiter count is read through a query. Their release reads the open chains, which §4.5 retires once, at each chain's terminal input, the late completion included. |
| D14 | **Not applicable:** replay doesn't reach the adapter (it runs headless keepers, no transport). |
| D15 | **Handled, two exceptions named.** (1) #732's `LandFailureMailbox` stands in for the core's mailbox: B2's out-of-phase failures (an event that loses its frame, a firstSync that fails) keep it, through `closeAndNoteOutsideTurn` and `submitNotedFailure`, called by actor code right after the query returns (§4.2.1); in-turn failures stay on the returned `.landFailed`. It goes when #700's K4 gives the keeper's core a mailbox (K4 is the mailbox's replacement step). (2) The freeze drain (#129): the settle's commit moves into the answer (N2), while the freeze's control (`debugFreezeState`, the generation re-checks after its awaits) stays on the actor until B5 moves it. The join/leave resolvers' exception and #387 aren't on B2's paths. |
| D16 | **Handled, §4.5:** the lag timer re-arms through a timer wake, which suspends in the sleeper, though the sleeper can start while the keeper steps (D8); the lag sync's requests are filed one per step, each after a completion; the wake's query from `flush` is one per wake. |
| D17 | **Handled:** the port conditions the keeper reads after the phase are `keepsEvents` (always false after a commit, D10 (b)) and `hasJoinsAwaitingSync` (cleared by the flip or the join's end). The fakes: `JoinsAwaitingTransport` (`KeeperCorePathTests.swift:81`) clears its wait at the next committed phase and counts the phases that cleared it (`clearingPhases`), as the adapter clears by flipping. `KeepsEventsTransport` (`KeeperCorePathTests.swift:2243`) is a bounded progress witness: it counts each phase first and then answers `keepsEvents` as `phases < Self.phaseBound` (`KeeperCorePathTests.swift:2276–2277`): true for the first 9,999 phases and **false on phase 10,000**, so the keeper's chain for a port that keeps ends, and the fake reports whether it reached the bound. |
| D18 | **Handled, §4.2 and §4.2.1** (the seam's one statement). The three nested sites state the precondition and assert it: `nestedQuery`'s guard, routed through the keeper's sentinel so the land ends in that turn, and tested on the violating branch. Every cross-core call, including queued sends (`submitSyncStream`, `submitLandFailure`), is in §4.2.1's table, which says by route where it may run and when it is visible. P10 measured the core states per route. The submission witness, at the adapter's call site, counts a keeper call made while the adapter's core steps, is in a segment, or has a `read` borrow open, including `notePendingFailure` and the `recordsSyncStream` read (S-a). |
| D19 | **Handled:** one own-core query from `flush`, the lag wake's `.lagViewNeeded` → `query(.lagTick(view))` (§4.5), one per wake, whose answer emits no `.lagViewNeeded`, so it can't loop (#1086's E2). No `flush` sends to its own core. |
| D20 | **Deferred to #954 with B2** (rev 16.1): #954's chain API decides how an act is fenced, possibly with a chain-carried ticket instead of a between-step generation read. Rev 15's design, kept as #954's input, §4.5 (N8, MF-4): every request's `perform` hops once to `act(_:ifCurrent:)`. There, after the test hold, it reads its key's generation with `TurnCore.generation(of:)` (between steps, no borrow) and, in the same segment, calls the keeper synchronously through `keeperCall` or counts a refused stale act (P10). Every `perform` returns an input, so each chain retires once, at its terminal input, the late completion included. |
| D21 | **Not applicable:** B2 parks no input-turn or slot wait. |
| D22 | **Deferred to #954 with B2** (r6 S-5): the chain link's cost against a plain core step is #954's measurement, a different target from this plan's adapter host A/B (§2, the gate). B1 adds no chain link. |

## 7. Order and overlap

- **B1, then B2 with #954** (rev 16, the maintainer's decision on #546). B1 lands after K2-3. B2 waits for #954's chain API and is its first adopter; the seam's code (§4.2) lands with it.
- **B2 and #1097's step 8 ship in one PR** (rev 16.4). B2 also waits for #1097's PR C, step 8's prerequisite; whichever of #954's engine and PR C merges last gates it.
- **K2-3 (#700) first.** It collapses the path rows in the adapter's sync test files B2 rewrites, deletes the `.transportAndSink` witnesses in LKT (`syncNowFromTransport`, `syncBroadcastOnlyFromTransport`, step 5), and moves the golden harness onto the core (the maintainer, 2026-12-05). B1 lands after K2-3 too (decided 2026-12-05): it touches the same adapter files, its gate needs the harness on the core, and the flow keeps no stacked chains.
- **#953's finish** (the keeper's waits on the barrier, its own plan) touches the keeper's model, not the adapter. §4.6's test waits use the barrier as it is today.
- **#1040** (keyed state re-read after an await) is B3's: its sites are membership, join and inbound. No overlap with B1/B2 (comment on #1040, 2026-12-05).
- **#387** (server-originated inputs) isn't needed: the adapter's results come back as its own core's inputs.
- **Rev 13's B3–B6 outlines** read B2 as written there. B3's plan is checked against this one (the repair's key, the lag view, the nested-query rule and N6 for membership queries).

## 8. Risks

The first two risks are the seam's. The last three (a stale act, the splits' timing, the A/B) are B2's, deferred with it to #954.

- **A nested case P3 and P10 didn't cover isn't clean.** P10 ran the supersede's nesting, so what is left is several answer kinds in one step and a real sleeper timer. `nestedQuery`'s guard turns a violation into a land failure in that turn. If one is found, N1 changes: the commit's outputs go to an adapter field the keeper's turn reads after `callOut`, and the actor applies them in its own next segment. Stop and revise before code.
- **A keeper call hidden in a flush path or an answer.** The sentinel catches an adapter call into a keeper body. The submission witness (§4.2.1) catches a keeper call made while the adapter core steps, a queued send included.
- **A stale act.** The fence (N8) refuses it at the act. If a keeper entry turns out to suspend before it admits the call, the check and the call aren't in one segment any more. Each act's keeper entry is checked for that in B2's step 0, and today's TA:3704–3706 has the same shape.
- **The splits change timing.** The repair and the lag sync now take an extra hop per act. The wall-clock cadence suite and the lag tests on the test clock show it; a test that relied on the ticket and the turn landing in one task is listed in B2's PR.
- **The A/B** (§2): above +400 instructions per phase, B2 stops for the maintainer.

## Probes

- **Rev 16.4:** no probe needed. It is an ordering decision (B2's PR carries #1097's step 8 and waits for PR C), with no new claim about code. The guard that enforces it already exists: #1097's allow-list lint and `scripts/check-turns-inlinable.sh` on CI.

- **Rev 16.3:** no new probe. It records decisions; the chain and `package` points are probed in #954's plan (P7, P8). The non-generic B1 machine is empty, so it holds no `State`-typed member to probe; B1's build is its check.

Rev 16 adds no claim and runs no probe: it moves sections between "under review" and "deferred". The probes that back B2's deferred sections (P10's fence, P13) stay here as #954's inputs.

Environment: reading at 3c728337 (`git show`/`grep` on `origin/main`, macOS). P3, P7 and P8 ran on the Linux cloud worker (Swift 6.4.3), each probe file copied into its test target on a throwaway branch: P3 at bd42da8f, P7 at ea54964f, P8 at cfb9b04f.

- **P1 (verified, read):** the keeper's turn calls the adapter's phase inside its core step. `KD:160–162`: `m.callOut(behavior, &side, &outputs, { m, side in transport.runSyncPhaseInTurn(state: m.state, events: [], includeSync: true, recording: recording) })`; LK:8036 the same for the tick turn; LKT:104 `assumeIsolated { adapter in adapter.runSyncPhaseInTurnIsolated(…) }`; TA:127–131 `public nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }`.
- **P2 (verified, read):** the core's re-entry guards are per core. TC:703–705: `if borrows < 0 { fatalError("TurnCore: query was called from inside a step") }`, where `borrows` is the queried core's own field; TC:639–640 for a step. Nothing global or task-local records "inside some core's step": a grep of `Sources/SwiftStateTurns` for `@TaskLocal` finds nothing, and its `static var`s are computed constants (TC:90, :93, :477–494; `Barrier.swift:273`). And `inSegment` is `@usableFromInline var inSegment = false` (TC:146), not public: B1's read (§3).
- **P3 (verified, run):** `Notes/plans/2026-12-05-adapter-b1-b2-nested-core-probe.swift`: two `TurnActor`s on one executor; the outer machine's step calls the inner actor's `query` through `assumeIsolated`; the answer emits, files a request and arms a timer. It needed four one-line fixes to compile (explicit `Int` on the two `@PlainData` fields, `.normal(waitsFor: nil, belongsTo: nil)` in both input policies), applied to the file here. Passed 3 runs of 3, and once under `taskset -c 0`; no trap, no hang. The trace, the same in every run:
  ```
  ["inner flush committed 1", "outer flush outer saw answer=10 innerFlushed=1", "inner perform 1", "inner flush done 1", "inner flush tick 1"]
  ```
  So, with the inner core idle: (a) no trap across the two cores, (b) the inner core's outputs are flushed before `query` returns, (c) the answer's request ran and its completion came back as an inner input, after the outer step, (d) the answer's timer fired, on the test clock. **What P3 doesn't cover**, each a B2 test: the `inSegment` branch (§4.2's guard test); the cross-core calls (§4.2.1; the probe has no `callOut`; P10 measured the routes); answers of more than one kind in one step; a real sleeper `Task` for the timer. The supersede's nesting is P10's.
- **P4 (verified, existing code):** a generic actor with a borrowed executor conforms to `TurnActor` with a `@concurrent nonisolated perform`: `LiveLandTurns<State: StateNodeProtocol>: TurnActor` (`LiveLandTurns.swift:149`, :165), with a generic `@PlainData` machine, `KeeperModel<State>`, compiled and tested on main.
- **P5 (verified, read):** the sync and lag state inventory in §4.1 and the timers in §4.5, read at 3c728337: TA:205 `var syncSkips = SyncSkipCounts()`, :208 `var backgroundSyncTasks: [UInt64: Task<Void, Never>] = [:]`, :387 `private var syncLagPolicy: SyncLagPolicy = .fromEnvironment()`, :389 `private var syncLag: [SessionID: SyncLagSession] = [:]`, :411 `package var syncLagTimerInterval: Duration = .milliseconds(250)`, :413 `private var syncEngine = SyncEngine(for: State.self)`, :685 `private var syncPhaseCommits: UInt64 = 0`, :820 `private(set) var syncFailedPlans = 0`, :860 `private var syncStreamDetail = SyncStreamRecordingDetail.fromEnvironment()`, :3532–3537 the lag timer's `while !Task.isCancelled { try? await safeTaskSleep(for: interval) … }`, :3389–3395 the repair's ticket before its sleep. The plan's engine calls are the `staged:` overloads (TA:4580–4585, :4637, :4658), so planning stages into the plan and writes no engine storage (Review r1, settled by reading).
- **P6 (verified, read):** `syncBroadcastOnly` has no public entry; `_syncBroadcastOnlyImpl` (TA:5330) is reached only from `syncBroadcastOnlyFromTransport` (LKT:24), which LKT:14–25 says no keeper calls on this adapter.
- **P7 (verified, run and read):** D10 (b): `Notes/plans/2026-12-05-adapter-b1-b2-kept-events-probe.swift`, compiled unchanged. With the real adapter on a tickless land, five shapes of out-of-phase event (to the joined player, to all, to an absent player, to a connected session that never joined, and with a state change in the same sync) × three encodings (`json`, `opcode`, `messagepack`): one `syncNowReportingOutcome()`, then whether the keeper's requested turns settle within the hang bound and how many `.keptEvents` turns the sync asked for. All 15 cells, in 3 runs and once under `taskset -c 0`: `outcome=committed(clearDirtyFlags: true) settled=true keptEventsTurns=0`. Zero, not one, in every cell, so no shape reached the kept-events state. Why, by reading at 3c728337 (Review r1 checked it):
  - Only the merged mode queues. `sendEvent` queues an event only when `eventsMerge` (TA:2955), which is the `opcodeMessagePack` state-update encoding with the MessagePack message encoder (TA:899–901): `.messagepack`. `json` and `opcode` send each event at once, so their 10 cells can't keep one by construction.
  - A committed merged phase consumes every event queued before its plan. The merged broadcast frame takes every broadcast event (TA:4866), and a phase with no recipient takes every event of both kinds (TA:4855–4858). The recipients' per-player frames take every targeted event (TA:4987–4989), whichever session it names: one with no recipient in the plan (absent, not joined, joining) is dropped and counted, not kept.
  - Nothing queues between the plan and the read. `runSyncPhaseInTurnResult` queues the turn's events first (TA:3054–3056), plans and commits, and `keepsEvents` reads the queue right after (TA:3043), all in one synchronous call inside the keeper's step.
  So `keepsEvents` is always false after a committed phase on main. A phase that isn't committed (`.skipped`, `.deferredBackPressure`) leaves the queue as it is and sets no `keepsEvents`.
- **P8 (verified, cloud, Swift 6.4.3 on Linux, job 1083-p8 at cfb9b04f; its generic machine shape superseded by rev 16.3's non-generic B1 machine, §3):** the machine's type shape, `Notes/plans/2026-12-05-adapter-b1-b2-type-shape-probe.swift`. Shapes exercised:
  - a generic `@PlainData` `ProbeAdapterMachine<State>` with a `Query` carrying `State`, `SyncTableBroadcastDiff<State>?` and a non-`Sendable` tools class, which drew no `Sendable` requirement;
  - a lag policy set after init by a query (N3's shape), read back as 500;
  - a `package` generic actor on a borrowed executor, whose method queries in place, and the tools stayed in the segment.

  Output line: `P8 answer=1 stamp=Optional(7) flushedNow=1 tools=["commit 1"] policy=500`. The fixes before it ran were access levels in the probe only. They give B1 a rule: when the actor is `package`, every `TurnMachine`/`TurnActor` requirement (`Input`, `Effect`, `Key`, `Query`, `Answer`, `Output`, `Reply`, `handle`, `answer`, `inputPolicy`, `core`, `perform`, `flush`) and every type they mention (the tools class, the lag policy) is `package` too (§3, Access). Not exercised: a non-nil diff value, nesting, and `isInSegment`, which B1 adds. It is an idle-query type-shape probe (Review r2).
- **P9 (verified, read): the cross-core calls of §4.2.1.** The keeper calls on B2's paths at 3c728337, by `grep -n 'keeper[.?]'` over TA:2900–5560 and the failure helpers: TA:3322 and :3375 (`syncTurnNow`, `syncNow`'s path, unchanged), :3391/:3395 and :3701/:3706 (the workers' `syncTurnTicket`/`syncTurnNow`), :3675 and :5488 (`hasPeriodicSync`), :4013, :4041, :4179 (the three `assumeIsolated`), :5444 (`currentStateLocated`, the initial sync's read, actor code before the query; a row in §4.2.1 since rev 14.2), and `closeAndNoteOutsideTurn`'s `keeper.notePendingFailure` (TA:5890) under `failOutsideTurn` (TA:5879–5882), reached from TA:2934 and :5508. `submitSyncStream` steps now when nothing runs (KO:610–617: "the `.syncStreamDraft` input, which steps now when no step or batch runs").

- **P10 (verified, cloud, spike run): the routes' core states, the supersede's position, and the act's fence.** The spike is branch `spike/1083-mf-bce` at 0bf3f292, off 3c728337 (throwaway, not for merge). It adds a `package` read of the keeper core's `isStepping` (`LandKeeper.coreIsSteppingForTesting`, through `forwardSync`) and a supersede witness hook on the adapter. Its three probe files are on the spike branch, in its `Notes/plans/` (not in this plan's branch; `git show 0bf3f292:Notes/plans/<name>`):
  - `2026-12-05-adapter-b1-b2-spike-mfe.swift`: a lag-sync stand-in on a real turn core;
  - `2026-12-05-adapter-b1-b2-spike-mfc.swift`: two `TurnActor`s on one executor, reading both cores at four routes;
  - `2026-12-05-adapter-b1-b2-spike-mfb.swift`: a real adapter, a second join that supersedes the first through `performJoin`.

  Job 1083-spike on the Linux cloud worker: Swift 6.4.3, x86_64, debug, default pool. `swift build --build-tests` passed with no change to the probes. Each suite ran 3 times, each run in its own process group with a 300 s kill (none fired). 9 of 9 runs green, and the lines were identical across runs, apart from print order:
  ```
  P1083-E fenced keeper=[] staleActsRefused=1 cancelledAtAct=[true]
  P1083-E unfenced keeper=[1] abandoned=1 workerEndsAtAbandon=0 lateResults=1 completions=0 trace=["filed 1", "restarted 2", "abandoned", "cancelled at act: true", "worker ended 1", "late result"]
  P1083-C route=afterQuery submissions=[afterQuery: adapterStepping=false adapterInSegment=false keeperStepping=true] reads=[afterQuery: adapterStepping=false adapterInSegment=false keeperStepping=true, answer: adapterStepping=true adapterInSegment=false keeperStepping=true, flush: adapterStepping=false adapterInSegment=true keeperStepping=true]
  P1083-C route=fromAnswer submissions=[fromAnswer: adapterStepping=true adapterInSegment=false keeperStepping=true] reads=[…same…]
  P1083-C route=fromFlush submissions=[fromFlush: adapterStepping=false adapterInSegment=true keeperStepping=true] reads=[…same…]
  P1083-C route=outside submissions=[outside: adapterStepping=false adapterInSegment=false keeperStepping=false]
  P1083-B keeperStepping=true clearsToSink=true superseded=[s1] present=[(key: "connectionGenerations", value: false), (key: "endedSessions (already)", value: false), (key: "inboundAfterFlip", value: false), (key: "initialSyncingPlayers", value: false), (key: "joiningSessions (failInTurnJoin)", value: false), (key: "memberJoinAttempts", value: false), (key: "perPlayerTables", value: true), (key: "syncLag", value: false)]
  P1083-B superseded=1 reentryViolations=0
  ```
  A third MF-E case, fenced with the current generation, passed: its act went through and its completion stepped.

  What it settles:
  - **MF-E:** cancellation is cooperative, so an abandoned worker still acts. `handleAbandoned` comes before the worker's end, which arrives as a late result. The act-time fence refuses the stale act (§4.5).
  - **MF-C:** the four routes' states in §4.2.1's first table. An answer's state can be seen only through `isStepping`, and code after a nested query is still inside the keeper's step.
  - **MF-B:** the supersede runs inside the keeper's step, and its clear goes to the sink.

  What it doesn't: the fixture had only `perPlayerTables` populated (`present` above), so the writes to the other seven fields are from reading TA:2037–2070, and B2's supersede test populates them (§4.3).
- **P11 (verified, run on the cloud; Linux, Swift 6.4.3): `@PlainData` on the two configuration types.** `Notes/plans/2026-12-05-adapter-b1-b2-plain-config-probe.swift`, run in `Tests/SwiftStateTreeTransportTests/` with `--filter AdapterPlainConfigProbe`. It copies `SyncLagPolicy` and `SyncStreamRecordingDetail` member for member, under new names: the `package private(set)` flag with its default, the static lets, the closure-built `off`, and the `OptionSet` over `let rawValue`. It annotates each copy `@PlainData` and stores both in a generic `@PlainData` configuration over `State`, with the setter and the interval snapshot of §4.5.
  - **Run 1 (job 1083-p11, at 2ffcfeb2): refused, one error.** At the copy of SyncLag.swift:27, `package private(set) var decisionsOff = false` in `P11SyncLagPolicy`: `stored property 'decisionsOff' needs a type annotation for @PlainData to check it (from macro 'PlainData')`. Nothing else was reported; the test didn't run.
  - **Run 2 (job 1083-p11b, at 2ffcfeb2 with only that line changed to `decisionsOff: Bool = false`): passes.** The build completes. `P11SyncLagPolicy`, `P11SyncStreamRecordingDetail` (the `OptionSet`) and the generic `P11AdapterConfig<State>` all take `@PlainData`. The line printed matches the expected one exactly, `P11 policy=closeGrace:2.0 seconds,resyncAfter:3.0 seconds,decisionsOff:false off=true detail=3 snapshot=0.25 seconds`, and all 4 `#expect`s pass.
  - **So B2:** `@PlainData` on both types in place, plus the type annotation at SyncLag.swift:27, a one-line Sources change. No plain representation is needed.
  - **The checked-in fixture is run 2's** (rev 15): `decisionsOff: Bool = false` in `P11SyncLagPolicy`, and its header states that run 1's line was refused and the passing run changed only that line.

- **P12 (verified, read at 3c728337): rev 15's reads.**
  - **The late result.** `handleLateResult` steps only `if let input` (TAc:452–456), through `core.stepStale` (TC:676–682), which calls the machine's `handleLateResult`. `perform` is `@concurrent nonisolated … async -> M.Input?` (TAc:32). Hence §4.5's non-nil rule.
  - **The withdrawal.** A cancelled barrier wait's `onCancel` sets a flag and starts `Task { await self.callerCancelled(id) }` (TAc:99–102). `callerCancelled` removes the barrier entry before the caller's `CancellationError` is published (TAc:302–325). Hence §4.6's cancel-then-await.
  - **The generation.** `Turn.generation(of:)` reads `core.rt.live[key]` (Turn.swift:143–145). `TurnCore.read` borrows only the machine (TC:535–539). No between-step accessor exists, hence B1's `TurnCore.generation(of:)`.
  - **The bridge.**
    - `syncTurnTicket(via:)` and `syncTurnNow(via:reason:ticket:)` are synchronous, keeper-isolated `package` methods that forward through `forwardSync` when `liveTurns` is set (LK:4915–4921, :4931–4937). `liveTurns` is `nonisolated let` (LK:170).
    - The lint lists TA (3), LKT (7) and KO (1) as boundary files (`lint-turns.sh:79–83`). KO's must be `live.assumeIsolated` (:549–552). LK has no `assumeIsolated` call, only comments (LK:924, :1851, :4531, :4894).

    Hence §2's `keeperCall` in TA.
  - **The supersede.**
    - Its callers: TA:1693 (`_registerSessionImpl`), :1837 (`admitJoining`), and `admitJoining`'s caller at :2405.
    - `admitJoining`'s effects after the policy call: TA:1838, :1845, :1848, :1857.
    - The per-pass count: `discardHeldEvents` (TA:4311–4320); `invalidateMembership`'s bump (MembershipCoordinator.swift:153–157); the stamp checks (`PendingEventManager.swift:143–160`).
  - **The three overflow paths.**
    - The emit chain: TA:2943–2952, :3151; `TransportAdapter+Outbound.swift:137–156`; TA:4245–4287.
    - The merged commit: TA:4415–4420, :4529–4535.
  - **The lag pass.** TA:3650–3690: its return value; the current epoch in the manual pass, :3688–3690; the stop, :3644–3648; the running flag, :3641.
  - **The tests' bodies** (§4.7): read by a subagent over `git show 3c728337:Tests/…`, and spot-checked here at `TransportAdapterSyncLagTests.swift:470–530` and `PerPlayerSyncTablesScenarioTests.swift:186–200`.
- **P13 (a) and (b): verified, cloud, Swift 6.4.3 on Linux, debug, job 1083-p13 at 2a49c7e7. (c): an assumption, B2's first commit.**
  - **The probe.** `Notes/plans/2026-12-05-adapter-b1-b2-act-late-result-probe.swift`, run as `Tests/SwiftStateTurnsTests/AdapterActLateResultProbe.swift` on the throwaway branch `probe/1083-p13`, with `--filter AdapterActLateResultProbe`. Its machine has §4.5's shape: `perform` makes one hop to an actor method `act`, which waits at its park first, then reads the key's generation through a query between steps and compares it with the generation the request was filed under.
  - **The run.** It compiled unchanged. 7 of 7 cases passed on the default pool and 7 of 7 under `taskset -c 0`, with no hangs. The lines were identical across the two runs, apart from print order:
    ```
    P13 a-end log=["abandoned a1 keyEnded", "late a1 refusedStale cancelled=true"] workers=0 requests=0
    P13 a-restart log=["abandoned a2 keyEnded", "late a2 refusedStale cancelled=true"] workers=0 requests=0
    P13 b-cancel-before-hop log=["abandoned b1 cancelled", "late b1 acted cancelled=true"] workers=0 requests=0
    P13 b-end-before-hop log=["abandoned b2 keyEnded", "late b2 refusedStale cancelled=true"] workers=0 requests=0
    P13 b-cancel-inside-act log=["abandoned b3 cancelled", "late b3 acted cancelled=true"] workers=0 requests=0
    P13 b-end-inside-act log=["abandoned b4 keyEnded", "late b4 refusedStale cancelled=true"] workers=0 requests=0
    P13 control log=["completed c acted cancelled=false"] workers=0 requests=0
    ```
  - **What it settles.**
    - (a) A request whose key ends, or restarts, in the step that filed it still runs its worker. The worker makes the hop, and its input reaches `handleLateResult`. The act is stale against the ended or new generation. Main's `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch(path: "end")` (:191) covers the first half without the hop.
    - (b) A worker cancelled before its hop, or while parked inside `act` (the hold's position), still hops and returns its input. After a cancel the key stays live, so the act is current; after a key's end it is stale.
    - No worker handle or open request is left in any case. So §4.5's retirement needs no second exit: every chain reaches a terminal input.
  - **(c), still open:** whether the manual-clock fixtures of §4.7 compare the same frames with the repair on the injected clock. That is B2's first commit, run before the rest of B2.

- **P9b (verified, read; rev 16.1, S-c): every keeper reference in the adapter's files.** `grep -nE "(^|[^A-Za-z0-9_])keeper\??\."` over each `Sources/SwiftStateTreeTransport/TransportAdapter*.swift` at 3c728337, comment lines dropped: 38 hits, all in `TransportAdapter.swift`. They split as follows:
  - TA:1381 is inside a log string;
  - TA:130 (`unownedExecutor`) and TA:1025 (`precondition(keeper.isLive, …)`) are the lint's exemptions;
  - the other 35 are calls `keeperCall` / `awaitKeeper` take over. They include TA:223, :1379, :1534, :2371, :2440, :2821, :3322–3395, :3675, :3701–3706, :4013, :4041, :4179, :5331, :5444, :5488, :5620, :5686, :5890, :5898, and :6505–6705 (the freeze, settle and resume path).

  Rev 14.1's P9 scanned TA:2900–5560 only.

  **The census's limits** (r6 S-1). The regex counts member accesses (`keeper.` / `keeper?.`), not every reference. It misses the bare `self.keeper` capture at TA:5682 (`let keeper = self.keeper`, then the task's calls through the local), which the helpers take over too. The inventory also moves before B2 lands: the three `hasPeriodicSync` reads become `Behavior` reads (§4.2.1), and #1089 removes the broadcast-only call at TA:5331. So the PR pins the helper inventory **at its implementation base**, with the bare captures included (`grep -n "self\.keeper\b"` beside the member regex), and states both counts.

- **P9c (verified, read; rev 16.2, r6): LKT's count and the third supersede path.** At #1089's head a3dd2546, `TransportAdapter+LandKeeperTransport.swift:22` still declares `admitJoiningSession` with its `assumeIsolated` body, and `LandKeeperTransport.swift:117` still requires it. So LKT's listed count there is 7. #1089's fix round removes the requirement and its witness (Main, 2026-12-05), which makes 6. Re-read at #1089's fix-round head 7dc3f3ed before this revision was pushed: no `func admitJoiningSession(` in LKT, 6 non-comment `assumeIsolated` lines, and `scripts/lint-turns.sh:80` lists the file at 6. At 3c728337, `TransportAdapter.swift:5680–5684` holds the bare capture `let keeper = self.keeper` before a `Task`, which the member regex misses.

## Questions

None open. (B1's order was asked in the first draft and is decided in §7.)
