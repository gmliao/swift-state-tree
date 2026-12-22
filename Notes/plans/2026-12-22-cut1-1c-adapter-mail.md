# Cut 1, step 1c: the adapter sends an attempt's messages by mail, per land (#546)

Status: open · revision 0.1 (Review's first read: `JoinAttemptEnd` stays as the mailbox, the expiry before the admission, a success answered at J's reply, the mode in 1c-2, the adapter's settle, sessions bound without a start, the router's clean-up after a stale admission) · revision 0 (Code-2; for Review before any code) · read at main `3a389f48` (#1760 merged; #1764, 1c-0's budget step, in CI). Base documents: `2026-12-22-authority-map-cut1.md` (#1746), §5.3 to §5.9, and `2026-12-22-cut1-1b-keeper-side.md` (1b's keeper half). This plan holds only what 1c adds: how a land chooses its mode, the adapter's half, the pull requests and their rows. Where they differ, this one holds for 1c.

`T/` is `Sources/SwiftStateTreeTransport/`. "Assumption" names the row or the probe that settles it.

## 0. Open points (for Review and Main)

- **O1. Where the mode is chosen** (agreed by Review, in 1c-2). A `package` parameter, `membershipChannel: .calls | .mail`, on `TransportAdapter.init` and on `LandManager`'s land creation (`T/LandManager.swift:631`). The default is `.calls`, and nothing public changes in 1c. 1c-flip changes the default; a public setting, if any, is 1c-flip's question.
- **O2. J's reply type before 1b-4** (Review: yes from its side; Code-1's call, asked). 1c-1 writes the adapter's attempt record against both replies' types. E's type comes with 1b-3. Can J's type also land in 1b-3 (the type only, no path), so that 1c-1 needn't wait for 1b-4? Code-1's call.
- **O3. What names the attempt for the router in mail mode** (agreed by Review). The router's attempt number (`routerAttempt`, #548): the router has it, and it is unique per router. The budget's query in mail mode is `.joinBudgetExpired(session, routerAttempt:)`.
  - **The expiry before the admission** (Review's must-fix 2). The router binds the adapter first, then awaits (`preparePlayerSession`, the encoding), then calls `admitJoin`; the budget can run out in between. Today the expiry marks the shared end and `admitJoin` refuses when it finds the mark (#242). In mail mode the expiry's step finds no record. So it writes the attempt down as ended, by session and attempt number (`expiredBeforeAdmission[session] = attempt`), and `admitJoin`'s step refuses an attempt it finds there, posting no J. The mark goes when that admission arrives and is refused, or when the session's next attempt (a higher number) starts, or when the session's disconnect is applied: at most one per session. Row C5.
- **O4. Every end of a router's session reaches the adapter.** In mail mode the router's synchronous `markEnded` (B2) goes away, and an attempt's end reaches the adapter only through the forward. `removeSession` has four callers (`T/LandRouter.swift:389` disconnect, `:548` shutdown, `:630` a land's stop, `:1799` a refused handshake). Each forwards to the adapter of the instance the session was bound to (`forwardDisconnect`'s Task, or `leaveAndClose`'s `disconnectRanToResult`). A session that is still in its land lookup has no adapter, and no attempt there. Review reads the same. Census P1 checks it at 1c-2's base, including that no caller removes a session with an attempt but no `bound`. The other way a bound session ends its attempt, `endAttempt` (`T/LandRouter.swift:1423`, sixteen calls), runs only before the binding or after the adapter answered the admission (the handler's outcome, or the budget's decision), so the adapter's attempt has already settled there. From the source; P1 lists each call.
- **O5. Bug #1763's rule, if the maintainer chooses it:** "when a land fails, the adapter ends its membership in the step that learns of the failure; from then on nothing in the adapter waits for an answer from that keeper". #1746 §5.3.1's exception for the land's permanent end then also covers its failure, whichever the adapter learns first. Today's path has a fix of about ten lines with six rows (Main, in #1763), which can land on its own before 1c. 1c then owes only the mail-mode part (rows D1–D4, D3 above all). If the rule isn't chosen, section D drops out, and mail mode keeps today's behaviour at a failure.

## 1. Scope

