# Cut 1, step 1b: the keeper takes an attempt's messages by mail (#546)

Status: open · revision 0.5.2 (Review's round on 1b-4 with the second model's: the detach ends mailed joins, the port takes the token from the credit) · revision 0.5.1 (1b-4: the existing join suites sent through the mail once, P2; a cancellation keeps its text) · revision 0.5 (1b-4's pull request: what the mailed join needed) · revision 0.4.1 (Review's round on 1b-3: the end's match is one value) · revision 0.4 (1b-3's pull request: the replies are one type, how a teardown runs, and what an end before the start meets, G8) · revision 0.3.1 (Review's round on 1b-2: the settle between two release batches; k0's shared key) · revision 0.3 (1b-2's pull request: what an intake that runs later than the begin needs, G6) · revision 0.2 (1b-1's pull request: J's post decided by the maintainer; the core's end drops the pending inputs before it answers their waits, G4) · revision 0.1 (Review's first round: a wait whose record is in flight outlives the core's end; which credits a teardown takes; an end needs no initialization wait, and the holds stay with the calls) · read at main `d63669c38`. Base document: `2026-12-22-authority-map-cut1.md` (#1746), §5.3 to §5.9. This plan holds only what 1b adds to it: the gaps found by reading that document against the keeper, Review's rulings on them, the rows and the pull request split. Where the two differ, this one holds for 1b.

`R/` is `Sources/SwiftStateTree/Runtime/`. "Verified" points to a probe below. "Assumption" names the row that settles it.

## 1. Scope

1b gives the keeper a second entrance for a join attempt's two messages: the join request J and the attempt's end E, as mail with a reply credit. The facade's calls stay as they are, for hosts and for today's adapter. No adapter path posts yet, so main's behaviour doesn't change.

**Decided by the maintainer, 2026-12-22:** J uses the never-refused post, as E and the cancel do. Joins count in the gate of 100 at once (#1746 §6.1).

**Needs first:** the guaranteed post (#1754), and "who a flow answers" (Code-2's core pull request), for the type a reply goes to. Its working name is `ReplyTarget`: a caller, a conversation (its token), or nobody.

## 2. What the keeper has to change

**G1. Mail before the attach.** A facade call starts the land first (`startOwned`, `R/LiveLandTurns.swift:383`); a posted mail doesn't. In production the keeper's init starts it, and the adapter's attach binds the side store and starts `.land` (`bindOwned`, `:368`). Before the attach, `queue(_:behind: .land)` returns true, because it returns false only once the core has ended, and the input would step with the side store unbound.
- Rule: no attempt message is posted before the attach. The keeper's mail step stops the process on one in DEBUG, and answers `landClosed` in release.

**G2. A keeper whose initialization nobody started.** Only tests build one (`startsInitialization: false`, `LandKeeperTesting.defersInitialization`). Today their first join or leave starts it.
- Rule: those fixtures start it themselves before they post.

**G3. An end while the land drains.** Today a leave that finds the intake closed never steps, and its caller gets a success (`R/KeeperOwner.swift`, `leave`). By mail it steps, because `.land` can still be queued behind until the core ends.
- Rule: look the entry up first. If it is there, the leave's own outcome is the answer; a leave dropped by the drain already ends as `landClosed` (`droppedByDrain`). Only the "no entry" answer changes: `nothing`, or `landClosed` while the land drains.
- A check in front of the lookup would skip the removal and the bookkeeping a leave does today.
- Accepted inexactness: a player kicked before the drain also reads as cut. Neither answer leaves an entry behind.

**G4. Most leaves aren't flows.** Only a leave whose OnLeave has resolvers begins one (`leaveDriveOrFlow`, `R/KeeperMachine.swift:3741`). The others end in their step, or on a tickless land wait for their input turn (`awaitCoreInputTurn`, `:3830`).
- Rule: `KeeperContinuation.reply(InputID?)` (`:481`) takes a `ReplyTarget`. `continueAfterLeave` (`:3813`) stays the one place that answers a leave.
- A token has one owner at a time: the flow's record, or a continuation. The flow's handoff moves it, and the engine sends nothing after that.
- `leaveDriveOrFlow` reads `caller == nil` as "the takeover's leave". It becomes "answers nobody", or a mailed end would run the takeover's flow and never be answered.
- What the engine guarantees inside a flow, the wait table must give outside it: every exit answers. A wait whose input is dropped already gets `landClosed` (`answerDroppedCoreInputWaits`, `:3889`).
- **At the core's end.** Two kinds of wait can be in the table when `endCore` (`:1705`) runs:
  - *Its record is in flight:* the leave has been applied, and `.recordTaken` (`:819`) still steps after the end and answers it. It stays, and is answered there.
  - *No record in flight:* nothing will answer it. A caller is answered by the core; a token isn't. An input still pending is dropped at the end, and its wait is answered `landClosed` (rev 0.2). Answering alone isn't enough: when another input's record is in flight, its `.recordTaken` drains on, so the leave answered `landClosed` ran on the ended core. k13's mutant without the drop shows it. Production's end never finds one, because a finished drain has dropped them (`dropPendingInputs`); only a test's early end does. `endCore` asserts in DEBUG that no wait is left after the drop.

  This is the rule `endCore` already has for the action slots' readers (`:1746`, "a reader whose record is in flight keeps waiting"). Answering every wait there would answer an applied leave twice. From the source; row k13 pins it, red first.
- **The settle.** An accepted credit is the keeper's to settle. A token waits for an input turn only on a tickless land, whose input drain is then scheduled, and `harnessSettle` isn't settled while `inputDrainScheduled` is set (`R/KeeperHarnessSettle.swift`). **Assumption**, settled by row k9: that flag covers the wait to its end.

**G5. The join's side row is keyed by its caller.** `joinRows` is keyed by `InputID` (`R/KeeperFlows.swift:263`), and `.join` stops the process without a caller (`R/KeeperMachine.swift:919`).
- Rule: the key is the attempt number, for both entrances. Not one key per entrance.

**G6. What the facade does around the call.** Besides the wait for the initialization, `KeeperOwner` holds at `.join` (`:209`) and at `.leave` (`:282`), counts a join refused before intake (`:516`), maps a failed initialization to `landShuttingDown`, and builds the test harness's marks.
- **The initialization wait, for a join:** the join flow gets a first gate for it. A call passes it at once, because the facade has waited already. A failed initialization refuses there, with the same answer and the same count.
  A join parked there has no attempt record yet (intake makes it), and its intake runs in a later step than its begin. So (rev 0.3, each with a row in `JoinInitializationGateTests`):
  - the end of a step keeps its side row (`pruneJoinRows` read the record alone);
  - the empty-room timer counts it as a join in flight (`hasJoinInFlight`);
  - a takeover its intake starts is driven in the flow's step too. A tick can come between two release batches (64 waits each), so a player can be in by then. From the source; the row sets that entry by hand;
  - the gate's key is released in arrival order, so the later of one player's two joins wins.
  - the keeper's harness settle waits while a released input is left for a later batch (`TurnSettleView.hasReleasedInput`, Review): with 100 joins on a tick land the keeper's settle answered while 36 still waited for their intake;
  - Left for 1b-4, which has the first path to it: `accept()` (G7) has to count a join parked here.
- **The initialization wait, for an end: none.** An attempt's own join waits at that gate, so until the initialization ends there is no entry to leave. The end ends the waiting join (`voided`), or finds nothing. A host's leave keeps the facade's wait.
- **The `.join` and `.leave` holds stay with the calls.** Most leaves aren't flows (G4), so a mailed end has no gate to hold it at. This replaces #1746's G3 for 1b: no test file moves here. In mail mode a row holds the OnLeave resolver when it needs a leave in progress. A row that needs the end not yet taken needs another way in; #1746's census P7 lists those before 1c.
- **The harness's marks** go to the begin step, which both entrances share.

**G7. When a request counts as accepted.** Today the join's begin marks the answer's host work accepted only when the attempt has a record afterwards (`R/KeeperMachine.swift:3944`), so a join refused at once is never the keeper's.
- Rule: the reply credit's `accept()` sits at the same point, with the same condition.

**G8. The reply table's teardown.** Each unspent credit holds the adapter through its wake, and the adapter holds the keeper. So the table can't be left to a `deinit`: with a credit outstanding the keeper is never released.
- Rule: three steps tear it down, each idempotent. What each takes:
  - the drain's end, beside `credits.retire()` (`:2011`), and the core's end: every credit except those a wait with its record in flight still owns (G4). Those are answered by `.recordTaken`, after the end;
  - the adapter's detach: every credit, since nobody reads the replies after it.
- A reply to a token that is no longer in the table posts nothing and is counted. It is never a second post, which would stop the process. `ReplyCreditTable.reply` does this today after a teardown (`afterTeardown`).
- `ReplyCreditTable.teardown()` takes every credit. 1b-3 adds a form that keeps the named tokens.
- **1b-3, as built (rev 0.4).**
  - The drain's end and the core's end are one step (`endCore`), so one teardown serves both. The detach has its own, and the keeper's `deinit` runs one directly.
  - A step's teardown is an owed command, behind the replies the same step owes. Run inside the step, it answers `replierEnded` for an end that the step had just answered (its mutant).
  - J's and E's replies are one type, `KeeperAttemptReply`: a conversation has one reply type per direction. J's half is there for 1c; nothing sends it before 1b-4.
  - An end's match is one value (Review): `.attempt(A)` while the join has no reply, or `.entry(g, orSessionIDs:)` once the generation is known. With three separate fields, an end with no generation and the session's IDs allowed removed a newer attempt's entry on the same session ID (red at 41c418c77).
  - No entry is in while a land drains: the step that sets the drain flag clears the players, and a failure sets the flag in its own step. A check at every keeper step's end found no exception in the Tree and Transport suites.
  - An end needs no case for a land that hasn't started: once the core is bound, the end steps and finds nothing. The adapter's attach binds it. An unbound core stops the process on such a mail (seen in a row that didn't bind).
- The cycle is an **assumption** from the source. Row k11 has to be red first without the detach's teardown.

- **1b-4, as built (rev 0.5).**
  - J's message is its own type, `KeeperAttemptJoin`: values, and no closure. It has no cancel flag, because the attempt's end is a message.
  - `accept()` counts a join parked at the initialization's gate (left open in G6).
  - The adapter reaches both posts through its keeper port: `postAttemptJoin(_:reply:)` and `postAttemptEnd(_:reply:)`, nonisolated, with no await and nothing returned. The sender's deciding step makes the token and reserves the credit for it; the message has no token of its own, and the port takes the number from the credit when it builds the mail, so the two can't differ (rev 0.5.2).
  - A land that fails after the transport admitted the session answers `failedAfterAdmission(g, reason)`; before the admission, `landClosed`. The same holds for a join that was decided earlier in the turn that then fails the land: it isn't told `inserted`.
  - A join that ends by the drain exit answers `landClosed`, also when its own end voided it; the adapter ignores J's answer once E is posted (#1746 §5.3.1). A join whose pending input the land's end drops answers `replierEnded(.ended)`; one that waits when the land fails is answered by the table's teardown, `replierEnded(.teardown)` (1c's row D2 reads that one: the adapter has ended the attempt by then and counts the reply as late).
  - **A detach ends the mailed joins that haven't inserted** (rev 0.5.2; the second model's F1, confirmed by a run). The table's teardown alone told such a join that the keeper had ended, and the join went on and inserted: a player with no session, who also keeps the land from emptying. The keeper lives on after `detachTransport()`, which is public, though nothing in Sources or Examples calls it on a live keeper. Those joins now answer `landClosed`; a mailed join that steps after the detach begins nothing, since the table has answered it. Joins by call go on, and an end's leave still runs.
  - A re-entry during the admission loses the port's answer, so that reply names no entry although the session may be admitted. The adapter knows it from its own record (1c's r1).
  - A land's own `CanJoin` may throw `landClosed` on a land that lives. The reply is `landClosed` then too: it answers that one client and says nothing about the land.
  - No order is promised between a host's own join call and the adapter's mail: a call isn't queued behind `.land`, so it can pass a mailed join. A land's adapter uses one mode.
  - The engine tells the host which flow answers (#1767): J and E share one reply type, and a land's `CanJoin` can throw the error a leave's drain answers with.

- **The keeper's own join suites through both entrances: 1c-3's, and a gate of 1c-flip** (moved from 1b-4; Main, 2026-12-22). Until then they run through the call only. That is safe because nothing posts a mailed join in production before 1c-flip. **1c-flip doesn't merge until they ran green through both.** Its scope, and what a run by mail turned red (P2):
  - To run both ways: `KeeperJoinFlowTests`, `RejoinHoldsPlaceTests`, `JoinReplacedDuringOnJoinTests`, `KeeperRouterAttemptTests`, `KeeperMembershipOrderTests`, `EmptyRoomTimerJoinInFlightTests`, `TakeoverHandoffTests`, `CanJoinContextTests`, `DestroyNeverJoinedTests`, the takeover rows of `KeeperLeaveFlowTests`, and `JoinInitializationGateTests`' called rows, less the rows in the next two classes.
  - The caller's cancel, which a mailed join doesn't have (its end is a message): 13 rows in the keeper's suites and 10 in the transport's. 1b-3's k3, k4 and j3 are their counterparts by mail.
  - The error a caller is thrown: 10 rows and 6. The reply carries a reason, not the error object, so a row that checks the object's type or identity stays with the call, or checks the reason. By type, with what the client is told through the router (by reading `LandRouter` and `AdapterErrorMapping`; the code is `JOIN_DENIED` in each):

    | Thrown today | Rows | Reply | Client's message by mail |
    |---|---|---|---|
    | `LandInputRejection.landClosed` | 7, such as `KeeperTurnSkeletonTests`' "A re-entry at a join's report ends the land" | `landClosed`; `failedAfterAdmission` once admitted | "Land is shutting down, retry the join" instead of today's bare text `landClosed` (1c's r1) |
    | `ResolverExecutionError` (a timeout, a failed resolver) | 6, such as `ResolverDeadlineTests`' "An OnJoin resolver stuck past the deadline" | `refused(.other(text))` | the same text |
    | A land's or a test's own error, `DecodingError` included | 3, such as `JoinEndFailureTests`' "A CanJoin that throws its own error" | `refused(.other(text))` | the same text |

    A cancellation keeps its text too (`refused(.cancelled(text))`), since a resolver's own cancellation is told to the client when no budget answers for the join. `JoinFlipError` is made in the adapter and never crosses the mail.
  - The input's own name: `shutdownBatchThatFailsTheLand` waits for an input named `join`.
  - Two helpers step the core outside an entry (`PrologueR2RowsTests.fireAndReadPruningStep`, `PrologueR3RowsTests.observeStep`), so a mailed join's reply is never handed off and the next entry stops the process. They need an entry before these suites run by mail.
  - Not reached by P2: `join(playerID:)` (`LegacyJoinAdmissionTests`), and rows that send the core's input themselves.

**Ending a join by identity.** E's step ends J's instance with `flowEnd(where:)` when J hasn't inserted. **Verified** (P1) at all three places a join can wait, each with no tick, no insert, and no attempt or place left behind:
- parked for its tick (#1746's row j3 had this as an assumption);
- in its resolvers: the late result only retires, and the keeper then settles;
- at the takeover gate behind a held leave: that leave goes on alone, and a later join works.

J's own answer is then the drain exit's `landShuttingDown`, which the adapter ignores once E is posted (#1746, §5.3.1).

## 3. Rows

Each drives the keeper directly, with one mutant. The keeper suites also run through both entrances (#1746, §5.9).

| Row | Pins | Mutant |
|---|---|---|
| k0 | E during the initialization, its own join parked at the gate: `voided`, one reply; and with no join there, `nothing`. A parked join that is ended while another parked join and a plain initialization caller wait on the same key: those two keep their order and get their own answers (1b-4) | E waits for the initialization |
| k1 | J posted right after the attach, before the initialization ended, waits at the gate and is answered once | the begin skips the gate |
| k2 | an initialization that fails: J is answered `landShuttingDown`, and counted as refused before intake | the failure isn't mapped |
| k3 | E ends J parked for its tick: `voided`, before any tick, never inserted (j3) | E only wakes the join, as today's void does |
| k4 | E ends J in its resolvers, and at the takeover gate; the old entry leaves once and no place stays reserved | E ends the takeover's leave too |
| k5 | E while the land drains: the entry there → the leave's own outcome; no entry → `landClosed`. Without a drain, no entry → `nothing` | "no entry" ignores the drain |
| k6 | E on a land whose OnLeave has no resolvers, and on one with no OnLeave: one reply each | the continuation drops a conversation |
| k7 | E on a land whose OnLeave has resolvers goes through the leave's flow, not the takeover's: one reply | `leaveDriveOrFlow` still reads a missing caller as the takeover's |
| k8 | the land ends while a mailed leave's input is still pending: one reply, `landClosed` | the dropped wait isn't answered for a conversation |
| k9 | the keeper isn't settled while an accepted E waits for its input turn, nor while its OnLeave resolver is held; the fixture's settle waits in both | the settle ignores the wait |
| k10 | J refused in its begin step: the credit is posted and never accepted; J that waits: accepted once | accept without the record check |
| k11 | the adapter detaches with a credit outstanding: the credit gets its terminal reply, and neither actor stays alive | the detach doesn't tear the table down |
| k12 | the two entrances keep their side rows apart: a call and a mail for one player, the newer wins, each answered once | the row is keyed by the player |
| k13 | the core ends while a mailed leave has been applied and its record is held: nothing at the end, then one reply, `leftEntry(g)`, after the record. A second leave, still pending: `landClosed` at the end, and it never runs. The same at the drain's end | `endCore` answers every wait left (two answers); `endCore` answers a pending leave without dropping its input (it runs after its `landClosed`); the teardown takes every credit (`replierEnded` instead) |
| k14 | the adapter detaches, then the leave's own answer comes: one terminal reply, and the late answer is counted and posts nothing | the late answer posts through a credit the detach left |

From #1746, here in 1b-3: j4 (a late end on a reused session ID), j6 (`leftEntry(g)`), q3-5 (an end taken by an ended keeper is answered `landClosed` in that step) and q3-7 (two attempts on one connection, each ended). In 1b-4: q3-6 (a join taken inside a step, then its end), which needs the join by mail. The state table's rows 2 to 7 run here for the keeper's half.

## Pull requests

Each leaves main's behaviour unchanged.

| # | Content | Needs |
|---|---|---|
| 1b-1 | The reply target in `KeeperContinuation` and the input-turn waits; "answers nobody" in `leaveDriveOrFlow`; `endCore`'s rule for the waits left; the side row keyed by the attempt number. Calls only, so today's suites are its rows, plus k13's first half with a caller | who a flow answers |
| 1b-2 | The join flow's first gate for the initialization, and the marks and the refusal count at the begin. Calls only; the holds stay where they are | 1b-1 |
| 1b-3 | E by mail: `KeeperMail`'s guaranteed message, the reply type, the credit table and its three teardowns, ending J by identity, the match rule. J still arrives by call here, so `KeeperJoinCall` gains the start key E matches on (it has `routerAttempt` only today), and the rows post E for a called join. Rows k3 to k9, k11, k13, k14; j4, j6, q3-5, q3-7 | #1754, 1b-2 |
| 1b-4 | J by mail: its begin, its accept, its answers. Rows k0, k1, k2, k10, k12, q3-6. (The join suites through both entrances moved to 1c-3, below.) | 1b-3 |

1b-3 has E by mail beside J by call, which #1746's rule forbids for a land in use (an end can overtake its join there). It is allowed only because nothing posts E in production until 1c. 1b-3's body says so.

## Probes

**P2, every facade join sent as mail** (revision 0.5.1): [`Notes/plans/probes/2026-12-22-cut1-1b-keeper-side/P2-joins-by-mail.py`](probes/2026-12-22-cut1-1b-keeper-side/P2-joins-by-mail.py) and [output](probes/2026-12-22-cut1-1b-keeper-side/P2-joins-by-mail.out), run on macOS, debug. `joinReportingAdmission` posted a `KeeperAttemptJoin` and mapped the reply back to an outcome or an error; the begin step used the caller's own `KeeperJoinCall`, so the harness's marks stayed. `SwiftStateTreeTests` without `PrologueR2RowsTests` and `PrologueR3RowsTests`: 1924 tests, 24 rows red. `SwiftStateTreeTransportTests`: 1576 tests, 16 rows red. Each red row was put in its class above by its first failure's message, and two by reading the test; none showed a join lost, answered twice, or in another order.

- [`Notes/plans/probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.md`](probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.md) and [output](probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.out), run once at `d63669c38` (macOS, debug). It shows:
  - ending a join by `flowEnd(where:)` at its three waits: verified, as §2 says;
  - a leave's input-turn wait at the core's end and at a forced shutdown: its caller was answered. The probe read the table after that answer, not in `endCore`'s step, so it can't say who answered or when, and nothing in this plan rests on it. Before the end it printed one wait and no pending input, which fits a record in flight (G4);
  - a leave made by call after the drain: answered with a success, and no drop counted. It never steps, so it says nothing about a mailed end during the drain; row k5 does.
- Not probed: the reference cycle through an unspent reply credit (k11), and the settle over an input-turn wait (k9). Both are marked as assumptions above.

Probes: none — revision 0.1 folds Review's first round, whose points are source reading; its new claims are pinned by rows k0, k13 and k14, each red first.

Probes: none — revision 0.2 records a decision and a finding that row k13 pins, with a mutant for each half (`LeaveReplyTargetTests`, 1b-1's pull request).

Probes: none — revision 0.3's claims are 1b-2's rows, each with a mutant.

Probes: none — revision 0.3.1's settle finding is 1b-2's row `notSettledBetweenBatches`, red without the fix.

Probes: none — revision 0.4's claims are 1b-3's rows (`AttemptEndByMailTests`), each with a mutant.

Probes: none — revision 0.4.1's match finding is quoted in 1b-3's pull request, and the type rules it out; the drain check was a temporary print, run once over both suites.

Probes: none — revision 0.5.2's detach finding was run on `1e1eaf23f` (both of its cases inserted the player after the terminal reply) and is pinned by row `detachEndsMailedJoins`, with a mutant for each half.

Probes: none — revision 0.5's claims are 1b-4's rows (`AttemptJoinByMailTests`, `JoinInitializationGateTests`), each with a mutant.
