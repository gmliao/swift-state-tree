# B3-3: the flip, the initial sync and inbound on the adapter's core (#546)

**Status:** rev 0.1 (2026-12-11), plan only. Rev 0.1 records Review's round on rev 0 (shape GO for B3-3c and B3-3d): Q3 decided (the mailbox read), Q1 with the maintainer (Review recommends retiring the not-in-turn path), and two notes for the pull requests (§2.3, §2.4). Rev 0: Parent: `2026-12-10-b3-membership-on-the-core.md` (rev 4), its B3-3 slice (pull request 5: inbound A15–A17 and the initial sync A20–A23), plus what `2026-12-11-b3-2-join-chains.md` §4 deferred to it: the keeper join as a request before the join's commit, with its compensation (parent §3.0 rows d and f). Read at origin/main `8e34477f`, with #1325 (B3-2c, the deletions) not yet merged. The code waits for #1314 (#954 F1, which moves a tick land's join commit to the next tick and touches the flip and registration timing) and #1325; it is based on main after both. Line numbers below are at `8e34477f` and get re-read then.

**Decisions this plan builds on:**

- 2026-12-11, Main: B3-3 is the next #546 step after #1325; #1272 and #1274 ride in B3-4.
- 2026-12-11, maintainer: review is tiered by risk; delete commits stay apart from behavior commits; every test wait is bounded.
- Parent §3.0 rows a–f (rev 4) stand. This plan says where the code is now against rows d and f, which were written before B3-1 and B3-2 landed.

## 1. What is there (at `8e34477f`)

TA is `TransportAdapter.swift`, LKT `TransportAdapter+LandKeeperTransport.swift`, Flows `TransportAdapter+Flows.swift`, LR `LandRouter.swift`.

### 1.1 Two join paths

A join takes one of two paths, chosen at the admission by whether the attempt carries a JoinResponse builder (`expected.joinResponse`, TA:2652):