1c gives the adapter a second way to run a join attempt: by mail, through 1b's keeper entrance. A land is created in one mode for its whole life (#1746 §5.9):
- **Calls** (the default in 1c): today's path, unchanged. `makeJoin` with its `attemptEnded` and `inserted` closures, `JoinAttemptEnd` and its lock, the router's `markEnded`, the void's wake, the `.membership` lane and its hand-off, the disconnect's Task, and S4's leave calls.
- **Mail:** none of the closures, the stage or `ended` of `JoinAttemptEnd`, the router's `markEnded`, the void's wake, the `.membership` lane or the disconnect's Task (A6 lists them). `JoinAttemptEnd` itself stays, as the router's and the adapter's mailbox (A6). Every adapter-made message about an attempt is J or E, posted as an owed command of the step that decided it. Its replies come back as adapter inputs.

So "no two channels side by side" holds per land, and the default's behaviour doesn't change in any of 1c's pull requests.

## 2. What the adapter has to change (mail mode)

**A1. The attempt's record** (#1746 §5.3.1). A plain record in `AdapterSessions`, by session and start key: the stage, "end posted", J's reply, E's reply, and g once inserted. After a success it becomes the member's record and stays until the member's E settles. Today's code drops the record at the first answer (`.dropJoinAttempt` in `decideJoinAnswer`), so in mail mode the drop moves to "settled". This is the attempt's one writer (B2, B4): its stage, `ended` and start key are written only in the adapter's steps.

