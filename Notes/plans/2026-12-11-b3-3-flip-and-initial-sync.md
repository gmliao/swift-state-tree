# B3-3: the flip, the initial sync and inbound on the adapter's core (#546)

**Status:** rev 0.4 (2026-12-13). Rev 0.4: refreshed at origin/main `d6fc92e1`, the base #1346 rebases onto: #1314 (F1) and #1325 (B3-2c) are merged, so nothing here waits for them; §1's line cites are re-read there; §2.4 notes that F2 made the join flow the keeper's only join and that B3-3d's compensating leave lands on the leave flow, the only live leave once #1439 (F4c) merges. Rev 0.3: B3-3c is the router part alone (#1346); the bind in the admission step and the registration answer as a turn input fold into B3-4 (§2.3), and inbound as a chain moves to the slice that puts routing on the core. Main and Review agreed after a premise check: none of the moved items' red rows is red on main. Rev 0.2 records the maintainer's answer to Q1: retire the not-in-turn path. #1333 tracks it (deprecate the builder-less `performJoin` and `syncStateForNewPlayer`, migrate the tests, Examples and benchmarks to the router or the in-turn join in batches, then remove both and the router's not-in-turn branch; after F1, which touches the same Examples). B3-3a and B3-3b are dropped; #1322 closes by removal with #1333. B3-3c and B3-3d stay as Review GO'd them. Rev 0.1 records Review's round on rev 0 (shape GO for B3-3c and B3-3d): Q3 decided (the mailbox read), Q1 with the maintainer (Review recommends retiring the not-in-turn path), and two notes for the pull requests (§2.3, §2.4). Rev 0: Parent: `2026-12-10-b3-membership-on-the-core.md` (rev 4), its B3-3 slice (pull request 5: inbound A15–A17 and the initial sync A20–A23), plus what `2026-12-11-b3-2-join-chains.md` §4 deferred to it: the keeper join as a request before the join's commit, with its compensation (parent §3.0 rows d and f). Read at origin/main `8e34477f`, with #1325 (B3-2c, the deletions) not yet merged. The code waited for #1314 (#954 F1, which moves a tick land's join commit to the next tick and touches the flip and registration timing) and #1325; both are merged (rev 0.4). Line numbers in §1 are re-read at `d6fc92e1` (rev 0.4).

**Decisions this plan builds on:**

- 2026-12-11, Main: B3-3 is the next #546 step after #1325; #1272 and #1274 ride in B3-4.
- 2026-12-11, maintainer: review is tiered by risk; delete commits stay apart from behavior commits; every test wait is bounded.
- Parent §3.0 rows a–f (rev 4) stand. This plan says where the code is now against rows d and f, which were written before B3-1 and B3-2 landed.

## 1. What is there (read at `8e34477f`, cites re-read at `d6fc92e1`)

TA is `TransportAdapter.swift`, LKT `TransportAdapter+LandKeeperTransport.swift`, Flows `TransportAdapter+Flows.swift`, LR `LandRouter.swift`.

### 1.1 Two join paths

A join takes one of two paths, chosen at the admission by whether the attempt carries a JoinResponse builder (`expected.joinResponse`, TA:2646):

