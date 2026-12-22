# Who decides: the authority map, and cut 1's inventory (#546)

Status: open · revision 0.2.2 (Q3's loss, probed: P2) · revision 0.2.1 (G1's wording: what a leave's success means) · revision 0.2 (cut 1's implementer's six gaps, with Review's rulings: `.membership` goes in cut 1, the settle cover moves at the accept, the reply on a tick land, the `.leave` hold, unbound sessions under Q4, the anchors after #1740; Q3's points from Review; the pull request order) · revision 0.1 (Review r0 on #1746: B6's clear by generation, R-O3's identity field, the probes' summary, the guide's case for facts; its points on cut 1's scope and on a fact that can't be posted wait for the maintainer, §6 Q3 and Q4) · revision 0 · read at main `d5ca3f8ae`, with the keeper-ordering rows of #1744. This plan changes documentation only: it adds the authority map below and folds the conversations guide (`Notes/design/conversations.md`) in with its authority rules. It is guidance: no lint and no registry check (the maintainer, #546 comment 7904675816: "only the enforcing harness waits for" #1734). Cut 1's code follows `2026-12-21-adapter-keeper-conversations.md`; the `path:line` of cut 1's reference implementation stays `TODO(cut 1)` in the guide.

## 1. Decision and scope

- **The keeper becomes the sole owner of membership decisions in cut 1** (the maintainer, #546 comment 7904445023). The adapter reports facts (a session ended; a session asks to join a player) as inputs posted to the keeper's mailbox with a reply credit. The disconnect decides on its session lane alone. The gate before cut 1's code is two probes: the keeper alone keeps a same-player join behind its leave, and keeps two leaves in order, with no adapter lane.
- **The authority map and the boundary rules go into the conversations guide with cut 1's plan; only the enforcing harness waits for #1734** (comment 7904675816). That harness, a registry of conversations each naming its authority, and a lint that every cross-machine exchange has a row, is out of scope.
- **Out of scope:** the code of cut 1 and of the join conversation (the 2026-12-21 plan); #334's grace period, which comes after cut 1; the issues this census found outside membership (§4), each of which is filed or noted, not fixed here.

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
- keeper → adapter, synchronous port calls inside a keeper step: `retireSessionInStep` (`R/KeeperMachine.swift:2269`), `admitJoiningSessionInStep`, `noteJoinInputsConsumed`, `closeOutputs`. They run another machine's code inside a turn (`handler-principles.md` rule 7: "A command never runs another machine's turn"). Cut 1 replaces the membership ones (retire, admit) with the keeper's reply. The others are stage 5's.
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
| B3 | Newest wins | the keeper takes over at intake (`R/KeeperJoinFlow.swift:417`) and kicks through a port call in its step (`R/KeeperMachine.swift:2269`); the adapter also supersedes on its own (`TA:2528`) | S2 asks to join P | take over from S1 | retire S1 (its generation), admit S2 | close S1 (4017 and the denial), clear its caches |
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
- **G4. Unbound sessions, under Q4.** If Q4 keeps the join out of cut 1 (Review's and Code-1's recommendation), the join and the leave reach the keeper by two channels: `makeJoin`'s Task and the mailbox. There is no order between those. Cut 1 then keeps today's cancel flag for a pending join, and posts nothing for a session that isn't bound. R-O3's fact, its identity match and its row move to the join conversation, where both messages share one channel. B1's "bound or not" holds only if Q4 takes the join into cut 1.
- **G5. The land lane `.membership` goes in cut 1** (Review's ruling, which withdraws its earlier question). At #1740's head only two items take the land lane: the disconnect (`TransportAdapter+Flows.swift:243–261`, #1740) and the flip timeout (`:213–232`, #1740). A join start takes only its session's lane (`:268`, `:296`, #1740; on main too, since #546 B3-3d D1, `AdapterMachine+Membership.swift:16–19`). So the lane can go while joins still call the keeper directly. The flip timeout leaves it first (PR 1a), and then the disconnect leaves it (PR 1c). What remains until the join conversation is the shared cancel flag and `JoinAttemptEnd` (§3.1), not a lane.
- **G6. The anchors after #1740.** #1740 changes the disconnect's shape: the detach commits, the owed Task, the permanent end. B1, B2 and B6's `today` cells get a new pass at #1740's merge commit before 1c.

Two details for §6 Q3 and B6:
- Q3 in numbers: the keeper's core passes no `mailboxCapacity` (`R/LiveLandTurns.swift:274–276`), so its ordinary mail is capped at the default 8 (`SwiftStateTurns/TurnCore.swift:556`). Probed (P2, below), and the answer is yes: more than 8 can pile up, with no slow step needed.

  | Row | Posts | Refused | Highest queue |
  |---|---|---|---|
  | core: a receiver held in a step (`OwedActor`, capacity 8) | 9 | 1 (`ended s9`, never stepped) | 8 |
  | core control | 8 | 0 | 8 |
  | keeper, case 1: from one segment on the keeper's executor | 9 | 1 | 8 |
  | keeper, case 2b: a burst, each post its own segment on the keeper's executor, idle | 9 / 200 | 1 / 184 | 8 |
  | keeper, case 2b, with the executor held 200 ms (a slow step) | 9 / 200 | 1 / 192 | 8 |
  | keeper, case 2: the same burst from arbitrary threads, idle | 200 | 167 | 8 |

  The keeper's wake is a job queued behind the burst's jobs, so the keeper doesn't step between them. Limits: the posts are probe jobs, and `.relistEntries` stands in for the leave request, since `KeeperMail` has no leave case on main. They don't take the adapter's disconnect path, which cut 1 hasn't built. The real path may spread its posts more, so these counts show that a loss can happen, not how often.
- B6's rule has a run behind it: on #1740, the mutant K2-M1 cleared without the re-read and took the new session's sync cache.

**What stays in the adapter (connection-level):** the socket, its frames and close codes, the handshake, the flip timer's clock, lag, per-session caches. **What moves (land-level):** every decision in the "today" column that reads keeper facts. B4's timer stays in the adapter, since it measures the client's connection; what it ends is the keeper's call.

## 6. Open questions

- **Q1.** F1: file an issue now, or probe it first? Recommend: probe it (a hold between the two registers), then file it with the result.
- **Q3 (a turn-core gap; with Review, then the maintainer).** A fact that can't be refused: the turn core has no post that is never refused and has no fixed bound. An ordinary post is refused when the mailbox is full. A `MailCredit`'s or a `ReplyCredit`'s limit is fixed when the core is built, because the ring is preallocated (`SwiftStateTurns/TurnMailbox.swift:60`). `maxPlayers` is optional, so no bound exists to size them from. The options (a standing credit per session reserved at the request, a never-refused fact class in the mailbox, a coalesced outbox) and their costs went to Main and Review. This plan doesn't choose one, and R-O1's order while a fact waits depends on the choice. Review's ruling: the premise holds (under cut 1, not today). Review recommends (D): a slot reserved when the join is admitted, in a ring that grows at the reservation, plus one reply credit on the adapter's side. A fact class in the mailbox is the alternative. The maintainer decides. Review's points for (D):
  - An unspent `MailCredit` holds the keeper strongly, now for a whole membership, so every teardown path must release it.
  - The reservation happens before the flow's validate, because a link body may not call a port. A reconnect or a retry reserves again, per attempt.
  - A leave taken by a step's own `Turn.takeMail` must be queued again behind `.land`, in order. That needs a rule and a row.
  - The probe before any code: 1,000 sessions end at once with the keeper held. Every leave applies, in order, and after teardown neither actor is kept alive.
- **Q4 (the maintainer).** Cut 1's scope: the leave alone, keeping today's cancel for a pending join until the join conversation lands, or the leave with the join and its cancel (S2, S3). Review recommends the first. §5's rows B2–B5 are an inventory either way. Which step moves each row follows from this answer.
- **Q2.** `slotToPlayer` (`S:30`) is player-level and has no keeper counterpart (unverified). Is the slot connection-level (the adapter's encoding table) or land-level? Recommend: connection-level. It is an encoding detail of the adapter's frames, released on B6's reply.

## Pull requests

Pull requests: this one only (plan, guide and probe; documentation). Cut 1's code, in Review's order, after #1740 and #1741:
- **1a:** the flip timeout on its session's lane only. It's small, with no keeper change, and leaves the disconnect as the land lane's only user.
- **Q3's core piece**, if the maintainer's answer is one: its own Turn-core pull request, before 1b.
- **1b, the keeper side:** the leave request mail, the credit table and its teardown, the initialization gate, the `.leave` hold's new place (G3), rows c1-1 to c1-5 driven directly, and G2's probe first. No adapter path uses it yet.
- **1c, the adapter side:** the disconnect posts, and its reply is a step. The land lane, the lane handoff and the Task go. Rows c1-6, c1-7, change 4 made unconditional, B6's held-reply row, G1 and G2, and Q3's row on the real path: more than 8 bound sessions end in one burst, and every player leaves. The lint loses S1, and the guide's `TODO(cut 1)` lines are filled.
- **Then:** the join conversation (B2–B5, S2 with S3, R-O1 across both messages, R-O3), and S4 after #1665 cut 3.

## Probes

- The keeper-ordering rows O1–O3 (§5.1) are test rows, not plan probes: their results are quoted in §5.1 as run, and the rows are in #1744.
- [`Notes/plans/probes/2026-12-22-authority-map-cut1/P2-fact-loss.md`](probes/2026-12-22-authority-map-cut1/P2-fact-loss.md) and [output](probes/2026-12-22-authority-map-cut1/P2-fact-loss.out): Q3's loss, at main `d5ca3f8ae` plus a throwaway test pair (macOS, debug, Swift 6.4.2). An ordinary post past capacity 8 is refused and never steps, and a burst of facts on the keeper's executor loses them even when the machine is idle (the table in §5.2). Verified as executed. How often the real disconnect path loses facts is an **assumption** until 1c's row.
- Revision 0.2.1 cites `R/LandKeeper.swift:5238–5335` (`leaveBegin`'s immediate `.done`) and the existing row `droppedPendingLeaveCounts`, both from the implementer's reading. [`Notes/plans/probes/2026-12-22-authority-map-cut1/P1-authority-census.py`](probes/2026-12-22-authority-map-cut1/P1-authority-census.py) checks the first as anchor G4 ([output](probes/2026-12-22-authority-map-cut1/P1-authority-census.out)).
- Revision 0.2 adds three main lines (`R/KeeperLeaveFlow.swift:55`, `R/LiveLandTurns.swift:274–276`, `SwiftStateTurns/TurnCore.swift:556`), checked as anchors in P1 (rerun below). Its #1740 lines are at `8e3d2d459`, not on main, and P1 doesn't check them. Review read them, and G6 re-anchors them after #1740 merges.
- Revision 0.1 adds four cited lines (`R/KeeperModel.swift:589`, `R/KeeperMembership.swift:65–72` and `:83`, `TurnMailbox.swift:60`), checked as anchors in P1 (rerun below).
- [`Notes/plans/probes/2026-12-22-authority-map-cut1/P1-authority-census.py`](probes/2026-12-22-authority-map-cut1/P1-authority-census.py) and [output](probes/2026-12-22-authority-map-cut1/P1-authority-census.out): each `path:line` this plan cites for a writer or a decision, checked to hold the named text at main `d5ca3f8ae` (47 anchors at revision 0.2.1, 0 missing; the sources are unchanged from `d5ca3f8ae`). Source census only; no scheduling is inferred. Verified as a census. The claims marked "unverified" in §3 and §4 rest on source reading beyond the anchor, and are assumptions.