**A2. Posting J and E.** J is posted by the start's step, once the start's checks pass. E is posted by the step that decides the end: a disconnect, a supersede, the budget's expiry past `ledgerRead`, the router's end, or S4's `refusedAtAnswer`. A second end of the same attempt is a DEBUG assert there (§5.3), and a release build counts it. Both are owed commands, so an end can't overtake its join (§5.3, "Order").
- **A session bound without a start** (a host's direct registration, `registerSession`, test-only): it has no start key. Its end is an E that names the entry's generation alone (#1746 §5.3, "Identity and match"). Row r6.

**A3. The replies as inputs.** The adapter issues both conversations, and the keeper replies. J's reply and E's reply are inputs whose step writes A1's record, and answers the router when the attempt settles (§5.3.1). A late reply after the land's end is dropped and counted.

**A4. The router's answer, by case** (Review's must-fix 3).
- **A success** (`inserted(g, admitted: true)`, no E posted): answered at J's reply. The record becomes the member's and settles with the member's end, possibly hours later (#1746 §5.3.1, row 5e).
- **A refusal or an ended attempt:** if E was posted, the answer waits for E's reply (H1: a refusal whose entry is being left is answered after that leave, so a retry on the same session finds the entry gone). If not, it goes out at J's reply.
- The router's shutdown reads E's reply for `disconnectRanToResult` (`T/LandRouter.swift:596`).
- **What stays in the router after the admission** (Review's should). When the attempt is no longer current after `admitJoin` returns (`T/LandRouter.swift:1206`, after `.afterAdmit`), the router calls the adapter's disconnect for this connection. In mail mode that is the cover for a session that ended after the binding, whose forward reached the adapter before the admission did (the forward found no record, and the admission's step found no mark). Today the synchronous `markEnded` voids that join. In mail mode the player joins and then leaves: OnJoin, then OnLeave, a consistent pair like row 5a. Row C6.

**A5. The budget in mail mode** (1c-0's step, B1). The same step reads A1's stage instead of `JoinAttemptEnd`'s:
- at `ledgerRead` it ends the queued start, as today;
- past it, it posts E with `timedOut`, and the router's answer is the timeout;
- after the admission, it leaves the join alone.

The void's wake goes away: E's input ends the parked join (1b's k3). Before the admission, the mark of O3.

**A6. `JoinAttemptEnd` in mail mode: what stays, what mail mode doesn't touch** (Review's must-fix 1; #1746 §5.4 keeps the mailbox part: "`JoinAttemptEnd` keeps those fields and loses its two closures").
- **Stays (the router's and the adapter's mailbox), read after the join's end is decided:**
  - the flip, `isFlipped` (`T/LandRouter.swift:931`) and the answer armed for its end (`armFlipEnd`);
  - the two prebuilt frames, for a supersede (4017) and a removal (4018);
  - `isAnsweredByClose`;
  - the start key, which `takeRouterAnswer`, `forgetFlipWaiter` and the final frame compare.
- **Mail mode doesn't touch:** `ended` (`markEnded`, `isEnded`), the stage (`advance(to:)`, `stage`), `expire()`, `markInserted`/`isInserted`, and the two closures (`attemptEnded`, `inserted`). The attempt's stage and its end live in A1's record instead.
- **Nor the old disconnect:** in mail mode a disconnect takes no place on the land-wide lane and starts no Task that awaits the keeper's leave. Its end is E.
- **Nor the rest of the old path:** no `wakeVoidedJoins`, no `.membership` lane item for a join, no Task that posts J or E.

C2 pins that no mail-mode path reads or writes the second group, and that a mail-mode disconnect takes no land-lane place.

**A7. What the adapter's settle reads in mail mode** (Review's should). The harness settle of a mail-mode land isn't settled while:
- a conversation the adapter issued has no reply yet (its outstanding replies, #1741's credit table);
- an input of the adapter's core is released but not yet stepped, behind a full release batch (64 waits per batch). #1765 gives the keeper that check; Code-1's probe showed the keeper's settle answered too early with more than 64 released joins. The adapter's half is 1c's, pinned by Q3's row of 100 ends at once (r7).

## 3. Pull requests

Each leaves the default (calls) behaviour unchanged. Each adds rows in mail mode, and the calls-mode suites stay green as they are.

| # | Content | Needs |
|---|---|---|
| 1c-1 | A1's record and A3's reply inputs as pure adapter-machine steps, driven directly the way 1b drives the keeper: the state table's adapter half. No mode yet: nothing selects these steps outside the rows (Review's should). | 1b-3 (E's reply type, the credit), and J's reply type (O2) |
| 1c-2 | The mode (O1), with the path it selects: A2's posts, A4's router answer, A5's budget, O3's attempt name and its mark, A7's settle, B2 and B4 in mail mode. Mail mode is open to tests and opted-in lands. | 1b-4 (J by mail), 1c-1, census P1 |
| 1c-3 | The test fixtures run both modes (a parameter on the shared fixtures). The c1 rows, G1, G2, B6's held-reply row, Q3's real-path row and lint S1–S4 run in mail mode. | 1c-2 |
| (1c-D) | #1763's mail-mode rows, if O5 is chosen. They go with 1c-2 if the calls-mode fix has merged by then, and otherwise follow it. | O5 |

1c-flip (the default becomes mail) and 1d (the old path's deletion) are their own pull requests (§5.9). §5.7's W1–W5 gate 1c-flip, not 1c (agreed by Review, since calls stay the default). #1746 §5.7 still says "before 1c merges" (`2026-12-22-authority-map-cut1.md:332`); that line changes to 1c-flip in the next pull request that edits that file (#1765 or a later one), not here, to keep this one free of the conflict on it.

## 4. Rows

One mutant per rule; the mutant must turn the row red for its own reason. "Both" means the row runs in both modes.

**1c-1, the record, driven directly (mail):**
- r1: the no-E table. `inserted(g, true)` → bound, success, member's record; `inserted(g, false)` → E posted `refusedAtAnswer`, answer after E; `denied`/`stale`/`refused` → settled with the reason; `failedAfterAdmission` → the admission undone; `landClosed` → `landClosed`.
  - Mutant: drop the record at J's reply, as today.
- r2: the state table's rows 2 to 7, in both reply orders. One answer to the router, the record kept until both replies settle.
  - Mutant: answer at the first reply.
- r3: J's refusal reason is ignored once E is posted (the drain exit's `landShuttingDown`).
  - Mutant: answer with J's reason.
- r4: a late reply after the land's end is dropped and counted.
  - Mutant: apply it.
- r5: a member with a rejoin in flight, and a rejoin twice then a disconnect. One member record, at most one waiting on an end, one end posted for the newest attempt.
  - Mutant: keep A1's record after A2's admission.

**1c-2, the whole path (mail), from #1746 §5.6:**
- j1, j2, j4, j5, j6, j7, j8, j9 and G-J, end to end.
- The state table's rows with real timing holds: 2 (g0's leave held), 5a (E untaken past 8 mails), 5a′, 5b, 5c, 5d, 7, the late success, J's reply held while the budget fires, and more than 64 requests.
- C1–C4, the attempt's one writer:
  - **C1 (both):** a disconnect lands between J's start and its `keeperStarted`/`admitted`. Never admitted after the end, one answer, no player left with no session.
    - Mutant, calls: drop `markEnded` in `removeSession`.
    - Mutant, mail: post E from a Task.
  - **C2 (mail, lint or structural):** no `JoinAttemptEnd`, no closures, no void wake, no lane item for a join in a mail-mode land.
    - Mutant: construct a `JoinAttemptEnd` in mail mode.
  - **C3 (both):** the budget against J's progress in A5's three windows. One answer each, and past `ledgerRead` the router gets the timeout.
    - Mutant, mail: the stage written outside the reply's step.
  - **C4 (mail):** J's reply and the budget in the same window, both orders. The first step decides.
    - Mutant: decide `outcomeReceived` outside the reply's step.
  - **C5 (mail):** the budget expires between the router's binding and the admission. One timeout, no J posted, the mark gone after the refused admission.
    - Mutant: no mark (the late admission posts J).
  - **C6 (mail):** the session ends after the binding, and its forward reaches the adapter before the admission. The join is admitted, then left by the router's clean-up (A4): OnJoin then OnLeave, one answer, no player left with no session.
    - Mutant: the router skips its clean-up when the attempt isn't current.
  - **C2 also:** a mail-mode disconnect takes no land-lane place and starts no Task awaiting the keeper's leave.
    - Mutant: queue the disconnect on the land lane.
- **r6 (mail):** a session bound without a start (`registerSession`) ends: E names the entry's generation alone, and the entry leaves once.
  - Mutant: E carries no match.
- **r7 (mail), the adapter's settle:** 100 bound sessions end at once (Q3's real-path row, more than 64 released inputs). The harness settle returns only after every E's reply has arrived and every released input has stepped; every player leaves once.
  - Mutant: the settle ignores released inputs behind a full batch.
  - Mutant: the settle ignores outstanding replies.
- The budget rows of #1764 (`JoinBudgetStepTests`, R1-b among `JoinStartEndTests`) in both modes.

**1c-D, if O5 is chosen (both, D3 mail only):**
- **D1:** the land fails while an OnLeave resolver is held. The others are closed with 4016, finalize and destroy run, and the land ID can be joined again.
  - Mutant: membership ends after the held leave.
- **D2:** a join in flight at the failure is answered once, `landClosed`. Its late reply is counted.
  - Mutant: wait for J's reply.
- **D3:** E posted before the failure. The record drops at the failure without waiting for E's reply; a late reply is counted.
  - Mutant: keep the record until E's reply.
- **D4:** a stop while a leave is held, then the failure. Destroyed once.

## 5. What waits for 1b-3 and 1b-4

- **1b-3** (E by mail, the credit table and its teardowns, the match rule): 1c-1's record needs E's reply type and the credit. 1c-2's E posts need the whole of it.
- **1b-4** (J by mail, its begin, its accept): 1c-2's J post and the end-to-end rows j1, j2, j9 and G-J need it. 1c-1 needs only J's reply type (O2).
- **Neither:** census P1, and this plan's review. 1c-1 can start on the record's steps once 1b-3's reply types are there (Review).

## Probes

- To run before 1c-2 (not run yet):
  - P1, the census for O4: every `removeSession` caller at 1c-2's base, whether it forwards an end to the adapter, and whether any removes a session that has an attempt but no `bound`.
  - #1746's P6: the copies of the start key after a record settles.
  - #1746's P7: the rows that need an end not yet taken.

Probes: none — revision 0.1 folds Review's first read, from the source at `d48353483`'s base; its new claims (O3's mark, A4's cases, A6's split, A7's settle) are each pinned by a row with a mutant (C5, C6, C2, r6, r7), and P1 remains before 1c-2.

Probes: none — revision 0 is a plan from source reading at `3a389f48` and the two base documents; its load-bearing assumptions (O4, A4's settle order) are named with the census or row that settles them before code.
