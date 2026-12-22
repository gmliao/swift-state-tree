# Who decides: the authority map, and cut 1's inventory (#546)

Status: open · revision 0.4.6 (W1–W5 gate 1c-flip, not 1c: 1c is split, #1766) · revision 0.4.5 (1c's list: the adapter's settle reads `hasReleasedInput`, with Q3's row) · revision 0.4.4 (1c-0 narrowed to the budget's expiry, B1; the attempt's one writer moves to 1c) · revision 0.4.3 (the maintainer, 2026-12-22: the join's message uses the never-refused post) · revision 0.4.2 (Review on 0.4.1: A1's record when the rejoin succeeds, with its row; the 1c-flip reference; §6.1's ordinary post, Main) · revision 0.4.1 (Review on 0.4: the record becomes the member's after a success, the bound of two records, row 5e; calls the default in 1c, 1c-flip its own pull request; the wrong-switch list W1–W5, P7) · revision 0.4 (Review's two rounds on 0.3: the attempt's state table, §5.3.1; joins on the never-refused post with its bound; the moved entry's match; the second core piece decided by the maintainer, who a flow answers, §6.2; 1c per land with 1d's deletion; P3 rerun at #1740's merge, P4 the gate's prototype run) · revision 0.3 (the maintainer's answers: Q4 wide, so the leave, the join and the cancel move together in cut 1; Q3, a never-refused end by designation, in Review's form; the scale, about 100 people in one room) · revision 0.2.2 (Q3's loss, probed: P2) · revision 0.2.1 (G1's wording: what a leave's success means) · revision 0.2 (cut 1's implementer's six gaps, with Review's rulings: `.membership` goes in cut 1, the settle cover moves at the accept, the reply on a tick land, the `.leave` hold, unbound sessions under Q4, the anchors after #1740; Q3's points from Review; the pull request order) · revision 0.1 (Review r0 on #1746: B6's clear by generation, R-O3's identity field, the probes' summary, the guide's case for facts; its points on cut 1's scope and on a fact that can't be posted wait for the maintainer, §6 Q3 and Q4) · revision 0 · read at main `d5ca3f8ae`, with the keeper-ordering rows of #1744. This plan changes documentation only: it adds the authority map below and folds the conversations guide (`Notes/design/conversations.md`) in with its authority rules. It is guidance: no lint and no registry check (the maintainer, #546 comment 7904675816: "only the enforcing harness waits for" #1734). Cut 1's code follows `2026-12-21-adapter-keeper-conversations.md`; the `path:line` of cut 1's reference implementation stays `TODO(cut 1)` in the guide.

## 1. Decision and scope

- **The keeper becomes the sole owner of membership decisions in cut 1** (the maintainer, #546 comment 7904445023). The adapter reports facts (a session ended; a session asks to join a player) as inputs posted to the keeper's mailbox with a reply credit. The disconnect decides on its session lane alone. The gate before cut 1's code is two probes: the keeper alone keeps a same-player join behind its leave, and keeps two leaves in order, with no adapter lane.
- **The authority map and the boundary rules go into the conversations guide with cut 1's plan; only the enforcing harness waits for #1734** (comment 7904675816). That harness, a registry of conversations each naming its authority, and a lint that every cross-machine exchange has a row, is out of scope.
- **Cut 1 is the wide scope** (the maintainer, 2026-12-22, Q4): the leave, the join and its cancel move together, so no release of main has a leave by mail beside a join by Task (§5.3). A fact can't be refused: the turn core gets a designated never-refused end (Q3, §6.1). The target scale is about 100 people in one room.
- **Out of scope:** the code of cut 1 (this plan designs it; its pull requests are §5.9); #334's grace period, which comes after cut 1; the issues this census found outside membership (§4), each of which is filed or noted, not fixed here.

## 2. The rules (into the guide)

The guide's new section "Who decides: authority" states five rules and a five-step boundary check. In short:
1. One writer per fact. A lock-shared object that two machines write has no writer.
2. A decision goes to the machine that holds its information. Move facts, don't split decisions.
3. An invariant lives inside one machine. Across machines it holds only eventually, through a conversation.
4. Connection-level stays in the adapter; land-level goes to the keeper. The adapter executes the keeper's decisions.
5. No client-side lock in place of the receiver's mailbox.

The boundary check: name the fact and its level; who observes it first; who holds the decision's information; which invariant it spans and whether all of it has one writer; how the result travels back. The guide's conversation table gets an **Authority** column (the decider, and the rule that puts the decision there; a reply's cell says the issuer only executes it).

Prior art, primary sources quoted in the guide: Thompson's Single Writer Principle; GRASP's Information Expert, in Wikipedia's wording (not a quotation of Larman); Vernon's "Effective Aggregate Design" (consistency boundaries, and eventual consistency outside them, quoting Evans); Cockburn's hexagonal architecture (the adapter converts; the application decides).

## 3. The authority map (main `d5ca3f8ae`)

Source census, P1. Paths are under `Sources/`; `TA` is `SwiftStateTreeTransport/TransportAdapter.swift`, `S` is `SwiftStateTreeTransport/AdapterMachine+Sessions.swift`, `R/` is `SwiftStateTree/Runtime/`. A ⚠ marks state with two writing machines, or a decision split across two.

### 3.1 State → its writer

| State | Level | Writer today | Copies, and how they're kept |
|---|---|---|---|
| keeper `players` (entries: client, last session, generation, router attempt) (`R/KeeperModel.swift:22`) | land | keeper steps only: insert `R/KeeperJoinFlow.swift:600`, a leave's removal `R/LandKeeper.swift:5321` | adapter `sessionsByPlayer` (`S:17`) and `admittedTickets` (`S:22`): posted notices, but only a leave posts `.removed` (`R/LandKeeper.swift:5324`); see §4 F2 |
| keeper drain flag (`R/LandKeeper.swift:421`) | land | keeper steps | read off-turn by the adapter, the manager and the server (nonisolated); the adapter's `landClosingLatch` (`TA:2090`) is a second copy |
| ⚠ `JoinAttemptEnd` (`SwiftStateTreeTransport/JoinTimeout.swift:185`): ended, inserted, stage | land | **three machines**: the router marks it ended (`LandRouter.swift:434`); the keeper marks it inserted through a closure (`R/KeeperJoinFlow.swift:602` → `JoinTimeout.swift:201`); the adapter advances and expires it (`JoinTimeout.swift:233`) | none: it is shared |
| ⚠ the keeper's caller flag (`R/KeeperJoinTypes.swift:51`) | land | the facade's cancel (`R/KeeperOwner.swift:218`) and the adapter's `attemptEnded` closure (`TA:240`); the keeper only reads it | none: it is shared |
| ⚠ the adapter's `joining.consumed` | connection | a keeper callback into an adapter step (`TA:2476`) | — |
| ⚠ the adapter's output gate failure | land | the keeper's `closeOutputs` (`SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift:112`) and the adapter | a copy of the keeper's failure |
| keeper credits (`R/KeeperCredits.swift:69`) and the entry-notice sink's phase (`R/KeeperEntryNotices.swift:93`) | mailbox infrastructure | both sides, under one lock | by design: they are the mail channel itself, not a fact; see §4 F5 |
| adapter `.membership` land lane (`SwiftStateTreeTransport/AdapterMachine.swift:382`) | land-wide order | adapter steps | rule 5: a client-side lock for the keeper's mailbox; cut 1 removes it |
| adapter `ownEntryLeaves` (`TA:2620`) | land | adapter actor code, after an await, inside a Task | tracks keeper leaves in flight |
| adapter sessions, tickets, connection generations, handshake, lag, frames (`S:19–56`) | connection | adapter steps | the router's `sessionToBound` (`LandRouter.swift:1122`), guarded by a ticket |
| manager `lands` (`LandManager.swift:510`) | host | manager, with its single-flight | none |
| host lifecycle, path maps (`SwiftStateTreeNIO/NIOLandHost.swift:322`) | host | host, with `Lifecycle` | copied into the server at start |

### 3.2 Invariants → the states they span

| Invariant | States it spans | One writer? |
|---|---|---|
| A player is a member under exactly one live entry generation, and its sessions are the ones admitted under it | keeper `players`; adapter `sessionsByPlayer`, `admittedTickets`, `joinAttempts.state = .admitted(g)` | no: keeper and adapter (B1, B3, B6) |
| A join is either voided before its insert or inserted and then left; never both, never neither | `JoinAttemptEnd` (three writers), the keeper's caller flag, keeper `players` | no: three machines (B2, B4) |
| The newest session of a player wins; the older one is retired once | keeper `players[p].lastSessionID`; adapter `sessionsByPlayer`, its supersede | no: two deciders (B3) |
| No admission after the land ends | keeper drain flag; adapter `landClosingLatch`, output gate; router `isShuttingDown`, `closingEpochs`; manager `isShuttingDown` | no: four copies (B5) |
| A player's per-player state is cleared when its last session goes | adapter `sessionsByPlayer`; keeper `players` | no: the adapter decides from its copy (B6) |
| A land is published and destroyed once | manager `lands`, `creations` | yes |
| A session is bound to one land instance | router `sessionToBound`, its ticket | yes |

### 3.3 Decisions → the holder of their information

| Decision | Made today by | Its information is held by | Under cut 1 |
|---|---|---|---|
| Which leave to call on a disconnect (by generation, by identity, none) (`TA:1859`) | adapter | keeper (the entry and its generation) | keeper |
| Void a pending join (`TA:2770`, `R/LandKeeper.swift:473`) | ⚠ adapter, keeper and router | keeper (whether it inserted) | keeper |
| Newest wins: take over (`R/KeeperJoinFlow.swift:417`) and supersede (`TA:2528`) | ⚠ keeper and adapter | keeper (the entry) | keeper |
| Flip timeout (`SwiftStateTreeTransport/TransportAdapter+Flows.swift:24`) and the join budget (`LandRouter.swift:1316`) | adapter and router | the deadline is the adapter's; the join's fate is the keeper's | the timer fires in the adapter; the keeper decides the join's end |
| Admission after the land's end (`R/KeeperJoinFlow.swift:564`; `TA:2090`) | ⚠ keeper and adapter | keeper (drain) | keeper |
| Clear a player on its last session (`TA:1786`) | adapter | keeper (membership) | keeper; the adapter clears its caches on the reply |
| Destroy an empty land | keeper; the manager reacts (`TransportAdapter+LandKeeperTransport.swift:131`) | keeper | unchanged |
| Route and bind a session (`LandRouter.swift:1122`) | router | router | unchanged |

### 3.4 Inputs that cross two machines

The 2026-12-21 plan's census (S1–S6) lists the adapter→keeper sites. This census adds the other direction and the shared objects:
- keeper → adapter, synchronous port calls inside a keeper step: `retireSessionInStep` (`R/KeeperMachine.swift:2269`), `admitJoiningSessionInStep`, `noteJoinInputsConsumed`, `closeOutputs`. They run another machine's code inside a turn (`handler-principles.md` rule 7: "A command never runs another machine's turn"). They all stay port calls in cut 1, retire and admit included (§5.5, Review's ruling), and move in stage 5.
- the shared objects of §3.1 (⚠): `JoinAttemptEnd`, the caller flag, the `inserted` and `attemptEnded` closures. The join conversation (the 2026-12-21 plan's S2 and S3) removes them.

## 4. Findings outside cut 1

Noted here; none is fixed by this plan.
- **F1 (host, unverified).** `registerWithGenericReplay` writes the replay suffix and tick limit after an await (`SwiftStateTreeNIO/ReevaluationFeature.swift:174`), with no guard. A start in that window could copy stale values into the admin routes. Source reading only: a probe or an issue decides it.
- **F2 (keeper → adapter notice).** The keeper clears `players` without a `.removed` notice on a land failure, a stop, a failed initialization and the shutdown turn; only a leave posts one (`R/LandKeeper.swift:5324`). The adapter's mirror relies on the drain flag there. Cut 1 removes the mirror's use for membership decisions. Whether any adapter path still reads it after a failure is unverified.
- **F3 (keeper).** `noteSessionLeft` marks the session's attempts before the leave's own checks, so it marks them even when the leave is dropped. Unverified whether that's intended.
- **F4 (router).** The bind (`LandRouter.swift:1122`) doesn't recheck the land's drain after its awaits. A join bound after `endClosing` relies on the destroyed keeper refusing it, as a comment there documents.
- **F5 (mailbox infrastructure).** The keeper's credits and the entry-notice sink's phase have two writers under one lock. They are the mail channel itself, so rule 1 exempts them, and the guide should say so if a review finds it confusing.

## 5. Cut 1's inventory

One row per behaviour. Each shows today's split and cut 1's: the fact the adapter posts, the keeper's decision, the reply, and what the adapter executes. The `.membership` lane, the adapter's land-level copies used for these decisions, and the shared objects of §3.1 are what cut 1 removes. Names from #1740 (PR 4) such as `.leaving` and `pendingDisconnectTransfers` aren't on main; this table describes main.

| # | Behaviour | Today (main) | Fact up | The keeper's decision | Reply | The adapter's execution |
|---|---|---|---|---|---|---|
| B1 | Disconnect leave | the adapter's disconnect flow takes its session lane and `.membership`, then picks one of four keeper calls (`TA:1859`) and awaits it (`TA:1865`) | session S ended, with its identity (R-O3), bound or not, in the session's order (R-O1). It can't be refused: how it is guaranteed when no credit is free or the keeper's mailbox is full is §6 Q3, a turn-core gap | which entry to leave, and the land's `OnLeave` | left entry g, or nothing | unbind S, free its lane, clear its caches |
| B2 | Void a pending join | split three ways: the adapter cancels the handle (`TA:2770`); the keeper reads the shared caller flag (`R/KeeperJoinTypes.swift:51`) after a wake (`R/LandKeeper.swift:473`); the router marks the attempt ended (`LandRouter.swift:434`) | S ended, or cancelled, while join J is pending | void J if it isn't inserted; otherwise leave its entry | J voided, or J inserted then left g | drop J's record, answer the router |
| B3 | Newest wins | the keeper takes over at intake (`R/KeeperJoinFlow.swift:417`) and kicks through a port call in its step (`R/KeeperMachine.swift:2269`); the adapter also supersedes on its own (`TA:2528`) | S2 asks to join P | take over from S1 | retire S1 (its generation), admit S2: both stay port calls in the keeper's step in cut 1 (§5.5) | close S1 (4017 and the denial), clear its caches |
| B4 | Flip timeout | the adapter's timer and flow (`TransportAdapter+Flows.swift:24`); the router's budget (`LandRouter.swift:1316`); `JoinAttemptEnd.expire` decides void or timeout | J's flip deadline passed | end J: void it, or leave g if inserted | J failed: timeout | settle the waiter, drop held events, answer the router |
| B5 | Admission after the land's end | the keeper refuses a draining commit (`R/KeeperJoinFlow.swift:564`); the adapter answers from its own latch (`TA:2090`) | S asks to join | refuse: the land is ending | `landClosed` | send the denial; keep or close the socket |
| B6 | Last-session clear | the adapter decides from its own copy (`TA:1786`), re-reading P's sessions in the clearing segment (`TA:1787`), after an awaited leave | (B1's fact) | P has no session left: its entry of generation g is removed | P's entry g ended | clear by generation (below) |

### 5.1 Ordering requirements (the keeper-ordering probes)

The maintainer's gate before cut 1's code (#546 comment 7904445023) asked for probes that the keeper alone orders a player's joins and leaves. They ran as test rows O1–O3 at `e0236df97` (on `d5ca3f8ae`, dev Mac, debug), with no adapter and no transport attached, so no membership lane exists. All five rows passed:

```
✔ Test "O2c: a second leave of the same entry during the first adds no OnLeave" with 2 test cases passed after 0.028 seconds.
✔ Test "O2b: a second session's leave during the first leave voids that session's waiting join" with 2 test cases passed after 0.030 seconds.
✔ Test "O2a: the leaves of a player's two entries apply in order, each after its own join" with 2 test cases passed after 0.030 seconds.
✔ Test "O1: a same-player join submitted during that player's leave applies after its OnLeave" with 2 test cases passed after 0.031 seconds.
✔ Test "O3 (today's limit): a session's leave that arrives before its join doesn't stop the join" with 2 test cases passed after 0.034 seconds.
```

The rows are in #1744. They also ran under three mutants:
- With the join flow's takeover gate opened (its wait on a leave in flight removed), O1, O2a, O2b and O3 went red.
- With the commit's check removed as well, only O1 was run, and it went red.
- With `noteSessionLeft` removed, O2b went red. So with the calls arriving in order, the keeper keeps a same-player join behind that player's leave, and two leaves in order. Cut 1 rests on that, and on three requirements the probes add:

- **R-O1: each session's facts are posted in the order the adapter decided them (FIFO per session).** O3 shows the limit. A leave that arrives before its own join is counted `notFound` and lost. The join is then admitted, and the player stays with no session. (`noteSessionLeft` marks only attempts that are already there, `R/KeeperMembership.swift:83`.) The adapter's per-session lane keeps this order. No land-wide lane is needed.
- **R-O2: a leave's reply doesn't mean that earlier leaves have applied.** In O2b and O2c, a second leave made while the first is held in its `OnLeave` resolver is answered at once. Effects are ordered; replies are not. Nothing in cut 1 may read a reply as that signal.
- **R-O3: "session S ended" also covers a session that isn't bound yet.** Today the adapter makes no keeper call for it (`keeperLeave` returns when the plan has no player, `TA:1859`). The keeper never learns a connection generation. What it stores is the router attempt, `routerAttempt: UInt64?`, on the entry (`R/KeeperModel.swift:589`) and on the join attempt (`R/KeeperMembership.swift:65–72`). So the fact carries the session ID and the router attempt it was admitted or is joining under. The mark compares both. Today's `noteSessionLeft` compares the player and the session ID only (`R/KeeperMembership.swift:83`). The player can be left out.
  - A join without a router attempt (nil) carries nil. Its fact then matches on the session ID alone. That is safe only if no newer attempt can begin on the same session ID without a router attempt. **Assumption**, to be settled in cut 1's plan by a row.
  - Cut 1 gets a row for it: an old attempt's fact arrives after a new attempt began on the same session ID, and that attempt goes on.

**B6's clear, by generation.** Today `clearPlayerStateIfLastSession` re-reads P's sessions in the segment that clears (`TA:1787`), because a newer session can be there by then. In cut 1 that window grows. The reply is mail, while S2's admission can still run as a port call inside a keeper step, so the keeper can post "P's entry g ended" and then admit S2 before the adapter takes the mail. The rule:
- the reply names the entry generation g that ended;
- the adapter drops P's caches only when it has admitted nothing newer than g for P, re-read in the segment that takes the reply, as today;
- it keeps P's slot while a live join names P.
Row: hold the reply, admit S2 for P, then release the reply. S2's caches and slot stay.

### 5.2 Cut 1's rules (the implementer's gaps, with Review's rulings)

Code-1, as cut 1's implementer, restated cut 1 from revision 0.1 and found six gaps. Review ruled on each. Lines marked "#1740" are at #1740's head `8e3d2d459`, read by Code-1 and Review. They aren't on main yet, so P1 doesn't check them. Gap 6 asks for a new pass of the anchors once #1740 merges.

- **G1. What the leave's reply means.** On a tick land, the keeper answers the leave at its append, before its own `OnLeave` applies at the tick (`KeeperLeaveFlowAnswer.applied`, `R/KeeperLeaveFlow.swift:55`). On a tickless land it answers after the leave's input turn (`.awaitInputTurn`). What a success means (Code-1's wording): the keeper has finished deciding this leave. Either there was nothing to leave (no entry for the player, an entry another session took over, or a land with no `OnLeave`: `leaveBegin` answers `.done` at once, `R/LandKeeper.swift:5238–5335`; O2b and O2c show it for a missing entry), or the entry is gone and its `OnLeave` is settled as far as the land allows. On a tickless land, `OnLeave`'s input turn has ended. On a tick land, `OnLeave` is appended and applies at a later tick, in order, unless the land fails or ends first, which drops it and counts `onLeaveDropped` (existing row `droppedPendingLeaveCounts` in `KeeperLeaveFlowTests`). `landClosed` means the land was ending and the leave was dropped. With R-O2, a reply says nothing about earlier leaves. What the adapter may rely on in every case: the entry it named is no longer the player's entry. That, with its own re-read, is all B6's clear needs. Since the reply names the ended generation (B6), it also needs a "nothing left" case. B6's clear stays behind the leave's record: the recorded sync-stream clear must follow the leave's record. On #1740, the mutant K2-M2 cleared before the leave and broke 4 of 6 replay cases.
- **G2. The settle's cover moves at the accept** (Review's ruling). At every moment exactly one core's settle covers the leave:
  - in transit, the adapter is busy (its outstanding reply);
  - accepted, the keeper is busy through its flow, and the adapter is exempt;
  - replied, the adapter is busy until it takes the reply.

  Cut 1 replaces #1740 r3's guard with the reply count and splits D13 at the accept. Held before the accept, `settleNow == nil`. Held in the `OnLeave` resolver after it, the adapter's port may answer `.settled`, the keeper's settle is nil, and the fixture's settle doesn't return. Mutant: the keeper doesn't count the accepted leave. Before 1b, a probe of that last row: the fixture's settle, with an accepted request held.
- **G3. The `.leave` hold has no place on the posted path.** It sits in the facade (`R/KeeperOwner.swift:282`), which a posted request doesn't pass, and 9 test files use it. It moves into the leave flow, as its gate. That's the 2026-12-21 plan's Q-C: `ensureInitialized` and the `.leave` hold become the leave flow's gate. 1b gives it that place before those rows move.
- **G4. Unbound sessions, under Q4. Superseded by Q4's answer (wide):** the cancel flag leaves the adapter's path, an end is posted bound or not, and R-O3 is in cut 1 (§5.3). The text below is the narrow scope's, kept as the record. If Q4 keeps the join out of cut 1 (Review's and Code-1's recommendation), the join and the leave reach the keeper by two channels: `makeJoin`'s Task and the mailbox. There is no order between those. Cut 1 then keeps today's cancel flag for a pending join, and posts nothing for a session that isn't bound. R-O3's fact, its identity match and its row move to the join conversation, where both messages share one channel. B1's "bound or not" holds only if Q4 takes the join into cut 1.
- **G5. The land lane `.membership` goes in cut 1** (Review's ruling, which withdraws its earlier question). At #1740's head only two items take the land lane: the disconnect (`TransportAdapter+Flows.swift:243–261`, #1740) and the flip timeout (`:213–232`, #1740). A join start takes only its session's lane (`:268`, `:296`, #1740; on main too, since #546 B3-3d D1, `AdapterMachine+Membership.swift:16–19`). So the lane can go while joins still call the keeper directly. The flip timeout leaves it first (PR 1a), and then the disconnect leaves it (PR 1c). What remains until the join conversation is the shared cancel flag and `JoinAttemptEnd` (§3.1), not a lane.
- **G6. The anchors after #1740.** #1740 changes the disconnect's shape: the detach commits, the owed Task, the permanent end. B1, B2 and B6's `today` cells get a new pass at #1740's merge commit before 1c.

Two details for §6 Q3 and B6:
- Q3 in numbers: the keeper's core passes no `mailboxCapacity` (`R/LiveLandTurns.swift:274–276`), so its ordinary mail is capped at the default 8 (`SwiftStateTurns/TurnCore.swift:556`). Probed (P2, below), and the answer is yes: more than 8 can pile up, with no slow step needed.

  | Row | Posts | Refused | Highest queue |
  |---|---|---|---|
  | core: a receiver held in a step (`OwedActor`, capacity 8) | 9 | 1 (`ended s9`, never stepped) | 8 |
  | core control | 8 | 0 | 8 |
  | keeper, case 1: from one segment on the keeper's executor | 9 | 1 | 8 |
  | keeper, case 2b: a burst, each post its own segment on the keeper's executor, idle | 9 / 100 / 200 | 1 / 92 / 184 | 8 |
  | keeper, case 2b, with the executor held 200 ms (a slow step) | 9 / 100 / 200 | 1 / 92 / 192 | 8 |
  | keeper, case 2: the same burst from arbitrary threads, idle | 200 | 167 | 8 |

  The keeper's wake is a job queued behind the burst's jobs, so the keeper doesn't step between them. Limits: the posts are probe jobs, and `.relistEntries` stands in for the leave request, since `KeeperMail` has no leave case on main. They don't take the adapter's disconnect path, which cut 1 hasn't built. The real path may spread its posts more, so these counts show that a loss can happen, not how often.
- B6's rule has a run behind it: on #1740, the mutant K2-M1 cleared without the re-read and took the new session's sync cache.

**What stays in the adapter (connection-level):** the socket, its frames and close codes, the handshake, the flip timer's clock, lag, per-session caches. **What moves (land-level):** every decision in the "today" column that reads keeper facts. B4's timer stays in the adapter, since it measures the client's connection; what it ends is the keeper's call.

### 5.3 Cut 1 under the wide scope (Q4, the maintainer)

The maintainer chose the wide scope: the leave, the join and the cancel all move in cut 1, so no release of main has a leave by mail beside a join by Task. Every row of §5 moves in cut 1. Revision 0.4 reads at main `3f0c0e4c7` (#1740 merged) and #1741 at `dd8197fc4`.

**Two messages per attempt.** A is one join attempt of session S, named by the adapter's start key.
- **J, the join:** `.joinRequested(A, call)`, a request. The keeper's join flow begins with A's token and answers it. The core piece "who a flow answers" (§6.2) gives it the way to answer and to wait.
  - J's reply: `inserted(g, admitted:)`, `denied(reason)`, `stale`, `refused(reason)`, `failedAfterAdmission(g, reason)`, `landClosed`, `replierEnded`.
  - A refusal carries its reason; the router needs it.
- **E, the end:** `.attemptEnded(A, reason, match)`, a fact.
  - Reasons: `sessionEnded`, `timedOut`, `routerEnded`, `superseded`, `refusedAtAnswer`.
  - E's reply: `voided`, `leftEntry(g)`, `nothing`, `landClosed`, `replierEnded`.
  - A cancel and a session end are the same fact with different reasons. A session that ends while joining ends its attempt; a bound session that ends ends the attempt it was admitted under.

**Both use the never-refused post** (§6.1; decided by the maintainer, 2026-12-22, on Code-2's and Review's proposal).
- A join refused at a full mailbox would turn 100 people entering together mostly into denials. Its refusal would also come only after the start's commit, since the post is an owed command. Both go away.
- The keeper still refuses a join by its own decision (`denied`, `stale`, `landClosed`), as J's reply.
- The designated type is named after the attempt's messages (`AttemptMail`), since a join isn't a fact.

**The bound, as a rule.** A session can't start a second attempt while it has one that isn't admitted yet. After a success, A's record becomes the member's record and lives on (§5.3.1), so a member may rejoin. Per session there are then at most two records: the member's and one rejoin not yet admitted. Each has at most one J and one E outstanding, so the messages outstanding never exceed four per connected session.
- The adapter marks "end posted" on A's record in its own step. A second end of A is a DEBUG assert there, and a release build counts it. A duplicate that still arrives removes nothing at the keeper and is counted.
- Row j9: a session's second start while it has an attempt not yet admitted is refused at the adapter, and nothing is posted; a member's rejoin is accepted. Mutant: drop the check, and two J's are outstanding → red.
- Gate row G-J: 100 joins posted at once to a keeper held in a step. All 100 are taken in post order, none is refused at the mailbox, and a `CanJoin` that denies every tenth still answers those `denied`.

**Order.** An end can't overtake its own join:
- every J and every E is an owed command, handed off in the step that decided it, and no Task posts one;
- the mailbox is one FIFO ring for every kind of mail (`SwiftStateTurns/TurnMailbox.swift:15–16`);
- the keeper's mail step queues both behind `.land` in taken order, and an in-step take does the same (Review's overtaking finding).

So J's begin step runs before E's input. That keeps R-O1; ends from outside a session's lane (the lag close, a final-frame close, the budget) are ordered the same way, by their own steps' hand-offs.

**Identity and match (R-O3; the moved entry).**
- A is the adapter's start key and the session ID, which every adapter join has, routed or not. The keeper keeps it on the join attempt and on the entry it inserts. That settles R-O3's open assumption: a join with no router attempt still has its start key.
- `routerAttempt` stays for the router's ordering of attempts (#548). A is used for this match only.
- For a bound session, E's `match` keeps today's rule: the entry generation g first, then the session's own IDs; while S's own rejoin is in flight, g alone. That keeps `LeaveByEntryGenerationTests.swift:73`: a disconnect leaves the entry a host's keeper-only rejoin moved under the same session.
- A session bound without a join start has no start key: a host's direct registration, `registerSession`, which is test-only. Its end carries `match` by generation alone and no A.
- A late E of an old attempt on a reused session ID names the old key and matches nothing (row j4).

**Admission and acceptance.**
- The adapter's record becomes "admitted" inside `admitJoiningSessionInStep`, as `advance(to: .admitted)` does today (TA:3043 at #1740's head), not when J's reply arrives. So the budget can't expire an admitted join while J's reply is on its way. Row: J's reply held, the budget fires.
- A request counts as accepted (G2's cover moves) in the step that begins its flow, not at the mailbox take. A taken request can still wait behind `.land` past the 64-per-batch release limit, and the keeper's harness settle doesn't read queued inputs. Row: more than 64 requests.

**The keeper side of E.** E's input ends J's flow instance by identity (`flowEnd(where:)`) if J isn't inserted, and replies `voided`. Otherwise it leaves A's entry, as a disconnect's leave, and replies `leftEntry(g)` once that leave has finished deciding (G1). The scan of every flagged join (`.joinCallerCancelled`, `R/KeeperMachine.swift:725`) loses its adapter callers.

**Tick lands.** A join parked for its tick is ended by E's input before the tick. Row j3, an **assumption** until it runs: `flowEnd(where:)` reaches the parked instance before its commit. j3's probe comes first, in 1b.

### 5.3.1 The state table of an attempt (Review's must-fix 5; passed by Review for the core piece)

The invariant:
- one answer to the router;
- one clean-up of the entry;
- A's record stays in the adapter until both conversations have settled: J's reply has arrived, and E's reply too if E was posted.
- **After a success the record becomes the member's record** (Review, rev 0.4). It keeps A's start key, the entry generation g, the "end posted" mark and the place for E's reply, and stays until the member's end has settled. "Settled" for an admitted attempt means: J's reply arrived and the member's E has settled. A member's end reads only this record for `match` and the bound.

Today's code drops the record at the first answer (`TransportAdapter.swift:3632`, `.dropJoinAttempt` in `decideJoinAnswer`), so it can't be ported as it is.

The router's one answer comes when A settles:
- J's outcome if no E was posted;
- E's reason otherwise, with `inserted` from whichever reply carries it.

The adapter ignores J's refusal reason once E is posted: `flowEnd(where:)` leaves through the drain exit, so J's reply would say `landShuttingDown`.

Why the answer waits for "settled" is today's H1 rule: a refusal whose entry is being left is answered after that leave, so a retry on the same session finds the entry gone. The router's shutdown still tells a leave that ran from one that was cut: `disconnectRanToResult` (`LandRouter.swift:596`) reads E's reply.

**The exception:** the adapter's own end. At the land's permanent end (#1740's D6), the adapter answers its outstanding callers `.ended` and drops its records without waiting for either reply. Late replies are dropped and counted.

| # | E's input runs… | J's reply | E's reply | Adapter, J's reply first | Adapter, E's reply first | Left to settle |
|---|---|---|---|---|---|---|
| 1 | before J's begin step | (any) | `nothing` | — | — | Can't happen while the order holds. If it did, J would go on and the player would stay with no session (row j8). |
| 2 | while J waits at a gate: its takeover gate (`.wait(.leaveEnd(P, g0))`) or the initialization gate | refused (the drain exit; its reason is ignored) | `voided` | wait for E; no bind, no flip | wait for J | Nothing at the keeper. A takeover leave of g0 that J started goes on, independent of A. Row: g0's leave held in its resolver, J ended: g0 leaves once, no reservation stays. |
| 3 | in J's resolvers (a request in flight) | refused; the request is abandoned and retires late | `voided` | as 2 | as 2 | A late resolver result only retires (§4.6 of the chain API). |
| 4 | parked for the tick (the commit link's input turn) | refused | `voided` | as 2 | as 2 | j3's assumption. |
| 5a | E decided before J's commit, its input after it (E untaken when J's commit step starts: more than 8 mails ahead) | `inserted(g, admitted: false)`: the record is ended, so the in-step admission refuses (`expected.isLive`, `advance(to: .admitted)`, TA:3036–3045 at #1740's head) | `leftEntry(g)` | no bind, nothing to undo; wait for E | wait for J | E's leave cleans up; no second end. The land sees OnJoin then OnLeave, a consistent pair that differs from today's flag in this window. Row: E untaken past 8 mails. |
| 5a′ | E decided after the admission (a bound session ends while J's reply is on its way) | `inserted(g, admitted: true)` | `leftEntry(g)` | ended: no flip, no success answer; undo the adapter's admission (connection-level); wait for E | wait for J | E's leave cleans up. |
| 5e | long after J settled: a member's session ends | `inserted(g, admitted: true)`, arrived long before | `leftEntry(g)` | (J's reply came first) bound and answered success at J; the record became the member's | — | E's leave cleans up; the member's record drops when E's reply settles. **The most common row.** |
| 5b | after the insert, not admitted (the in-step admission refused, `R/KeeperJoinFlow.swift:134`) | `inserted(g, admitted: false)` | `leftEntry(g)` | as 5a | as 5a | **If E wasn't posted**, the adapter posts it now, reason `refusedAtAnswer`: S4's owed leave, one per attempt. |
| 5c | after the insert, then a failure after the admission (`R/KeeperJoinFlow.swift:672–688`) | `failedAfterAdmission(g, reason)`; the land failed | `landClosed` (the end can't queue behind `.land`) | undo the admission (TA:3653–3663 today); wait for E | wait for J | The land's end removes every entry. |
| 5d | after the insert, the entry already gone (a takeover retired it, a host's leave, a kick) | `inserted(g, …)` | `nothing` | as 5a / 5a′ | wait for J | No cache or slot clear for this end: B6's rule by generation has nothing to compare. |
| 6 | after J's denial or stale refusal | `denied(reason)` / `stale` | `nothing` | E isn't posted if not yet posted; settled | wait for J | Nothing. |
| 7 | after the land's end | `landClosed` (the drain exit) or `replierEnded` (tier 2) | `landClosed` in the taking step, or `replierEnded` | wait for E | wait for J | Nothing; `disconnectRanToResult` reads "cut". |

**No E posted:**

| J's reply | The adapter | The router's answer |
|---|---|---|
| `inserted(g, true)` | bind, flip, answer success; the record becomes the member's (row 5e) | success |
| `inserted(g, false)` | posts E (`refusedAtAnswer`, 5b) | the refusal, after E settles |
| `denied` / `stale` / `refused(reason)` | settled | the reason |
| `failedAfterAdmission` | undoes the admission; settled | the land's failure |
| `landClosed` / `replierEnded` | settled | `landClosed` |

**A late success is history.** S1's J reply arriving after S2's takeover retired S1 (the port call in S2's commit step) finds S1's record ended. It binds, flips and answers nothing; it only settles the record.

**A member with a rejoin in flight.** S is a member under A1 (entry g1) and rejoins under A2. S has two records, the member's A1 and the rejoin's A2. S's end posts two ends, one per record: A1's (`match`: g1 alone) and A2's (rows 2–5 by where it is). That stays within one end per attempt and the bound of two records.

**When the rejoin succeeds** (Review, rev 0.4.1). A2's admission replaces A1's member record. A1 posts no end, because its entry was taken over by A2's insert (the takeover retires g1 in A2's commit step, §5.5). If an end of A1 is already out, A1's record stays until that reply settles (row 5d, `nothing`, or `leftEntry(g1)` when the end won), and then it drops. So a member that rejoins twice has one member record and at most one record waiting on an end, never three. Row: rejoin twice, then disconnect: one end is posted, for the newest attempt; the player leaves once; no record remains.

**Where the start key lives after A's record is gone** (Review's should). A member's end reads the member's record (row 5e), not a copy. Outside it, the key is read after an unadmitted record settles by:
- the flip's router answer and the waiter (TA:2319, :2340 at #1740's head);
- a joining session's owed answer (:3122);
- the final frame (`TransportAdapter+Outbound.swift:179`).

Each keeps a copy of the key it was given when the record was live; none reads the record again. Census P6 checks them at 1c's base.

### 5.4 The shared objects that leave (Review's point 4)

Code-1's census at #1740's head, by reader. `TA` = `TransportAdapter.swift`.

| Object, and where it crosses | Readers today | What replaces it |
|---|---|---|
| The keeper's caller flag, `KeeperCallerCancellation` (`R/KeeperJoinTypes.swift:51`), set by the facade's cancel (`R/KeeperOwner.swift:210`, `:218`) when the adapter calls `handle.cancel()` (TA:2881, :2929, :2936; `TransportAdapter+Outbound.swift:144`, `:192`, #1740) | the keeper's scan `.joinCallerCancelled`, after the void mail's wake (`wakeVoidedJoins`, TA:2446, :2453, #1740; `postVoid`, `R/KeeperOwner.swift:221`) | `.attemptEnded(identity, .sessionEnded)`. **The facade keeps the flag:** hosts call `KeeperOwner.join` directly, and their Task's cancel must keep working (Code-1). Only the adapter's path stops using it. |
| `JoinAttemptEnd.ended`, crossing through the `attemptEnded` closure (TA:236, #1740) | the keeper, through `callerCancelled` | `.attemptEnded(identity, reason)`. The router's `markEnded` (`LandRouter.swift:434`) becomes its call into the adapter, which the adapter decides in a step and posts; the budget's `expire()` (TA:2440, :2466, #1740) becomes an adapter step that posts. |
| The insert mark, crossing through the `inserted` closure (TA:237, set by the keeper at its commit) | the router, to tell a void from a cancel (`LandRouter.swift:1308`, `admissionEnd?.isInserted`) | the join reply's outcome, or the end's reply (`voided` / `leftEntry`), carried to the router in the adapter's join result, which the router already awaits |
| The stage (TA:231, :3043, :3539, #1740) and `ended`'s lock on the moves to `keeperStarted` and `admitted` | the adapter, and the router's budget | the adapter's attempt record, written in its steps only (connection-level, rule 4). The router reads the outcome from the join call. |
| The start item's key, used by the expiry to end a queued start (TA:2470, #1740) | the adapter | the same record |

**What stays (router and adapter only, no keeper):** the superseded and removed answers (`LandRouter.swift:1185`, `:1187`), answered-by-close (TA:2257, :3768; #1714 deletes it), `flipped` (TA:6226), and the flip's end (TA:1011, `LandRouter.swift:1255`). They are the router↔adapter conversation, outside cut 1 (#1714, stage 5). `JoinAttemptEnd` keeps those fields and loses its two closures.

**Trap (Code-1):** a direct join through the adapter (no router) has no `JoinAttemptEnd`, so today only the flag voids it, and it has no insert mark. Under cut 1 it has an identity like any adapter join, so its end is posted the same way. Row j5.

### 5.5 Port calls inside keeper steps (Review's point 5)

`retireSessionInStep` (`R/KeeperMachine.swift:2269`) and `admitJoiningSessionInStep` (`R/KeeperJoinFlow.swift:671`) **stay port calls in cut 1** (Review's ruling on rev 0.3). They run in the keeper's step, so the adapter admits and retires in the same step as the keeper's insert, and no frame or action of S1 or S2 falls between the keeper's membership and the adapter's.

Moving them into the join reply would open that window: between the insert and the reply's step, S1 is still mapped (its frames and actions are the player's), and S2 isn't. Closing that window needs its own design (the keeper's frames by entry generation, S1's actions fenced by it) and a probe. They move in stage 5, with rule 7.

Consequence: B6's held-reply case stays (§5.1, "B6's clear, by generation"). The end's reply is mail, while S2's admission runs as a port call inside a keeper step, so the keeper can post "entry g ended" and then admit S2 before the adapter takes the mail.

### 5.6 Rows

Rows for the new mechanism (each with one mutant); 1b drives the keeper half directly, 1c the whole path:
- j1: a join request, inserted: the reply carries the generation; the router sees `inserted`. Mutant: the reply drops the generation → red.
- j2: the keeper's own refusal (`CanJoin` denies) answers J `denied(reason)`, and the reason reaches the router. Mutant: answer the refusal with the terminal reply → red (the reason is lost).
- j3: a join parked for its tick, ended by `.attemptEnded`: voided by E's input (queued behind `.land`), before the tick, never inserted. Mutant: the end only wakes (the old scan's shape) → red.
- j4: a late end of an old attempt on a reused session ID: the new attempt goes on. Mutant: match by session ID only → red.
- j5: a direct adapter join (no router), ended by its session's end: voided or left. Mutant: skip the post when there's no `JoinAttemptEnd` → red.
- j6: the end of an inserted attempt leaves its entry and replies `leftEntry(g)`; B6's clear follows by generation. Mutant: reply `voided` after the insert → red.
- j7: a cancel and then a session end of the same attempt: one post. A retry between them: two. Mutant: post on every end → the second end's DEBUG assert (§6 Q3 (2)) fires (cloud), and the release counter counts it.
- j9 and G-J: the bound and its gate (§5.3).
- The state table's rows (§5.3.1): one each for 2 (with g0's leave held), 5a (E untaken past 8 mails), 5a′, 5b, 5c, 5d, 7, the late success, a member with a rejoin in flight, J's reply held while the budget fires, and more than 64 requests. They are written once Review has agreed the table for rev 0.4.
- j8 (#1744's O3, rewritten): a session's end posted after its own join is taken in order. The join is voided or its entry left; the player never stays with no session. Mutant: post the end on a separate queue → red.
- The c1 rows (2026-12-21 plan §4.4) keep their receiver states for the end, and G1, G2, B6's held-reply row and Q3's 100-ends row stay as written.

### 5.7 Which existing rows change (Review's point 8; the maintainer asked about the tests)

**Rewritten** (they pin today's mechanism, not a behaviour). Each gets a successor in §5.6 or the c1 rows, with the reason:
- `KeeperJoinFlowTests`: "A join cancelled while its resolvers run" (:411), and v1 to v6 on the void mail (:1157 to :1293). They drive the flag and the scan. Keep them for the facade's path (hosts); their adapter-path twins are j3 and j7.
- `KeeperJoinFlowTests` r25c, a void setter held across the destruction (:1543): the setter goes on the adapter's path, so this becomes c1-5 (the end in the mailbox when the keeper ends).
- `JoinAttemptLifecycleTests`: `expire` at each stage (:73 to :107). The stage moves into the adapter's record: rewritten against the record. The behaviour, "an expired attempt is voided or left", is j3/j6.
- `LandRouterJoinTimeoutTests`, the budget before admission (:238 to :287) and after it (:609 to :682): the router reads the outcome from the join result, not `isInserted`. Same assertions, a different source.
- `JoinEndChainTests:1080`, the expiry at the handoff: the handoff is the post.
- #1744's O2b and O3: O3 inverts (today's limit becomes j8's guarantee); O2b's second leave becomes an end of another attempt.
- The rows that use the `.leave` hold in the facade (9 files, G3): the hold moves into the leave flow's gate, and the rows move with it (1b).

**A mechanism row in the safety net** (Review): `TransportAdapterRegisterSessionTests.swift:544` asserts in its middle that another session's disconnect waits on the land-wide lane. Cut 1 removes that lane, so that assertion goes in 1d whatever its class; its last three assertions stay.

**Kept unchanged, the safety net** (they assert end behaviour through harness APIs):
- `LandRouterJoinTimeoutTests`: the frozen tick land (:796) and the held `OnJoin` resolver (:845);
- #1744's O1, O2a and O2c (the keeper alone orders a player's joins and leaves);
- the takeover, held-event, routed and keeper-only leave suites, `JoinFlipBeforeCommitTests` (JoinResponse before the first state frame), the replay cases (#1740's K2 mutants);
- the full list, by file and test, is in P3 below. By mechanism (P3, at #1740's head): `JoinAttemptEnd` 45 tests (20 pin it, 25 only pass it); the caller cancel 16 (13 / 3); the `.membership` lane 41 (27 / 14); the in-step port calls 4 (4 / 0), which stay in cut 1 (§5.5); the join by an awaited Task about 85 (10 / about 75, mostly through hold points); the disconnect's awaited leave 29 (2 / 27). About 150 distinct test functions. The pinning ones are rewritten in 1b and 1c; the others are the safety net and stay green unchanged, apart from a helper that moves (a hold point's new place).

**Wrong switches, and the kept rows each must turn red** (Review's should, carried from rev 0.3; needed before 1c-flip). A census shows which rows don't name the old mechanism, not that they'd catch a wrong switch. Each switch below is a mutant of 1c's mail mode, run against the kept rows in mail mode (census P7, on 1c's branch, before 1c merges):

| # | Wrong switch | Kept rows expected to turn red (to confirm in P7) |
|---|---|---|
| W1 | the end isn't posted | rows that assert the keeper's player count or `leaves` after a disconnect (`TakeoverRetiresOldSessionTests`, `JoinAttemptLifecycleTests`) |
| W2 | the end is posted before its join | rows whose disconnect follows a join start (`JoinAttemptLifecycleTests`); else j8 |
| W3 | the end's reply is ignored (the record never settles) | the harness settle in every kept row with a disconnect (settle waits for the record) |
| W4 | the clear ignores the generation | B6's held-reply row; `LeaveByEntryGenerationTests` |
| W5 | the join's reply is delivered twice | rows that count `joins` or OnJoin (`KeeperJoinFlowTests` through the adapter) |

A switch that no kept row turns red in P7 gets a new row before 1c-flip merges. The table's second column is an **assumption** until P7 runs.

**Rows held at facade hold points.** About 75 kept rows wait at hold points in the keeper's facade, which mail doesn't pass (Review's count). They aren't untouched: they need the holds' new place (G3) first. P7 counts them apart from the kept rows that need nothing.

### 5.8 Overlap with #1665 cut 3, under the wide scope

The narrow scope's "small" no longer holds. Cut 1 now rewrites the join answer's path.
- **S4's owed leaves go in cut 1.** `runJoinAnswerOwed`'s follow-up Task (TA:3856–3886, #1740) awaits up to three keeper leaves (`leaveForJoinAnswer`). Under the "one channel" rule, those leaves can't stay a Task beside posted ends: each becomes the end of its attempt (`.attemptEnded`, reason `refusedAtAnswer`). Which attempt each of the three names is census P5, before 1c.
- **What survives cut 1 in that Task:** `requestJoinSyncTurn` (S5, PR 5) and the caller's resume. So `.joinFollowUp` host work and its wait survive with one call.
- **Cut 3's rows:**
  - B1's first half (A alone never delays the wait) survives;
  - B1′ (a parked owed leave) and B3 (the owed leaves' order) are about the leaves cut 1 removes, and 1c would rewrite them.

**Recommendation: cut 3 after 1c, where it shrinks to the sync's wait and nothing is rewritten.** #1312's (c) rows and its flush-check rows (Main's ruling, after the ordering probe) don't touch the join path and go now, on their own. If Main prefers cut 3 first, its B1′ and B3 are marked as rewritten by 1c in that PR's body.

### 5.9 The pull requests, each leaving the land correct (Review's point 7)

The rule: no step has one of the three messages by mail while another of them goes by Task or call, unless that step keeps the cancel flag. #1744's O3 shows the failure otherwise. A message that goes by mail and one that goes by call have no order between them.

- **1a: the flip timeout on its session's lane only.** It stands alone and comes first (Review): no keeper change, no channel change.
- **Two core pull requests, independent, both off main after #1741, before 1b** (Main and Review, 2026-12-22):
  - **"Who a flow answers"** (Flow, Barrier; Code-2), after Review passed §5.3.1 for it: §6.2.
  - **The never-refused post** (TurnMailbox, and #1741's reply credit with no fixed limit; Code-1, after 1a): §6.1.
- **1b: the keeper side, for both messages:**
  - the request mails (`AttemptMail`), the replies, `flowEnd(where:)` by identity, the gate and the `.leave` hold's new place (G3);
  - rows j1–j9's keeper half and c1-1…c1-5;
  - the keeper suites run through both entrances, the facade's call and the mail (Review's should: rows driven directly are thin cover for a half with no production caller yet);
  - j3's probe and G2's probe first.

  No adapter path posts yet, so main has only today's mechanism.
- **1c-0: the budget's expiry becomes an adapter step (B1), no channel change** (revision 0.4.4; Code-2's brief, Review and Main agreed). `TransportAdapter.answerJoinBudget` was actor code that the router awaits; its checks, `JoinAttemptEnd.expire()` and the end of the queued start are now one step (`.joinBudgetExpired`). The host carries out the decision after the step, in the same segment, as before. `JoinAttemptEnd` keeps its lock: it still has other writers.
  - **Not in 1c-0, moved to 1c ("the attempt's one writer"):**
    - B2, the router's synchronous `markEnded` in `removeSession` (`LandRouter.swift:434`). Moving it to an adapter step would open a window (the router's hop, with the disconnect's forward itself a Task) in which a join reaches `keeperStarted` or `admitted`, or the insert reads "not ended"; today's mechanism doesn't cover it. §5.3's end message closes it by order.
    - B4, `keeperStarted` and `outcomeReceived`, written in the start's hand-off and an owed Task: they become step writes when the join is mail.
  - `admitted` stays the keeper's port call (§5.5).
  - So "the stage, `ended` and the start key gain one writer, the adapter's steps" is 1c's result, with rows, not 1c-0's.
- **1c: the mail path, chosen per land at its creation** (it also completes the attempt's one writer: B2 and B4 above, with rows) (Review's should). A land is created in one mode for its whole life: all calls (today) or all mail (§5.3). **Calls stay the default in 1c**; tests and opted-in lands choose mail. A land in mail mode carries none of the old closures, flag or lane, and every adapter-made message goes by mail.
  - "No two channels side by side" holds per land, so 1c needs no single switch of everything.
  - The c1 rows, G1, G2, the state table's rows, B6's held-reply row, Q3's real-path row (more than 8 bound sessions end in one burst, and every player leaves; it brings the adapter's `harnessSettle` its read of `hasReleasedInput`, as the keeper's has since 1b-2), and the lint (S1–S4) run in mail mode.
  - The test fixtures run both modes until 1d.
- **1c-flip: the default becomes mail.** A pull request of its own, one line and its rows, small enough to revert. It merges only when every wrong switch of §5.7 (W1–W5) is red-on-mutant.
- **1d: the old path's deletion, scheduled right after 1c-flip** (named here so two paths don't stay on main). Mail becomes the only mode; the calls mode, the flag's adapter use, the two closures, the `.membership` lane, the lane handoff, the disconnect's Task and S4's leave calls are deleted, and the rows that pinned them (§5.7's R class) are rewritten or removed.
- **After:** stage 5 (the port calls, rule 7; the router as a machine), #1714 on 1c's reply steps, and #1665 cut 3 (§5.8).

## 6. Open questions

- **Q1.** F1: file an issue now, or probe it first? Recommend: probe it (a hold between the two registers), then file it with the result.
- **Q2.** `slotToPlayer` (`S:30`) is player-level and has no keeper counterpart (unverified). Is the slot connection-level (the adapter's encoding table) or land-level? Recommend: connection-level. It is an encoding detail of the adapter's frames, released on B6's reply.
- **Q4, decided (the maintainer, 2026-12-22): the wide scope.** The leave, the join and the cancel all move in cut 1 (§5.3–§5.9).
- **Q3, decided in direction (the maintainer, 2026-12-22): a mail that is never refused, available only where it is designated; no reservation at the join.** Review ruled on the form (below). The maintainer's scale: at most about 100 people in one room, so where a point matters only far above 100, the simpler form is chosen.

### 6.1 Q3's core piece: the never-refused post (Turn core; Code-1's pull request)

**API** (SwiftStateTurns; Review's form, after `RepliesTo`; names as in Code-1's spec: a *guaranteed* message, posted with `post(guaranteed:)`; "fact" below is the end's kind, not the API's name):
- A mail type that accepts the designated messages declares them by type: an associated type and `init(…)`, in a protocol beside `RepliesTo`. Only a type that declares it has the post. Cut 1 declares one, the keeper's `AttemptMail`, which carries an attempt's two messages: its join request and its end (§5.3; the join's place in it is the maintainer's decision, 2026-12-22).
- `post(guaranteed:)` on the core and the mailbox returns nothing: it can't be refused, so no caller has a result to ignore. An ordinary post doesn't take the guaranteed message itself; the message wrapped as ordinary mail is an ordinary, refusable post. A must-not-compile row pins it.
- The fact's reply has the same property. Its reply credit (#1741) is reserved without the fixed limit, because a burst of ends would otherwise hit `reserveReply`'s nil while the fact itself got through. Its bound is the fact's: one per attempt.
- The ring grows when it's full, on every post. That includes ordinary and credited mail, not only facts: Review's first prototype grew on the fact's post only, and ordinary mail then overwrote stored facts. Ordinary mail is still refused at `capacity`. Facts don't count against that quota.
- Same queue, same order: a fact is numbered and removed in post order with all other mail (`TurnMailbox.swift:15–16`).
- The high-water mark: the queue's highest length, read by tests and diagnostics. At this scale the memory isn't given back after a flood (Review suggested it; at about 100 people the ring stays small).

**The bound, and duplicates (Review's ruling).** One end per join attempt, named by the adapter's start key. A connection can make several attempts (a budget cancel, then a join again on the same socket, then a disconnect), and each end is real. An end is posted only for an attempt whose join request the keeper's mailbox accepted, or for a bound session. So the ends outstanding never exceed the joins the keeper took. The adapter marks "end posted" on the attempt's record in its own step; the DEBUG assert sits there, and a release build counts a second end. The core can't know what a duplicate is. A duplicate that still arrives removes nothing at the keeper and is counted.
- To check: a session bound without a join start (a host's direct registration, `registerSession`, test-only) has no start key. Its end names the entry generation instead.

**A post after the core has ended.** Review's correction, from the source: neither the wake nor the take checks for an ended core, so an ended keeper still steps the mail, and `.land` is gone by then. The 2026-12-21 plan's §4.1 ("an ended keeper steps no mail, so the mail is discarded") and #1741's wording that says the same are therefore wrong. The rule: a step that takes an end and can't queue it behind `.land` (the queueing returns false) answers `landClosed` in that same step. The replier table's teardown answers the ends that are never taken. Gate probe G-Q3-2 below.

**Overtaking (Review, from the source).** A step's own `takeMail` queues what it takes behind `.land`, while a wake's mail goes to `handleMail` directly. A join taken inside a step can therefore still be queued when its end, posted later, is handled at once. The rule: both paths queue joins and ends behind `.land`, in taken order; neither begins one at once. Row q3-6.

**Recording and replay:** a fact is recorded by the same key as any mail, and replayed from the record. A replay never posts.

**Settle:** a stored fact is mail (`hasMail`), so the keeper isn't settled until it's taken. G2's cover then applies to its reply.

**Rows, one mutant each:**
- q3-1: the gate's numbers (G-Q3-1 below), as a row: 100 ends with the keeper held, 0 lost, stepped in post order, each answered. Mutant: post the fact as ordinary mail → 92 refused, red.
- q3-2: ordinary mail is still refused at capacity while facts fill the ring past it. Mutant: the ordinary post grows past its quota → red.
- q3-3: interleaved ordinary, credited and fact posts come out in post order. Mutant: facts served from their own queue → red.
- q3-4: every post grows the ring, not only the fact's: ordinary posts after a ring full of facts overwrite nothing (Review's prototype trap). Mutant: only `post(guaranteed:)` grows → red.
- q3-5: an end taken by an ended keeper is answered `landClosed` in that step. Mutant: return when `.land` is gone → red (no reply).
- q3-6: a join taken by a step's own `takeMail`, then its end by a wake: the end applies after the join. Mutant: the wake's end begins at once → red.
- q3-7: two attempts on one connection, each ended: both ends processed. Mutant: one end per session → red.
- q3-8: a burst of ends whose replies exceed the fixed reply limit: every reply posts. Mutant: the fact's reply uses the fixed limit → red.
- q3-9 (must-not-compile): an ordinary `post(_:)` with a fact, and a `post(guaranteed:)` on a type that declares none.
- The high-water mark needs no row of its own: q3-1 reads it (the loss probe's `highestQueue` already shows the reading).

**The prototype run (G-Q3-1).** A throwaway prototype (not in the repository): every post can grow the ring, `postFactForProbe` on the core, and a keeper end mail queued behind `.land` and applied by its own input. It ran on the real core and keeper at main `d5ca3f8ae`, macOS debug, Swift 6.4.2 (P4):
- one segment, at 100, 200 and 1,000: all applied, in post order, 0 refused;
- a burst at 100, idle and with the executor held 200 ms: 100 of 100, in post order;
- at 200 and 1,000: all applied (high-water 759 and 1,000);
- 20 ends posted after the keeper's shutdown: all answered `landClosed`.

The 64-per-batch release limit is crossed. Limit: the "answer" is a stand-in record, not the end's leave and reply. Those are rows in 1b.

The same run's ordinary post loses 92 of 100 (P2). The prototype's diff is the reference for Code-1's pull request; the gate row stays in that pull request, on its real API.

**Gates before production code** (Review's list, at the maintainer's scale):
- G-Q3-1: 100 simultaneous ends in one land on the real core and keeper: 0 lost, order kept, every end answered. Run as a prototype (above); it reruns on the real API.
- G-J (since J's post was decided, joins count in this gate like the ends): 100 joins at once, all taken in order, still refusable by the keeper's own decision (§5.3). 200 and 1,000 run as well, because the probe is there. They inform; they don't gate, and no design work is done for them.
- G-Q3-2: a fact posted after the core has ended: exactly one reply.
- G-Q3-3: the overtaking case: a join taken inside a step, then its end.
- G-Q3-4: two attempts on one connection: both ends processed.

Today's loss at the maintainer's size: P2's burst at posts=100 loses 92 of 100, idle and with a slow step alike (§5.2's table).

### 6.2 The second core piece: who a flow answers (Turn core; Code-2's pull request)

**The gap** (Review's must-fix on rev 0.3): a join or a leave that arrives as mail has no caller, and a flow with no caller can't wait at a gate. Both the join (its takeover gate) and the leave (its initialization gate) need one. It is pinned today by `FlowBuilderTests.handBuiltGateWithNoCaller` (FlowBuilderTests.swift:909–935 at `ec31cba15`): a gate begun with no caller runs once and ends with `noCaller`.

**Why the engine refuses:** a gate's wait is the barrier, and the barrier is a caller's deferred reply.
- Barrier.swift:1: "The barrier wait (#953): a caller whose reply is deferred until a step releases its key."
- `registerWait` requires a live waiter.
- The chain API typed it: "A caller wait exists only in a flow with a caller and before its commit link, which the types enforce" (`2026-12-05-chain-api.md`:266).

With no caller there was nobody to answer. #1741's reply token gives a conversation's instance somebody to answer.

**Decided (the maintainer, 2026-12-22):** a flow answers a caller, a conversation (its token), or nobody, and whoever has somebody to answer may wait. There is one waiting mechanism, the barrier. A flow with nobody to answer is still refused.

**The form** (Review's, sketched on a scratch branch, not in the repository):
- **Who is answered, said once.** One field on the record: a caller, a conversation with its token and its waiter ID, or nobody. A caller with a token can't be written. It is in the record's plain-data list.
- **Waiting:**
  - a conversation's instance waits on the one barrier as a waiter ID the engine mints from the core's input counter at the begin, so the barrier's release order is the instances' arrival order;
  - `registerWait` gets a package-only entry that skips the waiter, cancel and staged-reply checks, which are a caller's;
  - the engine's wait bookkeeping (`ownWait`, the wait-ended hook, lost waits, re-filings) compares the waiter, not the caller;
  - the public `wait` stays for callers.
- **Answering:** the flow's own outcome answers the conversation, a value or a refusal with its reason, through a new `ConversationReplier` requirement. The exits the engine makes by itself keep the terminal reply. A definition that replies through its host (`repliesThroughHost`, the join: the host admits between the commit and the answer) hands a conversation's answer to its host too; the handoff names its target, a caller or a conversation.

**Contracts that change:**
1. Barrier.swift:1: "The barrier wait (#953): a caller whose reply is deferred until a step releases its key." Its waiter becomes a call or a conversation.
2. `FlowError.noCaller`: "A caller's flow begun with no caller: refused at the begin when the definition says it has a caller (link 0), or, in a hand-built definition, where a gate asked to park one." It now applies only with no reply token.
3. The chain API, §4.5: "A caller's wait (`gate`'s `.wait(key)`) is the barrier." Its waiter becomes the caller or the conversation's minted waiter.
4. `ConversationEnd.unanswered`: "The replier's flow finished without replying (§5.4 tier 1, the engine's exit)." No exit reaches it once the flow's outcome answers, so the case is removed.
5. `ConversationReplier` gains the answer requirement, and `FlowHandoff` gains a target.

**The sketch's run** (on `ec31cba15`, macOS debug, Swift 6.4.2):
- A caller's join and a token join park on one key, and one release wakes them caller first: `seen=["1 first","2 first","1 released","2 released"]`, the caller answered 1, owed `["reply 9 answered 2"]`.
- SwiftStateTurnsTests (852, exit tests skipped): one row red, #1741's c2, which pinned "unanswered" on a done exit; it changes with contract 4. `handBuiltGateWithNoCaller` (no token) stays green. The lints are green (88).
- With both parts built (refusals answered with their reason, the host's answer through a handoff with a target, the waiter minted at the begin), the sketch's three rows are green:
  - `owed=["reply 9 refused landShuttingDown"]`: a parked conversation, drained, answered with its reason;
  - `conversed=["4 6"] handedOff=[7]`: the host answers a conversation and a caller through the same definition.
- Final diffstat (Sources): Barrier.swift +9/−5, Flow.swift +73/−12.
- SwiftStateTurnsTests (854, exit tests skipped): six of #1741's rows go red: c2, c3, c4, c5, c6 and c10. Each pinned the terminal reply (`unanswered`, `failed`, `drained`) on an exit that has an exit body; under the decision those exits answer with the flow's own outcome. They change with contracts 4 and 5. `handBuiltGateWithNoCaller` stays green, and so do the lints (88).
- The sketch's FlowProbeMachine and FramedFlowMachine conform to the new requirement; the keeper isn't touched.

**Rows for the pull request** (Review), each with exactly one reply:
- parked, then released;
- parked, then `flowEnd(where:)`;
- parked, then a timeout;
- parked, then the land ends;
- a refusal with its reason;
- the order row, with the begin and the park in different steps;
- the host's answer path.

Mutants: no mint (the token instance is refused at its gate → red); the answer off (the terminal reply comes back → red); the handoff's target dropped (the host answers nobody → red).

## Pull requests

Pull requests: this one only (plan, guide and probes; documentation). Cut 1's code: §5.9.

## Probes

Probes: none — rev 0.4.4: the writers' inventory is a source reading at main `11c748862` (Code-2's 1c-0 brief), and B1's own rows are in its pull request.

Probes: none — rev 0.4.2: A1's record on a rejoin follows from the state table and §5.5's takeover; the two other edits are wording.

Probes: none — rev 0.4.1: the record's life, the bound, row 5e and the 1c split follow from the state table; the wrong-switch rows are census P7, owed on 1c's branch (an assumption until it runs).

Probes: P4-q3-gate (rev 0.4), P3-test-census rerun at #1740's merge (rev 0.4).

- Revision 0.4:
  - [`Notes/plans/probes/2026-12-22-authority-map-cut1/P4-q3-gate.md`](probes/2026-12-22-authority-map-cut1/P4-q3-gate.md) and [output](probes/2026-12-22-authority-map-cut1/P4-q3-gate.out): G-Q3-1's prototype run (§6.1). Verified as executed. That the real API behaves as the prototype is an **assumption** until its pull request reruns the gate.
  - [`Notes/plans/probes/2026-12-22-authority-map-cut1/P3-test-census.py`](probes/2026-12-22-authority-map-cut1/P3-test-census.py) reran at #1740's merge commit `3f0c0e4c7` with the same results ([output](probes/2026-12-22-authority-map-cut1/P3-test-census.out)).
  - §6.2's sketch ran on a scratch branch at `ec31cba15`, not in this repository, macOS debug, Swift 6.4.2; its lines are quoted there as run. Verified as executed, for the sketch; the pull request's rows are its own.
  - §5.3.1's anchors marked "at #1740's head" (TA:3036–3045, :3043, :2319, :2340, :3122) are Review's reading at `8e3d2d459`. P6 rechecks them at 1c's base.

Probes: P2-fact-loss (rerun at posts=100), P3-test-census (rev 0.3).

- Revision 0.3:
  - [`Notes/plans/probes/2026-12-22-authority-map-cut1/P3-test-census.md`](probes/2026-12-22-authority-map-cut1/P3-test-census.md) lists the tests that touch each mechanism cut 1 removes, by file and line, classed as pinning it (rewritten) or as the safety net (kept). Source census at #1740's head `8e3d2d459`; five anchors were checked by hand. Verified as a census. Which rows a rewrite can keep is an **assumption** until 1b and 1c run them.
  - [`Notes/plans/probes/2026-12-22-authority-map-cut1/P2-fact-loss.md`](probes/2026-12-22-authority-map-cut1/P2-fact-loss.md) was rerun with posts=100 ([output](probes/2026-12-22-authority-map-cut1/P2-fact-loss.out), appended): today's ordinary post loses 92 of 100 ends in a burst. Verified as executed.
  - Review's two probes on the real turn core (2026-12-22, its scratch, not in this repository): an ended core still steps its mail, and a step that can't queue behind `.land` can answer `landClosed` (20 of 20 answered). Overtaking is real when `handleMail` acts at once, and gone when both paths queue behind the same key. Quoted from Review's report. Verified there, as executed; §6.1's rows q3-5 and q3-6 pin them on the real keeper.
  - **Owed before code:** G-Q3-1…G-Q3-4 (§6.1), j3's probe (§5.3), P5 (which attempt each of S4's three owed leaves names, §5.8). The #1740 lines in §5.3–§5.8 are at `8e3d2d459`, and P1 doesn't check them. They get a new pass at #1740's merge (G6).
- The keeper-ordering rows O1–O3 (§5.1) are test rows, not plan probes: their results are quoted in §5.1 as run, and the rows are in #1744.
- [`Notes/plans/probes/2026-12-22-authority-map-cut1/P2-fact-loss.md`](probes/2026-12-22-authority-map-cut1/P2-fact-loss.md) and [output](probes/2026-12-22-authority-map-cut1/P2-fact-loss.out): Q3's loss, at main `d5ca3f8ae` plus a throwaway test pair (macOS, debug, Swift 6.4.2). An ordinary post past capacity 8 is refused and never steps, and a burst of facts on the keeper's executor loses them even when the machine is idle (the table in §5.2). Verified as executed. How often the real disconnect path loses facts is an **assumption** until 1c's row.
- Revision 0.2.1 cites `R/LandKeeper.swift:5238–5335` (`leaveBegin`'s immediate `.done`) and the existing row `droppedPendingLeaveCounts`, both from the implementer's reading. [`Notes/plans/probes/2026-12-22-authority-map-cut1/P1-authority-census.py`](probes/2026-12-22-authority-map-cut1/P1-authority-census.py) checks the first as anchor G4 ([output](probes/2026-12-22-authority-map-cut1/P1-authority-census.out)).
- Revision 0.2 adds three main lines (`R/KeeperLeaveFlow.swift:55`, `R/LiveLandTurns.swift:274–276`, `SwiftStateTurns/TurnCore.swift:556`), checked as anchors in P1 (rerun below). Its #1740 lines are at `8e3d2d459`, not on main, and P1 doesn't check them. Review read them, and G6 re-anchors them after #1740 merges.
- Revision 0.1 adds four cited lines (`R/KeeperModel.swift:589`, `R/KeeperMembership.swift:65–72` and `:83`, `TurnMailbox.swift:60`), checked as anchors in P1 (rerun below).
- [`Notes/plans/probes/2026-12-22-authority-map-cut1/P1-authority-census.py`](probes/2026-12-22-authority-map-cut1/P1-authority-census.py) and [output](probes/2026-12-22-authority-map-cut1/P1-authority-census.out): each `path:line` this plan cites for a writer or a decision, checked to hold the named text at main `d5ca3f8ae` (47 anchors at revision 0.2.1, 0 missing; the sources are unchanged from `d5ca3f8ae`). Source census only; no scheduling is inferred. Verified as a census. The claims marked "unverified" in §3 and §4 rest on source reading beyond the anchor, and are assumptions.

Probes: none — revision 0.4.3 records the maintainer's decision on the join's post; it makes no new claim.

Probes: none — rev 0.4.5 adds one item to 1c's list; 1b-2's row shows the keeper's case.

Probes: none — rev 0.4.6 moves a gate's wording to 1c-flip, as Review and Main agreed; no new claim.