- **In turn** (the router's joins). The keeper's join step admits the session synchronously on the shared executor (`admitJoiningSessionInStep`, LKT:22, `assumeIsolated` → `admitJoiningSessionIsolated`, TA:2642). The admission creates the joining record with its `InTurnJoin` (TA:635–656), which owns OnJoin's targeted events. The end chain (Flows, `joinEnd`) then decides, maps the player at the transport (`mapSession`, an await on the `WebSocketTransport` actor), binds (`joinEndBind`, TA:3360–3452: membership, client, connection generation, `transportRegistered = true`), and after the bind's act calls `keeper.requestJoinSyncTurn()` (an await). A sync commit flips the ready join (`isReadyToFlip`: `consumed && transportRegistered && !failed`, TA:653; the flip at TA:2404): JoinResponse, firstSync, held events, then the inbound drain. The router waits for the flip in an unstructured task (`awaitFlip`, LR:1570) and sets the session's phase to `.joined`, or answers the flip's failure (`answerFlipFailure`).
- **Not in turn** (no JoinResponse builder: a direct `performJoin`, a test, the benchmark handle; or a keeper whose binding doesn't sync in the turn, `storedSyncsInTurn == false`, KeeperMachine:2122, which answers `.notAdmitted`). The caller sends the JoinResponse itself, then calls `syncStateForNewPlayer` (TA:6882 → `_syncStateForNewPlayer`, TA:6713, through `withInitialSync`, TA:2129): parent rows A20–A23. A join the keeper didn't admit in its step is admitted by the end chain after an entry read (`needsEntryRead`, `joinEndAdmit`, TA:3330): the fallback admission, #1322's race.

### 1.2 What the parent's rows d and f assumed, and what holds now

- **Row d (the admission's record, flip readiness).** The parent planned the admission as mail posted to the adapter core's mailbox. On the shared executor it already runs synchronously in the keeper's step (`assumeIsolated`), which gives the same order: the record exists, and owns OnJoin's events, before the keeper's next step. The mail form isn't needed while the executor is shared; a later split executor would need it (§5).
- **Row f (the void flag, `compensate`).** Not in the code: no void flag, no `compensate` link. The end chain's `joinEndDecide` and `joinEndBind` file the keeper leave of an entry that shouldn't stand (`leaveGeneration`, after the act), which is the compensation in a hand-written form.
- **B2's flip and held-event bridges.** None left: B3-1 and B3-2 removed them (no `bridge` in `Sources/SwiftStateTreeTransport` at `8e34477f`). What remains of the parent's "bridges and `awaitFlip`" item is the router's `awaitFlip` task.

### 1.3 Inbound (A15–A17)

Frames from a joining session are deferred (`inboundAfterFlip`, TA:569) and drained after the flip by an unstructured task (`startInboundDrain`, TA:609), fenced by its drain token and the session's ticket. A17's routing (`routingTable.route(…, admittedAs:)`) is stamped and ticketed.

## 2. The design

Four slices, each its own pull request, in this order. Each opens after its base merges (no stacks).

### 2.1 B3-3a: the fallback admission fenced (#1322), red first

The fallback admission (`needsEntryRead`) stays while the not-in-turn path stays (Q1). Its bind is fenced by the keeper's entry generation for the player, read in the bind's act and not across an await:
- The keeper exposes a nonisolated read of the player's current entry issue (its D55 per-player table, under the lock that guards it; assumption A1, probe P1).
- `joinEndBind` compares it with the generation the end admitted under. A mismatch refuses the bind: no membership, the mapping this chain inserted is undone, the stale refusal is answered, and the entry the end admitted under is left by its generation (it was replaced, so the leave is a no-op by generation).

Red first: #1322's probe plan, on an unattached adapter (`TransportAdapterBenchmarkHandle` or an adapter never attached), so every admission takes the fallback: join p1 on s1, hold the end at `registrationGeneration`, take p1 over from s2 to completion, release. Expected: s1 is not bound, p1's entry stays s2's. Red on main and on #1325's head. A second row holds the end after the entry read (`joinEndAdmit`'s act) instead.

### 2.2 B3-3b: the initial sync (A20–A23) fenced by the ticket

For the not-in-turn path, while it stays (Q1):
- **A20's handover** compares the session's ticket, not the player ID (TA:1944–1958 in the parent's reading; re-read at the base). `withInitialSync` captures the join's `SessionTicket` at its start and every write after an await checks it with `sessionTickets.ifCurrent` in the act's segment.
- **A21/A22** (`_syncStateForNewPlayer`): `keeper.currentStateLocatedErased()` → guards → `runSyncPhase`, gated by the ticket, the membership re-read, the output gate and `syncPhaseCommits ==` (the commit count captured before the await), all in the segment that sends.
- **A23**, the `initialSyncingPlayers` mark: its value is the ticket (already `[PlayerID: SessionTicket?]`, TA:518); the mark is removed only by the ticket that set it.

This is still actor code with fences (the interim exception), not a chain: the initial sync is a caller-driven call with no lane of its own. Making it a chain is Q1(b).

Red first: G5's reused-ID row (parent §2.3): the same session ID re-admitted for the same player between the initial sync's state read and its send; the old sync must not send. It needs a reused `SessionID`, which NIO never mints, so the row builds it by hand on the adapter.

### 2.3 B3-3c: the flip's work on the core, the router's task gone

- **Bind in the admission step.** For an in-turn join, the admission step (the keeper's join step, on the shared executor) also makes the bind's adapter writes: membership, client, policy, the connection generation, with `joinEndBind`'s checks (the ticket, the closed mark, the rebind's renewal). The end chain keeps the transport map (an await on `WebSocketTransport`) and its undo; its answer sets `transportRegistered` under the session's ticket as a turn input, and that input requests the sync turn in its own step (`requestJoinSyncTurn` becomes a turn input the step submits, not an await after the act).
- **The flip's work list,** in the sync commit that flips, in this order, as today: JoinResponse, firstSync, the held events the record owns, then the inbound drain's start (below). No change to the order; the change is that nothing after the flip awaits.
- **Inbound (A15, A16) as a chain.** The drain becomes a chain on the session's lane (`.session(sessionID)`), started by the flip's step (its outbox), with the drain token as its ticket. Each deferred frame is dispatched in a link with the ticket compare in the act's segment. A17 stays as it is (stamped and ticketed).
- **The router's `awaitFlip` goes.** The adapter answers the router at the flip through the attempt's mailbox (`JoinAttemptEnd`, #867), which it already marks. The router reads the mark where it reads the attempt today (`isCurrent`), and answers a flip's failure from the mailbox's failure, in its own segment, with the connection the failure is about (as `answerFlipFailure` does). `pendingFlipWaits` goes with it.

**#1328** (a tick land joiner's seed and first sync in its commit tick's own sync pass). B3-3c **sets it up, and doesn't close it.** After B3-3c, everything the flip needs is decided in the commit step except `transportRegistered`, which still comes from an await on the transport's actor. The commit tick's own sync phase flips the join only if the transport answered before it, so the race #1328 names stays, narrowed to the transport's answer. Closing it needs the transport's map write in the step: a mapping the adapter can write synchronously (a nonisolated, lock-guarded `playerSessions` in `WebSocketTransport`, with the owner #1274 asks for). That is a `Transport` change, so it belongs with B3-4 (#1272, #1274). With it, `consumed && transportRegistered` both hold in the commit step, and the commit tick's sync phase flips the join; the separate sync-only request goes for tick lands (#1328's acceptance 1–3).

Red first:
- `flipWaitsForRegistration` (parent row d): the transport's answer held at `registrationTransportAnswered`; a sync phase in the hold doesn't flip the join; the answer's turn input flips it at the next sync.
- `onJoinTargetedEventSurvivesHeldKeeperResult` (parent row d): exactly one delivery, after firstSync, with a sync during the hold.
- The inbound drain's ticket: a frame deferred before a takeover isn't dispatched after it (the drain's ticket ended), with the drain held between two frames.
- The router's answer: a flip timeout and a supersede each answered once, with no router task left (`pendingFlipWaits` gone; a census row that no `Task {` in `LandRouter.swift` awaits a flip).
- Review (rev 0.1): the transport's answer is a turn input re-validated under the session's ticket in its own step; a row holds the answer past a takeover of the session and expects it dropped.

### 2.4 B3-3d: the keeper join as a request before the commit, with its compensation (rows d and f)

The start and end chains become one join chain: session lane → `keeperJoin` (a `.prepare` link whose request is the keeper join, carrying the router's attempt number and the void flag) → `compensate` → `bind` (the commit) → its outbox. Row f as the parent has it:
- the void flag, set by the disconnect's control step, by `keeperJoin`'s deadline (`handleAbandoned`) and by the teardown; the keeper reads it before its first destructive step (the intake's takeover kick, the resolve link, the admission);
- `compensate` evaluates `bind`'s validate in the result's step and files `leaveEntry(P, generation)` when `bind` would refuse an inserted entry;
- a late result (`handleLateResult`) files the same leave;
- one effective leave per inserted entry, counted by OnLeave applications.

This replaces the end chain's hand-written `leaveGeneration` filings. It is the largest slice and the one with the keeper-side change (the void flag in the keeper's join flow), so it goes last, after F1 settles the join flow's shape on the keeper.

Red first (rev 0.1, Review: the flag is read before every destructive step, so one row sets it between the intake's supersede and the resolve link, and expects no reservation and no insert): the parent's B3-2 list that wasn't built: `disconnectDuringKeeperJoinAfterInsertLeavesOnce` (one keeper leave, not two), `teardownWithKeeperJoinHeldAfterInsert`, `voidBeforeKickSparesIncumbent` (a voided join doesn't kick), and `lateResultFilesOneLeave`.

## 3. Questions

- **Q1. The not-in-turn path: fence it (B3-3a, B3-3b), or retire it?** With the maintainer (rev 0.1). Review recommends retiring: no production join takes the path (every `LandManager` keeper is attached; the only other `storedSyncsInTurn == false` is the released stand-in, whose join is refused), so its reach is tests, the two benchmarks and LR:1214–1235; B3-3a and B3-3b are then skipped, and #1322 stays open, labelled as reaching an unattached adapter only. Rev 0 recommended: fence it in B3-3, retire it in its own change after. Retiring means every join completes in turn: `performJoin` without a JoinResponse builder builds the default frame, an adapter that joins must be attached, and `syncStateForNewPlayer` (public) is deprecated, then removed with B3-4's public changes. P2 counts what that touches: 54 `performJoin` calls without `joinResponse:` in 31 files, and 55 `syncStateForNewPlayer` calls in 32 files, Examples' benchmarks included. With the path retired, #1322 closes by removal (no fallback admission) and A20–A23 go; B3-3a and B3-3b would be skipped. That is a test-and-example migration the size of an M batch, with a public deprecation, so it shouldn't ride in a core slice.
- **Q2 (only if Q1 is "fence"). #1322's fence: a nonisolated keeper read (§2.1), or the adapter's row c marks?** *Recommended: the keeper read.* Row c's marks (`AdapterMachine.entryMarks`) are raised by the keeper's notices, which reach an attached adapter only; #1322's reach is the unattached adapter and the keeper with `storedSyncsInTurn == false`, where no notice comes. The read needs a lock-guarded per-player issue on the keeper (A1).
- **Q3, decided (Review, rev 0.1): the mailbox read.** The router answers from `JoinAttemptEnd` in its own segment. The alternative was the adapter sending the flip's failure frames itself. The adapter has the JoinResponse builder but not the router's request bookkeeping (`requestID`, the refused-session set, the phase). The mailbox keeps those in the router.

## 4. Out of scope, with owners

- #1328's close: the transport's map write in the step (B3-4, with #1274).
- #1272 (a registration whose connection ended before its bind), #1274 (the mapping's owner): B3-4.
- #1266 (a fenced act as a framework type): a design question; B3-3's new fences use `sessionTickets.ifCurrent` and the flow's fenced acts as today.
- Actions (B4), the freeze's control (B5).

## 5. Assumptions

- **A1.** The keeper's per-player entry issue (D55) can be read nonisolated under a lock, at the cost of one lock per bind. P1 checks where the table lives and what guards it.
- **A2.** The shared executor stays for live keepers (`unownedExecutor`). If a keeper and its adapter ever run on different executors, the in-step admission and bind (§2.3) need the parent's mail form (row d).

## Pull requests

1. **B3-3a** (full track): #1322's fence, red first.
2. **B3-3b** (full track): A20–A23 fenced by the ticket, red first.
3. **B3-3c** (full track): bind in the admission step, the inbound chain, `awaitFlip` gone, red first. Sets up #1328.
4. **B3-3d** (full track): one join chain with `keeperJoin`, `compensate` and the void flag, red first. After F1, and after B3-3c.

With Q1 answered "retire", 1 and 2 are replaced by the retirement's migration, and #1322 closes with it.

#546 stays open. #1322 stays open until B3-3a (or the retirement) merges. #1328 stays open until B3-4.

## Probes

Probes: `Notes/plans/probes/2026-12-11-b3-3-flip-and-initial-sync/P2-not-in-turn-reach.py` (`P2-not-in-turn-reach.out`), the not-in-turn path's reach at origin/main `8e34477f`, read with `git grep` and a call-extent scan (no build). `performJoin(` calls in Sources, Tests and Examples: 12 pass `joinResponse:`, 54 don't, in 31 files. `syncStateForNewPlayer(` calls outside `TransportAdapter.swift` and the benchmark handle: 55 in 32 files, among them `Examples/GameDemo/Sources/EncodingBenchmark`, `Sources/SwiftStateTreeBenchmarks` and the router. `bridge`, `voidFlag` and `compensate` in `Sources/SwiftStateTreeTransport`: none.

Probes: none — A1 is an assumption, not yet probed: P1 (where the keeper's per-player entry issue lives and whether a lock guards it) is read before B3-3a is cut, and B3-3a's red row is its run.

The remaining claims are code readings at `8e34477f`, cited by line: the two paths' split at the admission (TA:2652), the in-step admission (LKT:22), the flip's readiness (TA:653) and site (TA:2404), the end chain's links and its `requestJoinSyncTurn` after the act (Flows, `joinEnd`), `awaitFlip` (LR:1570), the router's not-in-turn answer (LR:1214–1235), `storedSyncsInTurn` (KeeperMachine:2122, KeeperTurnSide:332), the inbound drain task (TA:609).

Probes: none — rev 0.1 records Review's decisions and two notes for the pull requests; Review's premise for Q1 (no production join takes the not-in-turn path) is its code reading, not a new run.
