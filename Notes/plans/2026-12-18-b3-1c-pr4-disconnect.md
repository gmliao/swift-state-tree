# B3-1c PR 4: the disconnect decides in `detach` and owes `.keeperLeave`; its lanes stay held until `.leaveCompleted` (#546)

Status: open · rev 0.2 · plan only. Rev 0.1 records Main's answer to Q4; rev 0.2 folds Review's NOT YET (the flip timer's arm, Q1–Q3; see Rev 0.2 below).

- **Base:** main `66b52bfec`.
- **Spec:** v6.14 §2 "disconnect (PR 4)": arm 2 of P3, S2, S4, K1–K7, rows D1–D7 and D10–D13, and DI-8 (`origin/plan/b31c-v6` @ `c5748d0a8`). Also #546's design inputs D8 and D9 (issuecomment-7826691206).
- **Built on:** the plans of PR 1 (#1698 rev 0.2), PR 2 (#1699 rev 0.2) and PR 3 (#1703 rev 0.1), as written.
- **Line references:** at `66b52bfec` (P1) unless marked. `TA` = `Sources/SwiftStateTreeTransport/TransportAdapter.swift`, `F` = `TransportAdapter+Flows.swift`, `M` = `AdapterMachine+Membership.swift`, `AM` = `AdapterMachine.swift`, `ACT` = `AdapterMachine+Actions.swift`, `LR` = `LandRouter.swift`.

The spec fixes the shape:
- `detach` becomes the commit link (validate/apply, `commits:`), and the `keeperLeave` link goes;
- the apply ends the session's model state, moves both lanes to a `leaving(ticket)` owner, marks the session's actions `connectionEnded`, and owes the handle cancel, `.discardHeld` and `.keeperLeave(plan, ticket)`;
- `.keeperLeave`'s task makes three calls in order: the `disconnectEnds` entry, the never-throwing keeper leave, and the `leaveCompleted` entry;
- `.leaveCompleted`'s step logs, re-reads membership (G6), owes the last-session clears and hands the lanes on;
- no mail credit; the flow ends at the commit.

This plan settles for Review:
- what `onDisconnect`'s callers wait for now that the flow ends at the commit (D5, Q1);
- the apply's split between model writes and owed host work, by line;
- the lane owner's enum and each reader of `owner`;
- where the `queued` lane link's hold goes, since its last user leaves here (K6);
- the host-work identity for the leave task (K7, DI-8);
- the sites, the seams, the rows and their mutants.

## Dependencies

| Dependency | What PR 4 uses | State |
|---|---|---|
| 0a (#1694) | `Turn.owe`, `runOwed` at an entry's end, C5 | GO, being merged |
| 0b (#1700) | `AdapterMachine.Owed`, `runOwed`, the command-task lint (C8 declarations), `JoinWaiter.prepare(outcome) -> (arm, notify)` | in review |
| flow-commit-owes (#1701) | the frameless owing `.validate(… commits:)` overload | draft |
| PR 1 (#1698 rev 0.2) | in the model: membership (K1: the coordinator's state, its writers as model functions), `connectionGenerations`, `ended`, `tickets`, `inboundClosed` (K4), `joining`, `routerAnswerOwed`, `joinAttempts`, `memberJoinAttempts`; the model function `sessions.detach(session, client, generation)` (PR 1's §4 condition 2, whose answer is today's `LeavePlan` facts plus the player's version before the invalidate, K2) and `sessions.releaseSlotIfLast(player, ending:)` | plan merged |
| PR 2 (#1699 rev 0.2) | the flipTimeout flow off the `queued` hold's other user | plan merged |
| PR 3 (#1703 rev 0.1) | `joinAttemptHosts[startKey].handle` (the cancel's target); the answered-entry pattern for a command's task; the completion-made-in-the-arm ordering argument (PR 3 D5, J16) | plan in review |
| #1692 (merged) | `HostWork` by identity | on main |
| K7 (DI-8) | the leave task's `HostWork` identity, wired the way PR 3's D4 wires the join answer's | PR 4's first commit (Q4, D9) |

## D1. The links

`laneLinks` (session and land lanes) → `.validate("detach", … commits: .cancelContract)` (owing) → exits.

**Deleted:**
- the `detach` prepare's worker (F:252–259), with its `.disconnectBeforeDetach` hold and its act `disconnectDetach`;
- the `keeperLeave` link (F:261–264): its worker's keeper leave and its act `disconnectClear`.

**Kept:** `.onDrain`, `.unsuperseded()`, `.onCancelled` and `.onFailure` (F:265–270), and `.acquires(session, land)`.

No prepare reads anything outside the model: every fact `disconnectDetach` reads (TA:1659–1717) is in the model after PR 1, except the dropped-event count (K2, D3) and the handle (D3).

## D2. The validate

Accepts in every case: a disconnect never refuses (the caller ignores refusals, `_onDisconnectImpl` TA:1590). It decides which plan the apply runs, the way `disconnectDetach` does today:

| # | Today (TA) | The validate's verdict |
|---|---|---|
| 1 | `item.clientID == nil` (F:255) | `.accept(.none)` |
| 2 | a later connection took over: `connectionGenerations[session] != generation` (1663) | `.accept(.none)` |
| 3 | no registered generation, and a later connection's join record is live, or older (1671–1672) | `.accept(.none)` |
| 4 | otherwise | `.accept(.detach)` |

`.none` writes nothing and owes nothing. The flow exits at the commit, and the engine frees the lanes (the item still owns them). That matches today, where a `none` plan's `keeperLeave` worker returns `false` at once.

## D3. The apply, for `.detach`

The apply runs in the commit's step through PR 1's model functions, with no `Turn`. In today's order (TA:1673–1717 and `endSessionOwnState`, 1614–1636):

| Today (TA) | Model write in the apply | Owed host work (in the plan, run by the command) |
|---|---|---|
| 1673 `incrementDisconnects` | — | K3: `plan.counters.disconnects = 1` |
| 1681–1687 the in-flight attempt: `left = true`, and for a `started` record `handle?.cancel()` | `joinAttempts[session].left = true` | `.cancelJoin(startKey)`: the handle lives in `joinAttemptHosts` (PR 3 D3) |
| 1690–1692 `memberEntry` | read into the plan | — |
| 1617–1619 `connectionGenerations`, `ended`, `memberJoinAttempts` | removed or inserted | — |
| 1621 `routerAnswerOwed` | removed | — |
| 1622 `failInTurnJoin(…, .disconnected, removeRecord: true)` | PR 1's model part (the joining record, the router's answer, the ticket, the membership's joined player, the slot release) | `.discardHeld(session, includingQueued: true)` (TA:2263) and the waiter's resolve via 0b's `prepare(.failure(.disconnected))` (Q2). `prepare` returns `(arm, notify)`: `notify` runs in `runOwed`, and the arm, the waiter's live `.flipTimer(arm)` key, goes in the plan (`plan.flipArm`) and is ended in `disconnectEnds`' step (D4). Today `resolve` ends it with `coreSend(.cancelFlipTimeout(arm))` (TA:789–795); neither the apply (no `Turn`) nor `runOwed` (C5) can |
| 1700–1707 the unbind: the player read, the player's version (K2), `invalidateMembership`, `unregisterSession` | model functions (K1) | K2: `plan.playerVersion`; the command counts `droppedPlayerEvents` with `pendingEventManager` against that version, and the log in `.leaveCompleted` reads it |
| 1627 `endInboundQueue` | `endInboundQueue(session)` (AdapterMachine+Inbound.swift:141) | K3: its dropped count goes in `plan.counters` |
| 1628 `inboundClosedSessions.remove` | `inboundClosed.remove` (K4) | — |
| 1629 `sessionTickets.end` | `tickets.end` | — |
| 1630 `lagQuery(.lagEnd)` | the lag map's remove (AdapterMachine+Lag.swift:92–93) | — |
| 1631 `lagQuery(.actionsEnd)` | S2: `actions[id].connectionEnded = true` for each of the session's actions; no `turn.end` (no `Turn` in an apply) | the retire runs in `disconnectEnds` (D4) |

**For a joined player:**
- `nextLeaveTicket += 1`;
- the session lane's and `.membership`'s owner becomes `.leaving(ticket)` (D6);
- the apply owes `.keeperLeave(plan, ticket)`.

**For a session that wasn't joined** (no player): no ticket, and the lanes free at the exit. Today's "was not joined" log moves to the command. When the apply still has keys to end (a `plan.flipArm`, or an awaiting action marked `connectionEnded`), it owes `.endSessionKeys(session, arm)`. Its arm opens a `HostWork` identity and launches one task, whose one await is the same `disconnectEnds(session, arm)` entry (D4).

`#1069 r1`'s order (unbind before any mailbox-taking query) holds by construction: the unbind and the rest are one step (K1).

The order of the owes:
1. `.cancelJoin`;
2. `.discardHeld`, then the waiter's `notify`;
3. `.keeperLeave` (or `.endSessionKeys` for a session that wasn't joined).

`runOwed` runs them in that order. Today's order is the same: the cancel, then the discard inside `failInTurnJoin`, then the leave after `detach` returns.

## D4. The command `.keeperLeave(plan, ticket)`

A new `AdapterMachine.Owed` case. Its arm in `runOwed` runs synchronously and enters no core (C5):
1. Open a `HostWork` identity for the ticket (K7) and create the leave's completion slot `leaveHosts[ticket]` (D5).
2. Add `plan.counters` to the host counters (K3). Count `droppedPlayerEvents` against `plan.playerVersion` (K2), and store it in `leaveHosts[ticket]`.
3. Launch one task that, in order:
   1. `await adapter.disconnectEnds(session, plan.flipArm)`: an answered entry, `.endSessionKeys(session, arm)`. Its step:
      - ends the flip timer, `if let arm, turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }`, as 0b's `.endSuperseded(…, arm:)` does (0b AdapterMachine.swift:581–582);
      - retires each of the session's actions that is marked `connectionEnded` and still awaiting (the `endActions` loop, ACT:97–104).
      
      It is stale-safe by its keys rather than by the ticket: an arm is ended only while live, and a reconnect's new actions aren't marked `connectionEnded`. The `actionsEnded` trace (TA:1632) moves here.
   2. `let outcome = await keeperLeaveOutcome(plan, keeper)`: today's `keeperLeave` (TA:1727–1748), wrapped so that it never throws. A keeper failure, `landClosed` and the task's cancellation each become a `LeaveOutcome`.
   3. `await adapter.leaveCompleted(ticket, outcome)`: an answered entry, `.leaveCompleted(ticket, outcome)`.
   
   Then it closes the `HostWork` identity.

**C8:**
- the task makes three awaits, in the order above;
- the arm's host writes are `leaveHosts`, the counters and the `HostWork` table;
- the arm launches one `Task`.

## D5. `.leaveCompleted`, and what the caller waits for

### The step
When `lanes.owner == .leaving(ticket)`, the step:
- logs the outcome (today's `disconnectClear` switch, TA:1752–1777);
- re-reads membership (G6): `sessions.releaseSlotIfLast(player, ending:)`. When the player had no session left, it owes `.clearPlayerCaches(player)`: the sync engine's cache, `perPlayerTables`, the stream clear and `initialSyncingPlayers` (TA:1643–1655's host part). Otherwise it logs "another session keeps it" with `droppedPlayerEvents` from `leaveHosts[ticket]`;
- releases both lanes (`owner = nil`, the freed lists) and runs `drainLanes` in its epilogue (M:265);
- resolves the completion: `leaveHosts.removeValue(ticket)?.notify` runs in `runOwed`.

A stale ticket releases nothing (D5 row). After the teardown it owes no clears and releases nothing (D12, K8). Its completion still resolves, so the caller returns.

### The caller
Today `_onDisconnectImpl` returns once the keeper's leave returned and the player's state was cleared (TA:1586–1589). P1 (j) lists the callers that depend on this:
- `LR:404–412`: the router counts the forward in flight, and a shutdown waits for it;
- `LR:595–596`: `leaveFinished()`, then the session's close;
- `LR:1213`, `LR:1712`: a stale admission's undo and the flip failure;
- the benchmark handle and `StepWorkload`;
- 114 test calls in 62 files.

**Proposal (Q1):** keep that contract. `_onDisconnectImpl` gets the ticket in the commit's reply (`flowReply`), then awaits `leaveHosts[ticket]`'s completion.
- The wait is the caller's, after its reply. It is not a wait inside the flow, so rule 6 holds.
- The completion exists before the caller resumes: `runOwed` creates it at the commit entry's hand-off, and the caller runs on the adapter's actor after that entry ends (PR 3's D5 argument).
- A `.none` plan has no ticket, and the caller returns at once, as today.
- `_onDisconnectImpl` writes nothing after the await: it returns, or logs the commit's failure as today (TA:1598–1603). It has the same shape as M3's `landDidFail` (#1696), where the caller awaits a completion after its reply.
- Mutant: create the slot in the task → the caller finds none and returns early (row D14 red).

## D6. The lanes

- **The owner:** `MembershipLane.owner: UInt64?` (M:121) becomes `LaneOwner?`, an enum: `.item(UInt64)` or `.leaving(UInt64)`.
- **Its readers, each adapted:**
  - `isFree` (M:127);
  - `takeOrQueueSessionLane` / `takeOrQueueLandLane` (M:205–227) and their asserts;
  - `ownsLanes` (M:232): `.item(item.id)`;
  - `releaseMembershipLane` (M:239): frees only `.item(item.id)`; a `.leaving` owner isn't the exiting item's, so the exit removes nothing;
  - `drainLanes` (M:265): hands a lane on only when `owner == nil`;
  - `checkLanesDrained`;
  - the snapshot (`MembershipLanesSnapshot`, M:131), which gains the leaving owners for tests.
- **The prune** (M:297) prunes instances, not owners, and is unchanged.
- **The core's end** (land failure, the adapter's teardown) clears every `.leaving` owner in its end step. The parked waiters end with the core, as today.
- **The membership epoch** (`endMembershipEpoch`, M:197) doesn't touch a `.leaving` owner: the teardown doesn't end disconnects. The owner's own completion releases it.

## D7. The `queued` hold, and the other seams (K5, K6)

- **`.disconnectBeforeDetach`:** 4 uses in 2 files (P1 (i)). They move to 0b's hold at the `runOwed` hand-off, before `.keeperLeave`'s arm runs, or to a hold in the task before `disconnectEnds` (a new `HoldPoint`, `.leaveTaskStarted`). The code PR lists each use with its new point.
- **The `queued` lane link's `holds.at`:**
  - it is the last LinkWorkerAwaitLint entry this PR removes (P1 (k): `removedBy` "PR 2 and PR 4 … the later one removes it");
  - its seam `.membershipQueued` has 23 uses in 9 test files (P1 (i)), in the join, flip-timeout and disconnect suites;
  - **The replacement (Q3):** an event-driven `waitForSettle` on the lane snapshot. The check reads the item's place in the lanes and answers when it shows; `within:` is only a hang guard, never the signal. It is re-checked at each settle check, so no timing decides it.
  - **Uses where the hold stopped an item that would otherwise run** (a closed gate; P2). Each gets its own hold, or is shown to need none:

    | Use | What the hold stopped | After PR 4 |
    |---|---|---|
    | DifferentialHarnessHooksTests.swift:257 | B's leave, before A's leave was released, to force B before A | none needed: wait until B's place shows, then open `gateA`; A's leave queues behind B's |
    | TransportAdapterDisconnectOwnershipTests.swift:124 | S2's start, while the disconnect's keeper leave is held | none needed: the start parks at its session lane behind the disconnect's `.leaving` owner (D6); wait for its place |
    | TransportAdapterRegisterSessionTests.swift:357 | a join start with its place, before its gate (the teardown's walk ends it) | its own hold: a predecessor. A disconnect of an earlier connection under the ID, held at `TransportAdapterHoldPoint.leaveTaskStarted` (D7's new seam, in `.keeperLeave`'s task before `disconnectEnds`), owns the lane as `.leaving`. So the start parks at its gate with its place: wait for the place, then run the teardown, then open the hold |
    | TransportAdapterRegisterSessionTests.swift:639 | the same, for the teardown's sweep before the commit | the same predecessor hold, at `.leaveTaskStarted` |

  - **The other uses only observe** (an open gate that counts arrivals), and become the snapshot wait:
    - HeldLeaveResolverLaneTests:104;
    - InitializeResolversLandFailureHostedTests:66;
    - JoinEndChainTests:497, 624;
    - LandRouterJoinTimeoutTests:520;
    - TakeoverRetiresOldSessionTests:683;
    - RegisterSession's `queuedSignal` helper (:150, 9 callers) and :902's arrival count;
    - DiffScenarios' `.observe`/`.reach` steps (:174–176, 223–225, 432–444), which get a lane-place step in the differential vocabulary.
  - The code PR lists each use with its new wait.
- **The implicit-order sweep** (`sst-core-change` step 4) covers the moved order. The leave and the clear now run after the flow's commit, in a task. Rows that read keeper state right after a disconnect's flow (not its caller) now wait on the completion.

## D8. Sites that change

| Site | Today | After PR 4 |
|---|---|---|
| F:250–272 `disconnect` | `detach` prepare (hold, act) + `keeperLeave` commit (keeper leave, act) | `detach` as the owing commit (D2, D3) |
| F:45–55, TA:1659–1717 `disconnectDetach` (ACT) | the checks and the session's end | deleted: the checks go to the validate, the writes to the apply, the host part to the owes |
| F:52, TA:1752–1793 `disconnectClear` (ACT) | the log and the last-session clear | deleted: the log and G6 go to `.leaveCompleted`, the caches to `.clearPlayerCaches` |
| TA:1614–1636 `endSessionOwnState` | shared by the disconnect and a join's end (#1097) | its model part becomes a model function both callers use; the join's end (TA:3831's caller) keeps its own segment |
| TA:1727–1748 `keeperLeave` | static, throws into a value | `keeperLeaveOutcome`, used by the task |
| TA:1590–1605 `_onDisconnectImpl` | returns at the flow's end | awaits the leave's completion (D5) |
| M:120–128 `MembershipLane` | `owner: UInt64?` | `LaneOwner?` (D6) |
| `AdapterMachine.Owed` | 0b's, PR 3's | + `.keeperLeave`, `.cancelJoin`, `.discardHeld`, `.clearPlayerCaches` |
| ActFreezeLint | `== 4` (after PR 3) | `== 2` |
| LinkWorkerAwaitLint | 8 | 3: `detach` ×2, `keeperLeave` ×2, `queued` (P1 (k)) |

## D9. K7: the leave task's host work (PR 4's first commit)

- **What the commit adds:**
  - a `HostWorkCategory` for the leave (`leave`), beside PR 3's join-answer category;
  - the open/close pair the `.keeperLeave` arm uses (D4 step 1 and the task's end), through the same adapter helper PR 3's D4 adds;
  - `hasBackgroundWork` and `settle()` read it through #1692's counts.
- **Its rows:**
  - D13: `settle()` waits while a leave is held between `disconnectEnds` and `leaveCompleted`, and returns after `leaveCompleted`;
  - D13b: every exit of the task (success, a keeper failure, `landClosed`, a cancel) closes the identity once.
  - Mutant: close the identity before `leaveCompleted` → D13 red (settle returns early).
- **No conflict with PR 1–3:** the commit touches `HostWork.swift`'s category list and the adapter's helper from PR 3. No code that exists before PR 4 changes: the task it counts is new in PR 4.
  - The one shared piece is the helper. PR 3 adds it, and PR 4 opens after PR 3 merges.
  - So this isn't a #1665 slice (Q4). The commit comes first, and D13 goes red until D4's task exists. The commit carries D13b on a stub task, and D13 turns on with D4.

## Rows

The spec's rows D1–D7, D10–D13, each with its spec mutant, plus:

| Row | Observation | Mutant (red) |
|---|---|---|
| D14 (D5) | `onDisconnect` returns only after `OnLeave` ran and the player's last-session clear did (a hold before `leaveCompleted`; the caller hasn't returned) | create the completion in the task, or resolve it at the commit |
| D15 (K2) | a player with queued `.player` events disconnects while another session of the player stays; the log's `droppedPlayerEvents` equals the count before the invalidate | count after the apply's invalidate → 0 |
| D16 (K3) | the disconnect counter and the inbound end's dropped count reach the host counters once per disconnect | drop `plan.counters` |
| D17 (D2) | the `.none` verdicts (no client, a takeover, an older connection) write nothing, owe nothing, free the lanes at the exit, and the caller returns at once | owe `.keeperLeave` for `.none` → a keeper leave runs |
| D19 (the arm) | a joining session (its flip timer armed) disconnects, joined and not joined: after the disconnect no `.flipTimer` key is live (the timers at baseline), and `harnessSettle` (AdapterTestPort.swift:40–47) settles before the flip deadline | drop the arm (don't end it in `disconnectEnds`) → a live `.flipTimer` until the deadline; the settle waits (red under the row's bound) |
| D18 (D6) | the land failure while a `.leaving` owner holds the lanes: the core's end clears it, and the queued reconnect's chain ends with the core | skip the clear → the snapshot keeps the owner |
| X1 | ActFreezeLint 2; LinkWorkerAwaitLint 3; 0b's lint lists `.keeperLeave`'s three awaits | the lints' own |

Mutants are source mutants for the cloud kit, listed in the code PR's body. Exit tests run in CI and the cloud.

## MUST NOT

- No await between the decision and its effects in the flow: the flow ends at the commit. The caller's wait for the completion is outside the flow.
- No mail credit on the disconnect path (S4). Both completions are answered entries.
- No core entry from `runOwed`'s arms. The task's entries come after the hand-off (C5).
- `.keeperLeave`'s task must not throw past its wrapper: every exit reaches `leaveCompleted` (D2 row).
- Don't release the lanes at the flow's exit for a joined player (arm 1 changes what clients see, P3).

## Pull requests

| PR | Carries | Exit |
|---|---|---|
| B3-1c PR 4. One PR, in commits: D9 (K7's `HostWork` wiring, first, with its own rows); D6 (the owner enum); D3 + D2 (the commit); D4 + D5 (the command, the completion, the caller); D7 (the seams, the `queued` hold); D8's pins; the sweep's row fixes | D1–D8; rows D1–D7, D10–D18, X1 | rows green on the Mac and in CI; mutants red in the cloud; ActFreezeLint 2, LinkWorkerAwaitLint 3 |

It opens after PR 3 merges.

## Open questions

- **Q1: answered by Review.** Keep the contract: the caller awaits the completion after its reply, like M3's `landDidFail` (#1696), and `_onDisconnectImpl` writes nothing after the await (D5).
- **Q2: answered by Review.** Reuse 0b's `prepare`/`notify`, with the arm carried in the plan and ended in `disconnectEnds`' step (D3, D4).
- **Q3: answered by Review.** An event-driven `waitForSettle` on the lane snapshot (`within:` only as a hang guard). The uses where the hold stopped an item are listed, each with its own hold or shown to need none (D7).
- **Q4: answered by Main.** K7's wiring is PR 4's first commit, with its own commit and rows (D9). A separate #1665 slice only if that commit had to touch code that exists before PR 4 and that PR 1–3 would conflict with. It doesn't (D9).

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P1-disconnect-sites.sh` (`.out`), `git grep` at main `66b52bfec`, no build. Its sections:
  - (a) the flow's links, the hold, the acts and the keeper leave;
  - (b) the caller and the acts;
  - (c) `detach`'s guards and writes, each line D3's table cites;
  - (d) the session's ends on the core, and which needs a `Turn`;
  - (e) the lanes: the owner, the exit's release, the handoff, the prune, the epoch;
  - (f) `LeavePlan` and the keeper port's leaves;
  - (g) the waiter's resolve;
  - (h) the pins and the lint entries;
  - (i) the seams' users;
  - (j) the callers that await `onDisconnect`;
  - (k) the lint entries by PR.
- **Verified by P1:**
  - D2's checks;
  - D3's table rows and their lines;
  - D6's readers of `owner`;
  - D7's counts (4 and 23 uses);
  - D8's pins: 4 LinkWorkerAwaitLint entries name PR 4, plus the shared `queued` one, which makes 8 → 3;
  - D5's caller list.
- **Assumptions**, each with the row or question that checks it:
  - PR 1's model functions `sessions.detach` and `sessions.releaseSlotIfLast` exist as #1698 rev 0.2 names them;
  - the completion exists when the caller resumes (D14);
  - 0b's waiter split takes `.disconnected` (Q2).

Probes: P1 — rev 0: a git grep census at main `66b52bfec` (`P1-disconnect-sites.sh`, output `P1-disconnect-sites.out`); no build (the plan changes documentation only).

Probes: none — rev 0.1 records Main's answer to Q4 and places K7's wiring (D9); no new source fact.

## Rev 0.1 (Main on Q4)

| Point | Change |
|---|---|
| Q4 | Answered by Main: K7's `HostWork` wiring is PR 4's first commit, with its own rows (D9: D13b on a stub task; D13 turns on with D4). Not a #1665 slice: it touches no code that exists before PR 4 |

Probes: P2 — rev 0.2: the `.membershipQueued` uses at main `66b52bfec` (`Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P2-queued-hold-uses.sh`, output `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P2-queued-hold-uses.out`: each use, and whether its gate is opened just before; :78, :145 and :350 are doc comments; DiffScenarios' `.observe` installs a counting gate) to sort them into stops (a closed gate) and observations (an open gate); D7's tables. Review's facts (TA:789–795, 0b's `.endSuperseded`, AdapterTestPort.swift:40–47) are cited by line.

## Rev 0.2 (Review's NOT YET)

| Point | Change |
|---|---|
| Must-fix: the flip timer arm (Review :74) | `prepare` returns the arm. The plan carries it (`plan.flipArm`), and `disconnectEnds`' step ends `.flipTimer(arm)` while live, as 0b's `.endSuperseded(…, arm:)` does. A session that wasn't joined but has keys to end owes `.endSessionKeys`, whose task makes the same entry (D3, D4). Row D19: the timers at baseline, the settle before the deadline; mutant: drop the arm |
| Q1 | Keep the contract (like `landDidFail`, #1696); `_onDisconnectImpl` writes nothing after the await (D5) |
| Q2 | Reuse `prepare`/`notify` with the arm (D3) |
| Q3 | An event-driven `waitForSettle` on the lane snapshot. The 4 stopping uses each get their own hold or none; the rest are observations (D7) |

Probes: none — rev 0.2's nit names the seam that holds the predecessor's leave (`.leaveTaskStarted`, already D7's); no new source fact.
