# Cut 1, step 1b: the keeper takes an attempt's messages by mail (#546)

Status: open · revision 0 · read at main `d63669c38`. Base document: `2026-12-22-authority-map-cut1.md` (#1746), §5.3 to §5.9. This plan holds only what 1b adds to it: the gaps found by reading that document against the keeper, Review's rulings on them, the rows and the pull request split. Where the two differ, this one holds for 1b.

`R/` is `Sources/SwiftStateTree/Runtime/`. "Verified" points to a probe below. "Assumption" names the row that settles it.

## 1. Scope

1b gives the keeper a second entrance for a join attempt's two messages: the join request J and the attempt's end E, as mail with a reply credit. The facade's calls stay as they are, for hosts and for today's adapter. No adapter path posts yet, so main's behaviour doesn't change.

**Waits for the maintainer:** whether J uses the never-refused post (its order in the work is open). E does, by the maintainer's rule. Only pull request 1b-4 depends on the answer; everything else can be written without it.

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
- **At the core's end.** `endCore` (`:1705`) doesn't read the wait table. A probe that ended the core, and one that shut the land down, with a leave waiting and the land frozen both found the caller answered and the table empty (verified, P1: "P2", "P2b"). So no lost wait is known. A caller would be answered by the core anyway; a token would not. Rule: `endCore` asserts in DEBUG that the table holds no conversation, and answers any it finds with `landClosed`.
- **The settle.** An accepted credit is the keeper's to settle. A token waits for an input turn only on a tickless land, whose input drain is then scheduled, and `harnessSettle` isn't settled while `inputDrainScheduled` is set (`R/KeeperHarnessSettle.swift`). **Assumption**, settled by row k9: that flag covers the wait to its end.

**G5. The join's side row is keyed by its caller.** `joinRows` is keyed by `InputID` (`R/KeeperFlows.swift:263`), and `.join` stops the process without a caller (`R/KeeperMachine.swift:919`).
- Rule: the key is the attempt number, for both entrances. Not one key per entrance.

**G6. What the facade does around the call.** Besides the initialization wait and the `.leave` hold (#1746's G3), `KeeperOwner` holds at `.join` (`:209`), counts a join refused before intake (`:516`), maps a failed initialization to `landShuttingDown`, and builds the test harness's marks.
- Rule: each moves to where both entrances pass. The holds and the initialization wait become the flow's first gate; the count and the marks go to the begin step.

**G7. When a request counts as accepted.** Today the join's begin marks the answer's host work accepted only when the attempt has a record afterwards (`R/KeeperMachine.swift:3944`), so a join refused at once is never the keeper's.
- Rule: the reply credit's `accept()` sits at the same point, with the same condition.

**G8. The reply table's teardown.** Each unspent credit holds the adapter through its wake, and the adapter holds the keeper. So the table can't be left to a `deinit`: with a credit outstanding the keeper is never released.
- Rule: three steps tear it down, each idempotent:
  - the drain's end, beside `credits.retire()` (`:2011`);
  - the core's end;
  - the adapter's detach, since nobody reads the replies after it.
- The cycle is an **assumption** from the source. Row k11 has to be red first without the detach's teardown.

**Ending a join by identity.** E's step ends J's instance with `flowEnd(where:)` when J hasn't inserted. **Verified** (P1) at all three places a join can wait, each with no tick, no insert, and no attempt or place left behind:
- parked for its tick (#1746's row j3 had this as an assumption);
- in its resolvers: the late result only retires, and the keeper then settles;
- at the takeover gate behind a held leave: that leave goes on alone, and a later join works.

J's own answer is then the drain exit's `landShuttingDown`, which the adapter ignores once E is posted (#1746, §5.3.1).

## 3. Rows

Each drives the keeper directly, with one mutant. The keeper suites also run through both entrances (#1746, §5.9).

| Row | Pins | Mutant |
|---|---|---|
| k1 | J posted right after the attach, before the initialization ended, waits at the gate and is answered once | the begin skips the gate |
| k2 | an initialization that fails: J is answered `landShuttingDown`, and counted as refused before intake | the failure isn't mapped |
| k3 | E ends J parked for its tick: `voided`, before any tick, never inserted (j3) | E only wakes the join, as today's void does |
| k4 | E ends J in its resolvers, and at the takeover gate; the old entry leaves once and no place stays reserved | E ends the takeover's leave too |
| k5 | E while the land drains: the entry there → the leave's own outcome; no entry → `landClosed`. Without a drain, no entry → `nothing` | "no entry" ignores the drain |
| k6 | E on a land whose OnLeave has no resolvers, and on one with no OnLeave: one reply each | the continuation drops a conversation |
| k7 | E on a land whose OnLeave has resolvers goes through the leave's flow, not the takeover's: one reply | `leaveDriveOrFlow` still reads a missing caller as the takeover's |
| k8 | the land ends while a mailed leave waits for its input turn: one reply, `landClosed` | the dropped wait isn't answered for a conversation |
| k9 | the keeper isn't settled while an accepted E waits for its input turn, nor while its OnLeave resolver is held; the fixture's settle waits in both | the settle ignores the wait |
| k10 | J refused in its begin step: the credit is posted and never accepted; J that waits: accepted once | accept without the record check |
| k11 | the adapter detaches with a credit outstanding: the credit gets its terminal reply, and neither actor stays alive | the detach doesn't tear the table down |
| k12 | the two entrances keep their side rows apart: a call and a mail for one player, the newer wins, each answered once | the row is keyed by the caller again |

#1746's j4 (a late end on a reused session ID), j6 (`leftEntry(g)`) and its order rows (a join taken inside a step, then its end) keep their place in 1b-3. Its table rows 2 to 7 run here for the keeper's half.

## Pull requests

Each leaves main's behaviour unchanged.

| # | Content | Needs |
|---|---|---|
| 1b-1 | The reply target in `KeeperContinuation` and the input-turn waits; "answers nobody" in `leaveDriveOrFlow`; the core's end check; the side row keyed by the attempt number. Calls only, so today's suites are its rows, plus the assertion's own | who a flow answers |
| 1b-2 | The initialization wait and the `.join` and `.leave` holds become the flows' first gate, for calls. The 9 test files that use the `.leave` hold move with it | 1b-1 |
| 1b-3 | E by mail: `KeeperMail`'s guaranteed message, the reply type, the credit table and its three teardowns, ending J by identity, the match rule. Rows k3 to k9, k11; j4, j6. J still arrives by call here, so the rows post E for a called join | #1754, 1b-2 |
| 1b-4 | J by mail: its begin, its accept, its answers. Rows k1, k2, k10, k12, and the suites through both entrances | 1b-3, and **the maintainer's answer on J's post** |

1b-3 has E by mail beside J by call, which #1746's rule forbids for a land in use (an end can overtake its join there). It is allowed only because nothing posts E in production until 1c. 1b-3's body says so.

## Probes

- [`Notes/plans/probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.md`](probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.md) and [output](probes/2026-12-22-cut1-1b-keeper-side/P1-keeper.out), run once at `d63669c38` (macOS, debug). It shows:
  - ending a join by `flowEnd(where:)` at its three waits: verified, as §2 says;
  - a leave's input-turn wait at the core's end and at a forced shutdown: answered, table empty. This doesn't show that no other place can leave one, so the rule stays;
  - a leave made by call after the drain: answered with a success, and no drop counted. It never steps, so it says nothing about a mailed end during the drain; row k5 does.
- Not probed: the reference cycle through an unspent reply credit (k11), and the settle over an input-turn wait (k9). Both are marked as assumptions above.