- **In turn** (the router's joins). The keeper's join step admits the session synchronously on the shared executor (`admitJoiningSessionInStep`, called from the keeper's join flow at KeeperJoinFlow.swift:653–656 and implemented at TA+LandKeeperTransport:22, `assumeIsolated` → `admitJoiningSessionIsolated`, TA:2636). The admission creates the joining record with its `InTurnJoin` (TA:635–656), which owns OnJoin's targeted events. The end chain (Flows, `joinEnd`) then decides, maps the player at the transport (`mapSession`, an await on the `WebSocketTransport` actor), binds (`joinEndBind`, TA:3396–3472: membership, client, connection generation, `transportRegistered = true`), and after the bind's act calls `keeper.requestJoinSyncTurn()` (an await). A sync commit flips the ready join (`isReadyToFlip`: `consumed && transportRegistered && !failed`, TA:653; the ready joins picked at TA:2404, the flip resolving its waiter at TA:5693): JoinResponse, firstSync, held events, then the inbound drain. The router waits for the flip in an unstructured task (`awaitFlip`, LR:1570/1575, spawned at LR:1202) and sets the session's phase to `.joined`, or answers the flip's failure (`answerFlipFailure`).
- **Not in turn** (no JoinResponse builder: a direct `performJoin`, a test, the benchmark handle; or a keeper whose binding doesn't sync in the turn, `storedSyncsInTurn == false`, KeeperMachine:2149, which answers `.notAdmitted`). The caller sends the JoinResponse itself, then calls `syncStateForNewPlayer` (TA:6851 → `_syncStateForNewPlayer`, TA:6681, through `withInitialSync`, TA:2129): parent rows A20–A23. A join the keeper didn't admit in its step is admitted by the end chain after an entry read (`needsEntryRead`, `joinEndAdmit`, TA:3366): the fallback admission, #1322's race.

### 1.2 What the parent's rows d and f assumed, and what holds now

- **Row d (the admission's record, flip readiness).** The parent planned the admission as mail posted to the adapter core's mailbox. On the shared executor it already runs synchronously in the keeper's step (`assumeIsolated`), which gives the same order: the record exists, and owns OnJoin's events, before the keeper's next step. The mail form isn't needed while the executor is shared; a later split executor would need it (§5).
- **Row f (the void flag, `compensate`).** Not in the code: no void flag, no `compensate` link. The end chain's `joinEndDecide` and `joinEndBind` file the keeper leave of an entry that shouldn't stand (`leaveGeneration`, after the act), which is the compensation in a hand-written form.
- **B2's flip and held-event bridges.** None left: B3-1 and B3-2 removed them (no `bridge` in `Sources/SwiftStateTreeTransport` at `8e34477f`). What remains of the parent's "bridges and `awaitFlip`" item is the router's `awaitFlip` task.

### 1.3 Inbound (A15–A17)

Frames from a joining session are deferred (`inboundAfterFlip`, TA:569) and drained after the flip by an unstructured task (`startInboundDrain`, TA:609), fenced by its drain token and the session's ticket. A17's routing (`routingTable.route(…, admittedAs:)`) is stamped and ticketed.

## 2. The design

Two slices, each its own pull request, in this order. Each opens after its base merges (no stacks).

### 2.1 B3-3a, B3-3b: dropped (rev 0.2)

The maintainer retired the not-in-turn path (Q1). Rev 0.1's B3-3a (the fallback admission's bind fenced by a nonisolated keeper read, #1322) and B3-3b (A20–A23, the initial sync, fenced by the session's ticket) fenced a path that #1333 removes: once every join completes in turn, there is no fallback admission (#1322 closes by removal) and no caller-driven initial sync (A20–A23 go with `syncStateForNewPlayer`). Until #1333 lands, #1322's race stays reachable only by an unattached adapter or a keeper with `storedSyncsInTurn == false`, which no production join takes (the comment on #1322 says so). A1 and P1 (the keeper read) are moot.

### 2.3 B3-3c: the flip's work on the core, the router's task gone

**Rev 0.3: B3-3c is the last bullet below (the router's `awaitFlip`) alone, #1346.** The other bullets moved after a premise check at `07464011`: the red rows named for them already hold on main, so here they would be structural changes with no red row.
- **Bind in the admission step, and the registration's answer as a turn input** move to B3-4. Once the transport's map write is synchronous there (#1274), the bind moves into the step whole, and the change becomes #1328's fix, with a red row that fails on main: a tick land's joiner flips in its commit tick. Rows that already pin today's behavior, which B3-4 keeps green:
  - `TransportAdapterJoinFlipTests` :403 `flipWaitsForRegistration`;
  - `TransportAdapterJoinHeldEventsTests` :342 (OnJoin's targeted events after firstSync, in order) and :358 (a registration held after OnJoin's events were queued: they are delivered);
  - `JoinEndChainTests` :245 (a takeover across the end chain). `joinEndBind` already re-validates under the session's ticket (`sessionTickets.resolve`) and sets `transportRegistered` only for the same ticket.
- **Inbound as a chain** moves to the slice that puts routing on the core. A drained frame's dispatch awaits the routing table and the keeper, which a flow's synchronous act can't run, and D64 keeps the adapter out of a worker's reach. Today's drain compares the ticket in the segment that starts the dispatch. `JoinPendingInboundTests` :524, :797 and :902 pin that, and that slice keeps them green. This bullet's red row is dropped: it is not red on main.

Rev 0.2's text, for the record:

- **Bind in the admission step.** For an in-turn join, the admission step (the keeper's join step, on the shared executor) also makes the bind's adapter writes: membership, client, policy, the connection generation, with `joinEndBind`'s checks (the ticket, the closed mark, the rebind's renewal). The end chain keeps the transport map (an await on `WebSocketTransport`) and its undo; its answer sets `transportRegistered` under the session's ticket as a turn input, and that input requests the sync turn in its own step (`requestJoinSyncTurn` becomes a turn input the step submits, not an await after the act).
- **The flip's work list,** in the sync commit that flips, in this order, as today: JoinResponse, firstSync, the held events the record owns, then the inbound drain's start (below). No change to the order; the change is that nothing after the flip awaits.
- **Inbound (A15, A16) as a chain.** The drain becomes a chain on the session's lane (`.session(sessionID)`), started by the flip's step (its outbox), with the drain token as its ticket. Each deferred frame is dispatched in a link with the ticket compare in the act's segment. A17 stays as it is (stamped and ticketed).
- **The router's `awaitFlip` goes.** The adapter answers the router at the flip through the attempt's mailbox (`JoinAttemptEnd`, #867), which it already marks. The router reads the mark where it reads the attempt today (`isCurrent`), and answers a flip's failure from the mailbox's failure, in its own segment, with the connection the failure is about (as `answerFlipFailure` does). `pendingFlipWaits` stays, as the count of armed answers the router still owes (rev 0.4, #1346: the tests' `waitForNoPendingFlipForTesting` reads it).

**#1328** (a tick land joiner's seed and first sync in its commit tick's own sync pass). B3-3c **sets it up, and doesn't close it.** After B3-3c, everything the flip needs is decided in the commit step except `transportRegistered`, which still comes from an await on the transport's actor. The commit tick's own sync phase flips the join only if the transport answered before it, so the race #1328 names stays, narrowed to the transport's answer. Closing it needs the transport's map write in the step: a mapping the adapter can write synchronously (a nonisolated, lock-guarded `playerSessions` in `WebSocketTransport`, with the owner #1274 asks for). That is a `Transport` change, so it belongs with B3-4 (#1272, #1274). With it, `consumed && transportRegistered` both hold in the commit step, and the commit tick's sync phase flips the join; the separate sync-only request goes for tick lands (#1328's acceptance 1–3).

Red first:
- `flipWaitsForRegistration` (parent row d): the transport's answer held at `registrationTransportAnswered`; a sync phase in the hold doesn't flip the join; the answer's turn input flips it at the next sync.
- `onJoinTargetedEventSurvivesHeldKeeperResult` (parent row d): exactly one delivery, after firstSync, with a sync during the hold.
- The inbound drain's ticket: a frame deferred before a takeover isn't dispatched after it (the drain's ticket ended), with the drain held between two frames.
- The router's answer: a flip timeout and a supersede each answered once, with no router task left (`pendingFlipWaits` counts the armed answers still owed; a census row that no `Task {` in `LandRouter.swift` awaits a flip).
- Review (rev 0.1): the transport's answer is a turn input re-validated under the session's ticket in its own step; a row holds the answer past a takeover of the session and expects it dropped.

### 2.4 B3-3d: the keeper join as a request before the commit, with its compensation (rows d and f)

The start and end chains become one join chain: session lane → `keeperJoin` (a `.prepare` link whose request is the keeper join, carrying the router's attempt number and the void flag) → `compensate` → `bind` (the commit) → its outbox. Row f as the parent has it:
- the void flag, set by the disconnect's control step, by `keeperJoin`'s deadline (`handleAbandoned`) and by the teardown; the keeper reads it before its first destructive step (the intake's takeover kick, the resolve link, the admission);
- `compensate` evaluates `bind`'s validate in the result's step and files `leaveEntry(P, generation)` when `bind` would refuse an inserted entry;
- a late result (`handleLateResult`) files the same leave;
- one effective leave per inserted entry, counted by OnLeave applications.

This replaces the end chain's hand-written `leaveGeneration` filings. It is the largest slice and the one with the keeper-side change (the void flag in the keeper's join flow), so it goes last, after F1 settles the join flow's shape on the keeper.

Rev 0.4: F1 (#1314) is merged, and F2 made the join flow the keeper's only join path, so the void flag goes into that flow, with no drive join left to mirror it. The leave that `compensate` files runs on the leave flow: F4b (#1437) made it the default, and F4c (#1439) deletes the drive leave, so after #1439 it is the only live leave. B3-3d's rows count OnLeave applications on that flow.

Red first (rev 0.1, Review: the flag is read before every destructive step, so one row sets it between the intake's supersede and the resolve link, and expects no reservation and no insert): the parent's B3-2 list that wasn't built: `disconnectDuringKeeperJoinAfterInsertLeavesOnce` (one keeper leave, not two), `teardownWithKeeperJoinHeldAfterInsert`, `voidBeforeKickSparesIncumbent` (a voided join doesn't kick), and `lateResultFilesOneLeave`.

## 3. Questions

- **Q1. The not-in-turn path: fence it (B3-3a, B3-3b), or retire it?** **Decided (rev 0.2): retire it, in #1333; B3-3a and B3-3b are dropped.** Rev 0.1: with the maintainer. Review recommends retiring: no production join takes the path (every `LandManager` keeper is attached; the only other `storedSyncsInTurn == false` is the released stand-in, whose join is refused), so its reach is tests, the two benchmarks and LR:1214–1235; B3-3a and B3-3b are then skipped, and #1322 stays open, labelled as reaching an unattached adapter only. Rev 0 recommended: fence it in B3-3, retire it in its own change after. Retiring means every join completes in turn: `performJoin` without a JoinResponse builder builds the default frame, an adapter that joins must be attached, and `syncStateForNewPlayer` (public) is deprecated, then removed with B3-4's public changes. P2 counts what that touches: 54 `performJoin` calls without `joinResponse:` in 31 files, and 55 `syncStateForNewPlayer` calls in 32 files, Examples' benchmarks included. With the path retired, #1322 closes by removal (no fallback admission) and A20–A23 go; B3-3a and B3-3b would be skipped. That is a test-and-example migration the size of an M batch, with a public deprecation, so it shouldn't ride in a core slice.
- **Q2 (only if Q1 is "fence"). Moot (rev 0.2). #1322's fence: a nonisolated keeper read (§2.1), or the adapter's row c marks?** *Recommended: the keeper read.* Row c's marks (`AdapterMachine.entryMarks`) are raised by the keeper's notices, which reach an attached adapter only; #1322's reach is the unattached adapter and the keeper with `storedSyncsInTurn == false`, where no notice comes. The read needs a lock-guarded per-player issue on the keeper (A1).
- **Q3, decided (Review, rev 0.1): the mailbox read.** The router answers from `JoinAttemptEnd` in its own segment. The alternative was the adapter sending the flip's failure frames itself. The adapter has the JoinResponse builder but not the router's request bookkeeping (`requestID`, the refused-session set, the phase). The mailbox keeps those in the router.

## 4. Out of scope, with owners

- #1328's close: the transport's map write in the step (B3-4, with #1274).
- #1272 (a registration whose connection ended before its bind), #1274 (the mapping's owner): B3-4.
- #1266 (a fenced act as a framework type): a design question; B3-3's new fences use `sessionTickets.ifCurrent` and the flow's fenced acts as today.
- Actions (B4), the freeze's control (B5).

## 5. Assumptions

- **A1 (moot, rev 0.2: B3-3a dropped).** The keeper's per-player entry issue (D55) can be read nonisolated under a lock, at the cost of one lock per bind. P1 checks where the table lives and what guards it.
- **A2.** The shared executor stays for live keepers (`unownedExecutor`). If a keeper and its adapter ever run on different executors, the in-step admission and bind (§2.3) need the parent's mail form (row d).

## Pull requests

1. **B3-3c** (full track, #1346): `awaitFlip` gone, red first (rev 0.3: the bind and the inbound chain moved, §2.3).
2. **B3-3d** (full track): one join chain with `keeperJoin`, `compensate` and the void flag, red first. After F1, and after B3-3c.

B3-3a and B3-3b are dropped (Q1: retire): the retirement is #1333, its own migration after F1, and #1322 closes with it.

#546 stays open. #1322 stays open until #1333's removal merges. #1328 stays open until B3-4.

## Probes

Probes: `Notes/plans/probes/2026-12-11-b3-3-flip-and-initial-sync/P2-not-in-turn-reach.py` (`P2-not-in-turn-reach.out`), the not-in-turn path's reach at origin/main `8e34477f`, read with `git grep` and a call-extent scan (no build). `performJoin(` calls in Sources, Tests and Examples: 12 pass `joinResponse:`, 54 don't, in 31 files. `syncStateForNewPlayer(` calls outside `TransportAdapter.swift` and the benchmark handle: 55 in 32 files, among them `Examples/GameDemo/Sources/EncodingBenchmark`, `Sources/SwiftStateTreeBenchmarks` and the router. `bridge`, `voidFlag` and `compensate` in `Sources/SwiftStateTreeTransport`: none.

Probes: none — A1 is an assumption, not yet probed: P1 (where the keeper's per-player entry issue lives and whether a lock guards it) is read before B3-3a is cut, and B3-3a's red row is its run.

The remaining claims are code readings at `8e34477f`, cited by line: the two paths' split at the admission (TA:2652), the in-step admission (LKT:22), the flip's readiness (TA:653) and site (TA:2404), the end chain's links and its `requestJoinSyncTurn` after the act (Flows, `joinEnd`), `awaitFlip` (LR:1570), the router's not-in-turn answer (LR:1214–1235), `storedSyncsInTurn` (KeeperMachine:2122, KeeperTurnSide:332), the inbound drain task (TA:609).

Probes: none — rev 0.1 records Review's decisions and two notes for the pull requests; Review's premise for Q1 (no production join takes the not-in-turn path) is its code reading, not a new run.

Probes: none — rev 0.2 records the maintainer's decision on Q1 and drops B3-3a and B3-3b; no new claim is made (P2's counts at `8e34477f` stay #1333's starting reach).

Probes: none — rev 0.3 moves §2.3's bind and inbound items out of B3-3c. Its premise is a reading at origin/main `07464011`, cited by line: the guard rows `TransportAdapterJoinFlipTests:403`, `TransportAdapterJoinHeldEventsTests:342`/`:358`, `JoinEndChainTests:245`, `JoinPendingInboundTests:524`/`:797`/`:902`; `joinEndBind`'s ticket resolve (TransportAdapter ~:3422) and its same-ticket `transportRegistered` write (~:3491); `dispatchInbound`'s await on `routingTable.route`. `flipWaitsForRegistration` passed in #1346's step-1 run (`SwiftStateTreeTransportTests`, 1291 tests passed).

Probes: none — rev 0.4 re-reads §1's line cites at origin/main `d6fc92e1` (`git grep`, no build): TA:2646 (`expected.joinResponse`), TA:2636 (`admitJoiningSessionIsolated`), KeeperJoinFlow.swift:653–656 (the in-step admission call), TA:653 (flip readiness), TA:2404 (the filter that picks the ready joins) and TA:5693 (the flip's resolve of the join's waiter), TA:3396/:3472 (`joinEndBind`, its `transportRegistered` write), TA:3366 (`joinEndAdmit`), TA:609 (`startInboundDrain`), TA:6851/:6681 (`syncStateForNewPlayer`), KeeperMachine:2149 (`storedSyncsInTurn`), LR:1570/1575 (`awaitFlip`, which #1346 removes) and LR:1202 (its spawn), LR:1203–1236 (the not-in-turn answer). #1314, #1325, #1437 and F2 are merged on that main; #1439 is in CI.
