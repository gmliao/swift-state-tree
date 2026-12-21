# The adapter and the keeper talk only through conversations (#546, #1335)

Status: open · revision 0.1 (Q-A and Q-B decided) · read at main `5cb39bdcc`, with B3-1c PR 4's work in progress (`a2e0a1516`). This plan changes documentation only. Q-A and Q-B were decided by the maintainer on 2026-12-21 (§6); both are one core piece, built by the intake pull request.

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
| 1 | adapter → keeper | `.leaveRequested(who, ticket, reply)`, posted by the owed command of the disconnect's commit step | live; initializing; draining; ended | live: begin the leave flow with no caller. Initializing: the flow's gate waits for the initialization (today's `ensureInitialized`, KO:279, and the `.leave` hold, KO:282, become the gate; no host wait). Draining or ended: reply `.landClosed` (today's closed-intake answer, KO:286–289) | `ticket` = the disconnect item's ticket | The adapter's teardown ends its key. A reply that finds no current ticket is dropped. |
| 2 | keeper → adapter | `.leaveReplied(ticket, done / landClosed / failed)` through the reply credit | ticket current; superseded; ended | current: PR 4's `leaveCompleted` step; otherwise dropped and counted | `ticket` | An adapter core that ended retires its credits; a post after that is refused and counted. |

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

No Task in the adapter awaits another machine's method, by the same rule as the `ActFreezeLint` style:
- today's sites are frozen in a list that only shrinks (P1: S1 through PR 4's Task, S2's completion Task, S4's follow-up Task, S5);
- cut 1 removes S1's entry from the list;
- other machines join the lint in stage 5.

### 4.4 Rows (cut 1)

- c1-1 … c1-4: one row per receiver state in step 1 (live, initializing, draining, ended).
- c1-5, c1-6: step 2's ticket current and ticket superseded (dropped).
- c1-7: the invariant, one reply per request, including a teardown between the post and the reply.
- c1-8: the lint refuses a new adapter Task that awaits a keeper method.
- Mutants: post without a ticket check on the reply (c1-6 red); reply twice (c1-7 red); remove the gate (c1-2 red).

## 5. The keeper's posted-input intake (step 2's pull request)

**What it adds:**
- a `KeeperMail` request kind for leaves (joins in step 4);
- a reply credit the request carries;
- the keeper's mail consumer, which begins the flow with no caller and keeps the credit with the instance;
- the instance's last step, which posts the reply through the credit.

**What it keeps:** the flows themselves, the drain's and the initialization's handling of a request that arrives in those states, and replay. A recorded run records the request mail and the reply; the replay steps them from the record.

**The core piece, decided (Q-A, Q-B):**
- **The contract:** the conversation's message types (request and reply) live where both sides see them, in `SwiftStateTree` or lower.
- **The reply credit:** `SwiftStateTurns` gains a credit typed by the contract's reply. The receiver's `Mail` declares the wrap (for example `init(reply:)`), and the core converts when it posts. There is no erased sink and no closure.
- **Settle:** the settle counts unspent reply credits as outstanding work on the receiver. Row: as #1666's A1, a request whose reply isn't posted yet keeps the receiver busy.

The intake pull request builds both, on the turn-core track.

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

Probes: none — revision 0.1 records the maintainer's Q-A and Q-B decisions and adds no claim about the code.

Probes: P1-census and P2-cancel-after-intake (main `5cb39bdcc`).

- [`Notes/plans/probes/2026-12-21-adapter-keeper-conversations/P1-census.md`](probes/2026-12-21-adapter-keeper-conversations/P1-census.md) and [output](probes/2026-12-21-adapter-keeper-conversations/P1-census.out) list every adapter→keeper site (S1–S6) and the receiver-side mechanisms the plan uses: `KeeperMail`'s cases, the callerless flow begin, `MailCredit` and `reserveMail`, `flowEnd(where:)`. Source census; no scheduling inferred. Verified.
- [`Notes/plans/probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.md`](probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.md) and [output](probes/2026-12-21-adapter-keeper-conversations/P2-cancel-after-intake.out) record a throwaway test. A join past intake, parked for its tick, with `attemptEnded == nil`, is voided by its caller's cancel at the keeper's next step (`CancellationError`, never inserted). A wake alone doesn't end it. Verified, as executed. That a `.joinCancelled` mail ending the instance by identity also covers the parked case is an **assumption**, pinned by step 4's row j3.

Parked on #1734, out of scope: a mailbox directory, and flows inline in a conversation.
