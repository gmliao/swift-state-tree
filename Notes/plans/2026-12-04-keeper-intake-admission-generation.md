# The keeper's intake checks the membership the adapter admitted the sender under (#1055)

Revision 1 (2026-12-04), for review. Issue: #1055. Related: #1039 (PR #1053, the adapter-side half), #1040 (re-reads by session ID after an await), #700 (the keeper's move onto the turn core; 4d-5 is in three PRs, A #1037, then B and C).

## The gap

The adapter checks the sender's membership before it submits an action or a client event (#1039). The keeper's intake runs later, on the keeper's executor. A leave that lands between the adapter's submit and the keeper's intake removes the sender's entry. `rejectSenderIfSuperseded` (`LandKeeper.swift`, the shared model function) returns without refusing when the player has no entry:

```swift
guard playerID != behavior.config.systemPlayerID, clientID != behavior.config.systemClientID,
      let entry = players[playerID] else { return }
```

That carve-out is on purpose, for direct callers that send before or without a join (its doc comment). So the keeper can't tell "a direct caller with no join" from "a member whose entry was removed after its frame left the adapter". It applies the stale input as a non-member. The answer is suppressed (the adapter's `actionResponseTickets`), but the state change is not. A leave and a rejoin under the same IDs in the window is the same gap with an entry present: the entry matches the sender's client and session, so the check passes, and the old frame is applied as the new membership.

The keeper's own ticket can't fence this: `actionTicket` is minted at intake (`players[playerID]?.generation`), so it describes whatever entry is there at intake, the new one or none.

## Probes

Environment for the reads below: main 724eb57b, macOS, no build (read-only). The run is quoted from #1055's probe comment.

**P1, the gap (confirmed).** Branch `probe/1055-intake-after-leave` @ ab5e8686 on main c0e72b59, `Tests/SwiftStateTreeTests/IntakeAfterLeaveProbeTests.swift`, Linux, Swift 6.4.3. A tickless land, the actor path:
1. p1/c1/s1 joins.
2. `debugFreeze(1)`.
3. `keeper.submitAction` (amount 7, p1/c1/s1), the call the adapter's `handleActionRequest` makes.
4. The test waits for "input-held-frozen", the freeze's intake wait. That wait is the only suspension in `submitAction` between the caller's hop and the intake segment.
5. `leave(p1, c1, s1)` completes, and `entrySession(p1) == nil`.
6. `debugResume(1)`.

```
#1055 probe: total=7 log=["join", "leave", "action"]
✘ ... Expectation failed: state.total == 0 (state.total → 7)
✘ ... Expectation failed: !state.log.contains("action") (state.log → ["join", "leave", "action"])
✘ Test run with 1 test in 1 suite failed after 0.008 seconds with 2 issues.
```
**Verified:** the action ran after OnLeave as a non-member, through the no-entry carve-out.

