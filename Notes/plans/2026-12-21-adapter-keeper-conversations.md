# The adapter and the keeper talk only through conversations (#546, #1335)

Status: open · revision 0.2.4 (#1741 Review r2: a land failure is answered by tier 2) · revision 0.2.3 (the maintainer's (a): engine-made exits owe the terminal reply) · revision 0.2.2 (Review's §5 GO shoulds: who registers the credit, the table's teardown, terminal replies by tier with `deinit` as a backstop only) · revision 0.2.1 (Review on §4: cut 1's receiver states, the late post, the lint's match) · revision 0.2 (§5 revised for Review's NOT YET on #1736: MF1, MF2, S1, S2) · read at main `5cb39bdcc`, with B3-1c PR 4's work in progress (`a2e0a1516`). This plan changes documentation only. Q-A and Q-B were decided by the maintainer on 2026-12-21 (§6); both are one core piece, built by the intake pull request.

## 1. Decision and scope

The keeper side of #1335's last box is on flows: join (F2), leave (F4c, #1439), drain (F5c) and initialization (F6c). What remains is how the adapter and the keeper reach each other.

**Rule (maintainer, 2026-12-21, recorded on #546).** The adapter and the keeper change each other only in one of two ways:
- **(a)** An owed command posts an input to the other machine's mailbox, with a reply credit. The receiver decides in its own turn, and its reply comes back as an input.
- **(b)** A core effect (`Turn.request` / `Turn.run`): keyed, cancellable and recorded, with its outcome as an input.

This is `handler-principles.md` rule 7's table, plus "a command never runs another machine's turn" (`cross-actor-turn-principles.md` rule 9).

**Done means:**
- no `interimAct`;
- no host Task that awaits another machine's method: `makeJoin`'s Task, the adapter's join completion Task, the keeper-leave Task (including PR 4's), the join answer's follow-up leaves;
- no host object or closure across the boundary: `attemptEnded`, `inserted`, and the shared cancel flag `callerCancellation` (P2).

**Terms (maintainer).** A *flow* is one machine's decision process. A *conversation* is an exchange between machines: each side runs its own flows, and the messages are posted inputs with reply credits, or core effects. This plan doesn't say "workflow". The conversation DSL is #1734 (after the test framework, before stage 5), out of scope here.

**Out of scope:**
- the keeper's sync request (`requestJoinSyncTurn`, B3-1c PR 5);
- the conversation DSL (#1734);
- machines other than the adapter and the keeper, which join the lint in stage 5.

## 2. Census (P1)

| Site | Today (main `5cb39bdcc`) | Target | What the receiver needs | Gap? |
|---|---|---|---|---|
| S1 disconnect leave (`keeperLeave`, TA:1862, :1866, :1870) | On main, the disconnect flow's `interimAct` worker. With PR 4, an owed `.keeperLeave` whose host Task awaits `KeeperOwner.leave` → `callNoted(.leave)` (KO:285). | (a): the adapter's commit step owes a post of `.leaveRequested(who, ticket, reply)` to the keeper's mailbox. The keeper begins its leave flow with no caller, as `takeoverLeave` does (KeeperLeaveFlow:130; `caller: nil`, FlowBuilder:1123). Its final step posts `.leaveReplied(ticket, outcome)` through the reply credit, and the adapter steps PR 4's `leaveCompleted`. | A posted-input intake on the keeper: a `KeeperMail` case (today only failure, void and relist, KM:715–732) and a reply credit into the adapter's mailbox (`MailCredit`, TurnMailbox:261; `reserveMail`, TurnActor:379). | Q-A |
| S2 join start (`runOwed(.startJoin)` → `keeper.makeJoin`, TA:246) | `makeJoin` wraps a Task (LandKeeper:1656) that awaits `callNoted(.join)` (KO:216). The adapter's completion Task awaits `handle.outcome()` and posts the credited `.joinAnswered`. `answerWork` (HostWork, TA:228) crosses into the keeper. | (a): `.joinRequested(call data, attempt identity, reply)` begins `KeeperJoinFlow` with no caller. `.joinReplied(identity, outcome, inserted: Bool)` returns. | The same intake. The join's reply carries `inserted` as data. | Q-A, Q-B |
| S3 join cancel and void (`handle.cancel()` sets `callerCancellation` and wakes through `.joinVoided`; the budget sets `attemptEnded` and calls `wakeVoidedJoins`, TA:2348, :2355) | Two shared host objects read by the keeper's steps (`callerCancelled`, KeeperJoinTypes:51). The mail only wakes; the flag decides. P2: the flag ends a join parked for its tick at the keeper's next step. | (a): `.joinCancelled(identity, reason)` as mail. The keeper's step ends the instance if it is before the insert and replies `voided` or `inserted`. That reply replaces the adapter's read of `markInserted` (TA:241). | Ending a flow instance by identity in a step (`flowEnd(where:)`, Flow:2487); P2's tick case must be covered. | Review: `flowEnd(where:)` reaches the tick-held join before its commit (KeeperJoinFlow:380), unprobed. Step 4's row j3 sends the cancel as mail into `flowEnd`, with the identity taken from `membership.joinAttempts`. |
| S4 join-answer follow-up leaves (`leaveForJoinAnswer`, TA:3899, in `runJoinAnswerOwed`'s Task) | A host Task runs the owed leaves in sequence. #1735 fixes its protection handoff meanwhile. | (a), on S1's intake: one `.leaveRequested` per owed leave, in the decision's order. The follow-up Task goes. | None beyond S1. | After #1665 cut 3 |
| S5 `requestJoinSyncTurn` (TA:439, :3761, :7651) | A host await. | Out of scope (PR 5). | — | — |
| S6 `wakeVoidedJoins`, `requestEntryRelist` (TA:1653), entry notices | Already posted mail (credits, the notice sink). | Kept. S3 absorbs `wakeVoidedJoins`. | — | — |

## 3. Order (maintainer, 2026-12-21)

1. **B3-1c PR 4** (Code-1): the disconnect's detach and clear, with an interim keeper-leave Task.
2. **The keeper's posted-input intake** (its own pull request, turn-core track, designed in §5): a `KeeperMail` request kind, a reply credit, and the callerless flow begin. No adapter path uses it yet; its rows drive it directly.
3. **Cut 1:** S1 on the intake, the guide, the lint and the conversation-table template (§4).
4. **The join conversation:** S2 and S3 together, since the cancel and the reply's `inserted` bit belong to the same conversation.
5. **S4:** after #1665 cut 3.

## 4. Cut 1

### 4.1 S1, the disconnect leave's conversation

| Step | From → to | Input | Receiver's possible states | Handling | Correlation | Cancel / teardown |
|---|---|---|---|---|---|---|
| 1 | adapter → keeper | `.leaveRequested(who, ticket, reply)`, posted by the owed command of the disconnect's commit step | live; initializing; draining, the request taken; draining, the request still in the mailbox when the drain finishes; ended before taking it | live: begin the leave flow with no caller. Initializing: the flow's gate waits for the initialization (today's `ensureInitialized`, KO:279, and the `.leave` hold, KO:282, become the gate; no host wait). Draining, taken: the taking step replies `.landClosed` (today's closed-intake answer, KO:286–289). Still in the mailbox when the drain finishes, or the keeper ends before taking it: an ended keeper still steps its mail (corrected 2026-12-22: neither the wake nor the take checks for an ended core; Review's probe on the real core). The taking step can't queue the request behind `.land` (the queueing returns false), so that step answers `landClosed`. The replier table's teardown answers the requests that are never taken (§5.4) | `ticket` = the disconnect item's ticket | The adapter's teardown ends its key. A reply that finds no current ticket is dropped. |
| 2 | keeper → adapter | `.leaveReplied(ticket, done / landClosed / failed)` through the reply credit | ticket current; superseded; ended | current: PR 4's `leaveCompleted` step; otherwise dropped and counted | `ticket` | A post is never refused (§5.1). One that lands after the adapter's core ended is stepped (corrected 2026-12-22, as row 1): it finds no current ticket and is dropped and counted. An ended issuer's credits leave its settle count. A late reply after PR 4's `.landEnded` changes nothing (as D18e pins today). |

**Invariant:** exactly one reply per request. The adapter acts on a reply only while its ticket is current, and the keeper never awaits the adapter.

### 4.2 The guide: `Notes/design/conversations.md`

Title: "Conversations between machines". Its intro names "cross-machine calls" as an alias. Each step cites cut 1's code by path:line:
1. The receiver's input kind and its reply credit (the keeper's request mail and the credit's type).
2. The sender's owed command: posted from the commit step, with no await (rule 6).
3. The receiver's flow: begun with no caller, a gate for its preconditions, and its final step posting the reply.
4. The reply input on the sender: its ticket checked in the step.
5. The tests: the conversation table's rows (one per receiver state), plus the invariant's rows.

A **Prior art** section maps our conversation kinds to primary sources (official documentation, not blogs):
- **Akka Typed, "Interaction Patterns":** tell; request-response with `replyTo`; ask; adapted response; a per-session child actor. `replyTo` corresponds to our reply credit.
- **Erlang/OTP `gen_server` cast and call, and monitors:** a call always gets an answer, including when the peer dies. That corresponds to the credit's guarantee of exactly one reply, or `.landClosed`.
- **Counter-examples:**
  - Orleans grain-to-grain awaits: a deadlock without `[Reentrant]`, interleaving with it;
  - Swift actor reentrancy.

  Together they show why a Task that awaits another machine is forbidden.

Each of our kinds names its closest pattern: request-reply (S1, S2) is Akka's request-response, and OTP's call; a fire-and-forget notice (S6, the entry notices) is tell, and cast; cancel by identity (S3) is a cancel message keyed by the request's identity.

Linked from `cross-actor-turn-principles.md` rule 9 and from `handler-principles.md` rule 7, with a one-line pointer in the `.agent/skills/SwiftStateTree` knowledge skill that covers the turn rules.

### 4.3 The lint

No Task in the adapter awaits another machine's method. **The match:** inside a `Task { }` body in a `TransportAdapter` file, an awaited call of an `AdapterKeeperPort` method or a `KeeperOwner` call, directly or through **one hop** into the adapter's own helpers (as `SiteShapeLint` follows one hop). Without the hop, S4 (`leaveForJoinAnswer`, a callee of `runJoinAnswerOwed`'s Task) isn't counted. In the `ActFreezeLint` style:
- today's sites are frozen in a list that only shrinks (P1: S1 through PR 4's Task, S2's completion Task, S4's follow-up Task, S5);
- cut 1 removes S1's entry from the list;
- other machines join the lint in stage 5.

### 4.4 Rows (cut 1)

- c1-1 … c1-5: one row per receiver state in step 1: live; initializing; draining with the request taken; draining with the request still in the mailbox when the drain finishes; ended before taking it. The last two drive request mail left in a keeper that ends, and require the terminal reply.
- c1-6, c1-6b: step 2's ticket current, and ticket superseded (dropped).
- c1-7: the invariant, one reply per request, including a teardown between the post and the reply, and a late reply after PR 4's `.landEnded` that changes nothing.
- c1-8: the lint refuses a new adapter Task that awaits a keeper method, directly and through one hop (a fixture with the call in an adapter helper the Task calls).
- Mutants: post without a ticket check on the reply (c1-6 red); reply twice (c1-7 red); remove the gate (c1-2 red).

## 5. The keeper's posted-input intake (step 2's pull request)

**What it adds:**
- a `KeeperMail` request kind for leaves (joins in step 4);
- a reply credit the request carries;
- the keeper's mail consumer, which begins the flow with no caller and keeps the credit with the instance;
- the instance's last step, which posts the reply through the credit.

**What it keeps:** the flows themselves, the drain's and the initialization's handling of a request that arrives in those states, and replay. A recorded run records the request mail and the reply; the replay steps them from the record.

**Roles.** The *issuer* is the core that reserves the reply credit; the reply lands in its mailbox (the adapter, in S1). The *replier* is the core that holds the credit and owes the post (the keeper).

**The core piece, decided by the maintainer (Q-A, Q-B) and refined by Review on #1736 (rev 0.2: MF1, MF2, S1, S2):**

**5.1 The contract and the credit.**
- The conversation's message types (request and reply) live where both sides see them, in `SwiftStateTree` or lower.
- **One reply enum per directed machine pair** (S2). A `Mail` that wraps replies declares the wrap once, with an associated `Reply` (`init(reply:)`), so it wraps one reply type. The adapter↔keeper contract therefore has one keeper→adapter reply enum, with a case per conversation (leave, then join).
- `SwiftStateTurns` gains `ReplyCredit<Reply>`, reserved on the issuer's core. Its post converts through the issuer `Mail`'s `init(reply:)`, bound by the generic type: no erased sink, no closure.
- **The reply-credit limit** (Main's lean; Q2 of the intake restate): reply credits have their own limit, separate from `mailCreditLimit`. A burst of conversations then can't take the four standing credits the keeper's safety relies on (`KeeperCredits.arm`).
- A nil `reserveReply` refuses the issuer's decision **before** its commit (the sender-side outcome: the decision refuses, it doesn't drop later).

**5.2 Where the credit lives, when the reply posts, and replay (S1).**
- **Where:** records and the model are plain data, so the credit object never enters a model. The request mail carries a plain token; the replier's host keeps the credit in a table keyed by that token, as the adapter keeps `joinAttemptHosts` beside its plain projection. The flow instance holds only the token.
- **Who registers it:** the issuer's host, through a synchronous port call into the replier's table **before** it posts the request. A request the replier takes therefore never lacks its credit.
- **The table's teardown:** the replier host's teardown empties the table. That releases the credits in 5.4's core-ends row.
- **When:** the instance's last step owes `.reply(token, reply)`. The host runs it after the step's final check, as it runs any owed command (rule 6): it looks up the credit and posts.
- **Replay:** a reevaluation keeper replays headless and has no issuer. It records the token, and its owed reply finds no credit in the table: dropped and counted. The issuer's recorded run has the reply mail at its key, which its own replay serves.

**5.3 Settle: the credit's transfer states (MF1).** Reuse `HostWork`'s transfer states (`HostWork.swift`: `accepted()`, `replied()`), not "busy until taken":

| State | When | The issuer's settle |
|---|---|---|
| in transit | reserved, the request mail posted, not yet taken by the replier's step | busy |
| accepted | the replier's step took the request (the replier's settle now covers the instance: its live key, or its own exemption for a tick-held join) | exempt |
| replied | the reply posted, its mail not yet taken by the issuer | busy |
| done | the issuer took the reply mail | gone |

"Busy until taken" would deadlock a settle-then-step driver on a request the replier holds for its tick: the issuer's settle never rests, so the tick is never issued. This is the #1665 plan's cut 2 item 3 (`2026-12-17-1665-host-work-settle.md`:110). The count drops at the take (Review: it matches `hasMail`, with no gap between the post and the take). Standing `MailCredit`s are not counted.

**5.4 One reply per request, on every terminal path (MF2).** A silent drop must not exist. **Rule: every terminal path answers, and not through `deinit`.** The contract's reply type requires a terminal case (for example `.replierEnded(reason)`). The paths answer in three tiers (Review, 2026-12-21):
1. **An exit with a step owes the reply explicitly.** The drain, `onFailure`, `flowEnd(where:)`, or a failure handled in a step owes `.reply(token, terminal)`, run after its final check like any reply. **The engine-made exits too** (the maintainer's choice (a), 2026-12-21, on #546; Review found the gap). A framework exit of a callerless instance that carries a reply token owes `.reply(token, terminal)` from the engine: the drain's end, `onFailure`, `flowEnd(where:)` and the framework's own exits. This is built in the intake pull request's core piece, beside the credit.
2. **No step: the table's teardown.** When the replier's host tears down, every credit left in its table gets the terminal reply.
3. **A backstop only:** a credit released unspent by `deinit` posts the terminal reply and asserts in DEBUG. A row that reaches it is a bug in tier 1 or tier 2. This is Erlang/OTP's monitor `DOWN`, which a caller gets when the peer dies, and Akka's `ask`, whose requester always gets an answer or a failure. The paths:

| Terminal path | The requester's reply |
|---|---|
| The replier refuses at its drain or its initialization | an explicit reply from the refusing step (`.landClosed`), as today's closed intake answers (KO:286–289) |
| A land failure ends the replier's instances (`flowEndAll`, its `onFailure`) | tier 2: the ending step's final check fails on the failed land, so its staged terminal replies are dropped with the step's other owes; the replier host's teardown answers every credit left (#1741 row c12) |
| `flowEndAll` on a failed land (the land's end after a failure) | none owed by the step (its final check fails); tier 2, as above |
| `flowEnd(where:)` ends one instance | tier 1: the ending step owes the terminal reply |
| The replier's core ends (`endAll`, destroy) with the request mail still unread | tier 2: the replier host's teardown posts for every credit left in its table |
| The instance's last step fails its final check (the owed post never runs), or a fail-stop | tier 2: the replier host's teardown posts the terminal reply |
| `reserveReply` at the limit | none owed: the issuer's decision refuses before its commit (5.1) |

Rows:
- r5a: one row per path above. The requester gets exactly one reply, and no row reaches the `deinit` backstop (its DEBUG assertion would fire).
- r5a': c12, `flowEndAll` on a failed land owes nothing and the instance ends; the teardown answers (tier 2).
- r5b: a double post traps (cloud).
- Mutants:
  - drop the teardown's posts: r5a's core-ends row is red, because the requester is never answered (PR 4's disconnect caller, which the router's forward shutdown waits on), or the backstop's assertion fires;
  - drop a tier-1 owe (`flowEnd(where:)`): its row is red;
  - skip the engine's exit owe for a callerless instance with a token: the drain, `onFailure`, `flowEnd(where:)` and framework-exit rows are red.
- r5c: each engine-made exit (the drain, `onFailure`, `flowEnd(where:)`, a framework exit) produces exactly one terminal reply for a callerless instance with a token, and none for an instance without one.

**5.5 Settle rows (MF1).**
- r4a, the #1666-A1-like transit row: busy in transit, exempt once accepted, busy from the post until the take.
- r4b: a tick-held request. The issuer's settle reads settled until the tick, then busy after the reply posts.
- r4c: a standing credit doesn't block rest.
- Mutants:
  - count accepted as busy → r4b red (the deadlock);
  - drop the count at the post instead of the take → r4a red;
  - count standing credits → r4c red.

The intake pull request builds 5.1–5.5 together, on the turn-core track. No adapter or keeper wiring goes in it.

## 6. Open questions

**Q-A, decided (maintainer, 2026-12-21): option A1, the reply-typed credit in SwiftStateTurns (§5).** Review found the gap: `MailCredit` is typed by the receiver's `Mail`, and owes and records are plain data, so the only shape today is a host table plus an erased sink. The options that were weighed:
- **A1. A port-level reply credit in SwiftStateTurns:** a `ReplyCredit<Reply>` that the sender builds from its own `MailCredit<Mail>`, with the mapping from `Reply` to `Mail` fixed at reservation. The receiver holds only `ReplyCredit<Reply>`, with `Reply` defined in the receiver's module, so the keeper knows only its reply type.
- **A2. A generic owed "post" command:** the receiver's commit step owes `.post(credit, reply)`, and the host runs it after the final check as it runs any owed command. Needs A1's type, or an existential credit.
- **A3. An engine-level step output:** the flow engine treats "post through this credit" as a first-class output of the final step, ordered with the step's other outputs and recorded.

**Q-B, decided (maintainer): the first way below. The settle counts unspent reply credits as outstanding work on the receiver (§5).** Review's finding: The settle ignores reserved credits: `hasMail` counts stored mail only. If `answerWork` is replaced by the credit alone, #1666's gap returns. Two ways out, to be decided with the intake's design:
- the settle counts unspent reply credits as outstanding work;
- `answerWork` holds until the reply's post, as it does today until `.joinAnswered`.

**Q-C (Main: yes).** `ensureInitialized` and the `.leave` hold become the leave flow's gate.

**Q-D (Main: the adapter only).** Lint scope: the adapter now, every machine in stage 5.

## Pull requests

- **Intake** (milestone "Conversations (cross-machine exchanges)"): the keeper's posted-input intake: the request mail, the reply credit (Q-A's choice), the callerless begin and the reply post; Q-B's accounting. After B3-1c PR 4.
- **Cut 1** (milestone "Conversations"): S1 on the intake (§4.1), `Notes/design/conversations.md` with its Prior art section (§4.2), the adapter Task lint (§4.3), and rows c1-1 to c1-8.
- **The join conversation** (Turn core): S2 and S3 together, with row j3.
- **The follow-up leaves** (Turn core): S4, after #1665 cut 3.

## Probes

Probes: none — revision 0.2.4 corrects §5.4's land-failure tier to the code #1741 reviewed, pinned by row c12; it adds no other claim.

Probes: none — the 2026-12-22 correction of §4.1 (an ended core still steps its mail) quotes Review's probe on the real turn core, recorded in `2026-12-22-authority-map-cut1.md`'s Probes; this plan adds no claim of its own.

Probes: none — revision 0.2.3 records the maintainer's tier-1 decision and adds no claim about the code.

Probes: none — revision 0.2.2 folds Review's two §5 shoulds and adds no claim about the code.

Probes: none — revision 0.2.1 folds Review's §4 comments (receiver states, the late post, the lint's one hop) and adds no claim about the code.

Probes: none — revision 0.2 revises §5 by Review's findings (the credit's transfer states, the terminal reply on drop, where the credit lives, one reply enum per pair) and adds no new claim about the code beyond those Review checked.

Probes: none — revision 0.1 records the maintainer's Q-A and Q-B decisions and adds no claim about the code.

Probes: P1-census and P2-cancel-after-intake (main `5cb39bdcc`).

- [`Notes/plans/probes/2026-12-21-adapter-keeper-conversations/P1-census.md`](probes/2026-12-21-adapter-keeper-conversations/P1-census.md) and [output](probes/2026-12-21-adapter-keeper-conversations/P1-census.out) list every adapter→keeper site (S1–S6) and the receiver-side mechanisms the plan uses: `KeeperMail`'s cases, the callerless flow begin, `MailCredit` and `reserveMail`, `flowEnd(where:)`. Source census; no scheduling inferred. Verified.
- [`Notes/plans/probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.md`](probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.md) and [output](probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.out) record a throwaway test. A join past intake, parked for its tick, with `attemptEnded == nil`, is voided by its caller's cancel at the keeper's next step (`CancellationError`, never inserted). A wake alone doesn't end it. Verified, as executed. That a `.joinCancelled` mail ending the instance by identity also covers the parked case is an **assumption**, pinned by step 4's row j3.

Parked on #1734, out of scope: a mailbox directory, and flows inline in a conversation.