**P2, the tick-land row (to run on the cloud worker, Linux, debug).** On a tick land, the actor path's `submit` reaches the intake segment with only `ensureInitialized()` before it (read at 724eb57b, `LandKeeper.swift` `submit`: the freeze wait `debugWaitWhileFrozen()` is inside `if isTickless`). Once the land is initialized that call doesn't suspend (**assumption**, which P2's run settles: if it suspended, a keeper-side hold would work too). So a hold inside the keeper can't open the window; the window is the hop itself. The probe holds in the adapter instead, at the last point before the submit:
- **The branch.** `probe/1055-tick` @ f545638b, one commit on #1053's head bb4bf4bd, not for merge. File: `Tests/SwiftStateTreeTransportTests/IntakeAfterLeaveTickProbeTests.swift`.
- **The hold.** A throwaway hold point `.actionSubmitting` in `handleActionRequest`, right before `keeper.submitAction`, after #1053's sender check. That is right after the point under test: the adapter's check has passed, and the keeper's intake hasn't run.
- **The land.** A tick land (an hour's interval, so ticks come from `stepTickOnce`) with an action that adds to a counter, joined through the router and the adapter. The transport gives every connection the client ID "c1", so a rejoin repeats the client ID too.
- **The run.** Send the action and wait for the hold. Disconnect the session, so the adapter's leave reaches the keeper and removes the entry. Release the hold and step one tick.
- **Case `leave`.** Expected on main + #1053: the counter changed. That is the gap on a tick land. On the fix: the counter didn't change.
- **Case `rejoinSameIDs`.** The same, with a rejoin under the same player, client and session before the release. Expected on main: the counter changed, as the new membership.
- **Controls, in both cases.** The entry is gone after the leave. In the rejoin case, the rejoin's client and session match the first join's.
- **Command:** `swift test --filter IntakeAfterLeaveTickProbeTests`. Each expectation states the fixed behavior, so on main + #1053 the expected result is:
  - in both cases, ✘ on `state.total == 0` and on `!state.log.contains("action")`;
  - ✔ on the controls;
  - one `#1055 tick probe <case>:` line per case.

Its output gets quoted here before the fix's code. If P2 passes on main (the counter unchanged), the plan says why the tick path doesn't reach the carve-out, and the tick-land test stays as a pin.

**P3, both paths reach one intake check (verified, read).** The actor path's entries and the core's inputs all call the same model functions:
```
$ grep -rn "actionIntakeBody(\|clientEventIntake(" Sources | grep -v "func "
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:1219: … m.actionIntakeBody(…      (.admitAction, a tick land's action)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:1241: … m.clientEventIntake(…     (.admitClientEvent, a tick land's event)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:2247: … m.actionIntakeBody(…      (.action, a tickless land's action)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:2297: … m.clientEventIntake(…     (.clientEvent, a tickless land's event)
Sources/SwiftStateTree/Runtime/LandKeeper.swift:3019: … m.actionIntakeBody(…         (the actor path's submit)
Sources/SwiftStateTree/Runtime/LandKeeper.swift:3089: … m.clientEventIntake(…        (the actor path's handleClientEvent)
```
Each of the core's four inputs carries a `KeeperCaller` (`KeeperMachine.swift`: `case action(ActionEnvelope, KeeperCaller, …)`, `case clientEvent(AnyClientEvent, KeeperCaller)`, `case admitAction(ActionEnvelope, KeeperCaller, …)`, `case admitClientEvent(AnyClientEvent, KeeperCaller)`). A freeze-held tickless action is replayed from the same input at resume (`holdAtFreezeBarrier(store, .action(…, caller: caller))`), so it reaches the check with its caller intact.

**P4, 4d-5 PR A doesn't touch the intake (verified, read).**
```
$ git diff main...origin/feat/700-4d-5-cutover -- Sources | grep -c "rejectSenderIfSuperseded\|actionIntakeBody\|clientEventIntake\|struct KeeperCaller"
0
```
(at #1037's head 3d21f931).

**P5, the delivery after an action's resolvers already checks the intake ticket (verified, read).** `validateDelivery`, `LandKeeper.swift`:
```swift
if let generation = ticket.entryGeneration, players[item.playerID]?.generation != generation {
```
So once the intake refuses a ticketed sender whose entry isn't the admitted one, the intake's own ticket equals the admitted generation, and the existing delivery check covers the resolver window. A nil ticket (no entry at intake) skips this check today, which is part of the gap: with the fix, a ticketed input never gets a nil intake ticket.

**Prior art.** This is generation fencing: a token minted where the authority admits a client, carried with each request, and checked by the resource against the current one. Examples are Chubby's sequencers, ZooKeeper's epochs, and the fencing token in Kleppmann's 2016 note on distributed locking. In this repository, the keeper already fences its own resolver window with the entry generation (`deliverResolvedAction`, P5). `Notes/solutions/2026-11-27-after-an-await-recheck-the-slot-by-identity-not-key.md` is the rule ("re-check the slot by its identity, never by its key"). `Notes/solutions/2026-12-03-a-nonisolated-async-call-from-an-actor-is-a-suspension-point-check-a-ticket-from-before-it.md` is #1039's adapter-side half of the same window. The fix applies the keeper's existing generation one hop earlier, at the adapter's admission.

## Design

**The ticket: the keeper's entry generation, as the adapter was told it at admission.** `KeeperPlayerEntry.generation` is new on every insert, so it identifies one membership even when the player, client and session IDs repeat. The adapter gets it from the join and keeps it per session. Each submit carries it, and the intake refuses a ticketed input whose player has no entry, or an entry of another generation.

1. **The keeper reports the generation.** `KeeperJoinOutcome` gains `entryGeneration: Epoch?`, set when this join inserted an entry: the generation it minted. `entrySession(for:)` returns it too, as a third field. The public `registerSession` reads it there (below). Both are package-level.
2. **The caller carries it.** `KeeperCaller` gains `admittedEntry: Epoch?`. The keeper's entries take it as a new trailing parameter with a nil default:
   - `submitAction(_:playerID:clientID:sessionID:admittedEntry:)` and `handleActionEnvelope(…admittedEntry:)`, both package;
   - a package overload `handleClientEvent(…admittedEntry:)`; the public `handleClientEvent` and `LandKeeperProtocol` stay as they are and pass nil.
   - The core's facade twins (`LiveLandTurns` in `KeeperOwner.swift`) build `KeeperCaller` with the same value.
3. **The intake checks it.** `rejectSenderIfSuperseded` takes the caller's `admittedEntry`:
   - **nil:** today's rule, unchanged. This is a direct caller, or a session the adapter registered without a keeper entry (see "Limits").
   - **non-nil:** the system player and client stay exempt. Otherwise the input is refused unless `players[playerID]?.generation == admittedEntry`. That covers no entry (a leave) and another entry (a leave and a rejoin, even under the same IDs, and a newer join's kick).

   The refusal throws `LandInputRejection.senderSuperseded`, and its doc widens to "the membership the sender was admitted under is no longer the player's entry". It counts in `supersededSenderRejections` and logs as today, with the reason. The rest of the intake is unchanged: the intake ticket (`actionTicket`) now equals `admittedEntry` for a ticketed input, and delivery checks it after the resolvers (P5).
4. **The adapter keeps it and sends it.**
   - `MembershipCoordinator` stores the generation per session beside the stamp (`keeperEntryBySession`), written where a session's membership is registered:
     - `performJoinQueued`, from `outcome.entryGeneration`, in the segment after the keeper's join returns, before `_registerSessionImpl`;
     - the public `registerSession` (`registerSessionCheckingKeeper`), from `entrySession(for:)`'s generation, in the segment that checks the entry (after `.registrationAfterKeeperRead`);
     - cleared with the membership.
   - #1053's `InboundSender` gains `keeperEntry: Epoch?`, read in the same segment as the stamp. `handleActionRequest` and the client-event branch pass it as `admittedEntry`.
5. **Server inputs, joins and leaves** are unchanged: none of them has a sender entry to fence.

**Where the in-turn admission gets it.** On the in-turn join path, the keeper admits the session inside the join, through `LandKeeperTransport.admitJoiningSession`. The generation isn't passed there. It is written after the join returns, from the outcome. Until the flip, the session's frames are deferred (#69), and the drain that dispatches them captures `InboundSender` at dispatch time, after the flip, by which point the generation is written. **Assumption**, verified by the test "a frame sent right after the JoinResponse, before the flip, is submitted with the join's generation" (T4 below). If T4 fails, the fallback is to pass the generation through `admitJoiningSession` in the insert's segment.

## How it fits #700

The check lives in the shared model function, and the ticket rides `KeeperCaller`, which both paths already pass to it (P3). So one change covers the actor path and the core, and the cutover doesn't move it:
- **The actor path** (the live keeper until PR C's switch, then the differential's reference until K2-3) passes the parameter into `KeeperCaller`.
- **The core path**: the facade's twins build `KeeperCaller` with it. After PR C, a live keeper's entries forward to these twins, so the adapter's tickets reach the core unchanged.
- **The differential** gains a case per path pair: a ticketed action and event after a leave, refused on both. Built with `.actorPath` and `LandKeeperTesting.path = .core`, as PR A's suites are.

**Order.** This lands as its own PR after #1053 merges (it extends `InboundSender`). Against 4d-5:
- **Recommended: after PR A (#1037), before PR B.** PR A doesn't touch the intake (P4). The overlap with B and C is three facade signatures in `KeeperOwner.swift` (`submitAction`, `handleActionEnvelope`, `handleClientEvent`), each one trailing parameter, so whichever lands second rebases a few lines.
- **If review prefers to keep `KeeperOwner.swift` frozen for B and C:** land after PR C. The design doesn't change, and only the core path then needs the facade change, since the actor-path entries forward by then. The gap stays open on production until then.

## Tests

All failing first: each runs red on main + #1053 before the fix, and the run is quoted in the PR.
- **T1, P1 kept.** The probe's test becomes the tickless case, with the submit ticketed: a ticketed action whose sender left at the freeze wait isn't applied and throws `.senderSuperseded`. The same with no ticket is still applied (the direct-caller rule, pinned).
- **T2, a rejoin under the same IDs.** The same as T1, but p1/c1/s1 joins again before the resume. The ticketed old action isn't applied. A new action with the new generation is applied.
- **T3, the tick land through the adapter (P2's shape, with the hold point committed as `.actionSubmitting`).** Two cases: a leave, and a leave and rejoin under the same IDs. In both, the counter is unchanged after the tick. A client-event case of the same shape runs through the client-event branch.
- **T4, the in-turn admission.** A frame sent after the JoinResponse and before the flip is drained after the flip and applied. That shows its `InboundSender` carried the join's generation, since a nil one would pass anyway. So the test asserts the generation: a test-only read of the adapter's stored generation equals `outcome.entryGeneration`.
- **T5, the differential.** A ticketed action and a ticketed client event after a leave, on both paths. Both are refused with the same answer.
- **T6, the public `registerSession` path.** A session registered through `registerSession` after the keeper's join carries that entry's generation. A leave in the window refuses its next action.

**Mutants** (for the mutant run):
- m1: the intake ignores `admittedEntry` (today's rule for every input). Expected red: T1, T2, T3, T5, T6.
- m2: the check compares the client and session only, not the generation. Expected red: T2 and T3's rejoin case only.
- m3: `InboundSender.keeperEntry` is always nil. Expected red: T3, T6.
- m4: the generation is written after the flip instead of after the join returns. Expected red: T4.
- m5: the core's facade drops the ticket (`admittedEntry: nil` in `KeeperCaller`). Expected red: T5's core side only.

## Limits

- **A session registered without a keeper entry** (the public `registerSession` for a player the keeper has no entry for) carries no generation, so its inputs keep today's rule. That path is a direct registration, not a join. It is named in #1040's list, not fenced here.
- **Before the adapter.** The `LandRouter` window and the legacy `.join` are #1040's.
- **`handleActionRequest`'s answer ticket** (`?? issue(sessionID)` after an await) stays with #546.

## Questions

- **Q1, a new rejection case or a widened one.** Recommendation: widen `LandInputRejection.senderSuperseded`'s meaning ("the membership the sender was admitted under is no longer the player's entry"), with no new case. A new public case (`senderLeft`) breaks an exhaustive `switch` in adopters' code, and the adapter handles both the same way. A new case would let logs and metrics tell a leave from a kick; the log line's reason field gives that without an API change.
- **Q2, the order against 4d-5** (above). Recommendation: after PR A, before PR B.

## Public API

None if Q1 goes as recommended. Every new parameter and field is package-level, with nil defaults. The public `handleClientEvent` and `LandKeeperProtocol` are unchanged. The behavior change is that the adapter's inputs from a membership that has since left or been replaced are refused at the keeper. Today they are applied as a non-member, or as the new membership.
