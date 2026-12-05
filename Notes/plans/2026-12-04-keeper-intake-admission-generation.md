# The keeper's intake checks the membership the adapter admitted the sender under (#1055)

Revision 5 (2026-12-04), Review on #1067 round 2 at 11074a07 (NOT GO on one item: the probe was still in the head). The probe is reverted; P10 keeps its counts. Folded: a refused action logs at debug and counts no error, as a refused event; the re-registration requirement is on the public `registerSession`; m1 is rerun on Tk's core row; the nits below (P3, P10's bound, the mutant table, the classes, line citations).

Revision 4 (2026-12-04), Review on #1067 at 132531e0 (NOT GO: 2 must-fix, 5 should; the code holds). Text only for the must-fixes; the shoulds change tests and comments:
- MF1: P2 is marked withdrawn, its conclusion struck, and P10 cites the read that explains the zero (`TurnActor.swift:59-62`, `:352-361`). "Order (Q2)" and the plan index no longer name a P2 window. The whole plan was re-read for withdrawn claims: P3's T3, P6, P10's open question, Design §1–§5, "How it fits #700" and Limits are corrected.
- MF2: PR A forwards `joinReportingAdmission`, `handleActionEnvelope`, `submitAction` and `handleClientEvent` on main. PR C's one new obligation from this plan is a synchronous `entrySession` forward.
- Shoulds: never-downgrade's dead generation is documented and pinned (T6d); Tk runs on both paths and is classed "red under m1" with T4c; T8 reaches the system exemption, and T8d with mutant m9 pins `actionTicket`'s `.entry` line; gates and freezes are released in `defer`, and the suite drains its keepers; the adapter's comment on a refused event is corrected, and ticketed refusals log at debug.

Revision 3 (2026-12-04), Review on #1058 rev 2 (NOT GO: 4 must-fix, 5 should; the design holds). Rev 3 is code: the fix and its tests are on the pull request, and this plan follows them.
- MF1: P2's run showed batch ordering, not a suspension (the leave was queued in the same batch). It no longer counts as a window. A hook-free probe (`IntakeHandoffProbeTests`, not for merge) races a frame against an adapter disconnect with no hold and counts the orders; its run is quoted on the pull request. If it shows no window, the core's tick-land row stays "none shown", and Q2's "before PR C" rests on rebase cost alone.
- MF2: T4c and the window tests change only the keeper during the hold (a keeper leave, or a keeper leave and join), so #1053's stamp check passes and the intake decides. T6 has a keeper-side window (the freeze).
- MF3: each test is classed as failing first on main, landing with the fix, or a guard (Tests). T4b uses the actor's `.inputDrain` hold; `.clientEventSubmitting` is dropped. The intake's record is two probe labels (`intake-ticket`, `sender-refused`), on the side, not the model.
- MF4: T6 runs on the actor path only until PR C. PR C's `entrySession` forward stays a synchronous read.
- Shoulds taken: the admission requirements change in place (no second pair), the join's outcome carries the generation (`.inserted` / `.notInserted`), the kick window has a row and a test (Tk), the mutant matrix is redone, and T8 covers the system player and client separately.

Revision 2 (2026-12-04), Review on #1058 rev 1 (NOT GO: 5 must-fix, 3 should). The token is unchanged (the keeper's entry generation); what changed is how it is published and carried:
- MF1: rev 1's P2 made its own window (the adapter shares the keeper's executor). It is withdrawn, and its blocked run isn't cited. The windows are listed in "The windows", and the core path's `.awaitInitialized` window is probed (P2, the cloud worker's Linux run).
- MF2: the generation comes from the insert. It is carried in the join's requests and published with the binding at the transport's admission, in the insert's segment, on every join path.
- MF3: no defaults. The ticket is a required named value (`SenderTicket`), so a forward that drops it doesn't compile. The PR C dependencies are listed, and the Public API section is corrected.
- MF4: the adapter's stored ticket has a lifecycle. It is written on every `registerPlayer`, before its early return, and removed with the binding on every teardown path.
- MF5: T4 asserts the ticket the intake saw, not a stored map, and m4 is redefined.
- The shoulds: a named case for the unfenced ticket, the client and session check kept, the system exemption only for unfenced input (#1062), a client-event hold, and the missing cases.

Revision 1 (2026-12-04, 7c66c32f). Issue: #1055. Related: #1039 (PR #1053, the adapter-side half), #1040 (re-reads by session ID after an await), #1062 (`_system` isn't reserved at join), #700 (the keeper's move onto the turn core; 4d-5 is in three PRs: A #1037, then B and C).

## The gap

The adapter checks the sender's membership before it submits an action or a client event (#1039). The keeper's intake runs later. A leave that lands between the two removes the sender's entry. `rejectSenderIfSuperseded` (`LandKeeper.swift`, the shared model function) returns without refusing when the player has no entry:

```swift
guard playerID != behavior.config.systemPlayerID, clientID != behavior.config.systemClientID,
      let entry = players[playerID] else { return }
```

That carve-out is on purpose, for direct callers that send before or without a join (its doc comment). So the keeper can't tell "a direct caller with no join" from "a member whose entry was removed after its frame was checked". It applies the stale input as a non-member. The answer is suppressed (the adapter's `actionResponseTickets`), but the state change is not.

A leave and a rejoin under the same IDs in the window is the same gap with an entry present. The entry matches the sender's client and session, so the check passes, and the old frame is applied as the new membership.

The keeper's own ticket can't fence this. `actionTicket` is minted at intake (`players[playerID]?.generation`), so it describes whatever entry is there at intake: the new one, or none.

## The windows

The adapter runs on the keeper's executor (`TransportAdapter.unownedExecutor` returns `keeper.unownedExecutor`, P3). So the window is a suspension inside the keeper's entry, between the caller's call and the intake segment, not the call itself:

| Path | Land | Window | Status |
|---|---|---|---|
| Actor | tickless | the freeze's intake wait (`debugWaitWhileFrozen`) | confirmed, P1 |
| Actor | tick | none: `ensureInitialized` returns before any await once initialized, and the freeze wait is tickless-only | by read, P3 |
| Core | tickless | the freeze barrier (`holdAtFreezeBarrier` re-sends the input with its caller at resume, P5) | confirmed (T1, T2, T2k core rows red at 773bd6cb) |
| Core | tick and tickless | the facade's `ensureInitialized`: none. P2 is withdrawn (it showed batch ordering); by read, an initialized land's `.awaitInitialized` steps inline and gives up no executor, and the hook-free probe found no window (P10) | none |
| Both | any | the adapter's `.inboundRouteCall`: the routing table's `route` is nonisolated async, a real suspension after the stamp's capture | by read; T4c |
| Both | any | a kick: a second session's join removes the first session's entry, then waits in the kick's OnLeave resolvers (on the core, `.joinAfterKick`'s effects); the adapter supersedes the first session only at the admission | by read; Tk, red under m1 |

The core rows are live from PR C's switch on. No core-only production window is shown (P10), so "before PR C" rests on rebase cost (Q2).

## Probes

Environment for the reads: main 7b3a61b9, no build. The runs are quoted with their own environment.

**P1, the actor tickless window (confirmed).** Branch `probe/1055-intake-after-leave` @ ab5e8686 on main c0e72b59, `Tests/SwiftStateTreeTests/IntakeAfterLeaveProbeTests.swift`, Linux, Swift 6.4.3, debug. The run is quoted from #1055.

The steps:
1. p1/c1/s1 joins a tickless land.
2. `debugFreeze(1)`.
3. `keeper.submitAction` (amount 7) runs, and the test waits for "input-held-frozen".
4. `leave(p1, c1, s1)` completes, and the entry is nil.
5. `debugResume(1)`.

```
#1055 probe: total=7 log=["join", "leave", "action"]
✘ ... Expectation failed: state.total == 0 (state.total → 7)
✘ ... Expectation failed: !state.log.contains("action") (state.log → ["join", "leave", "action"])
✘ Test run with 1 test in 1 suite failed after 0.008 seconds with 2 issues.
```

**P2, the core path's `.awaitInitialized` window on a tick land (withdrawn in rev 3; see P10).** Kept for the record. Its hook sent the leave inside the core's batch, so the run showed batch ordering, not a suspension a production leave can enter. Branch `probe/1055-core` @ 4b3b40d3, on 4d-5 PR C's probe head `probe/700-4d-5-c-gate4` @ fbd67324, not for merge. File: `Tests/SwiftStateTreeTests/IntakeAfterLeaveCoreProbeTests.swift`.

The setup:
- A live keeper under `LandKeeperTesting.$path.withValue(.core)`.
- A tick land: an hour's interval, `autoStartLoops: false`, ticks from `stepTickOnce`.
- The sender joined, with ticks stepped while the join runs.

**The probe adds no await.** It arms the core's own synchronous test hook `TurnCore.onResumeForTesting`. `drainProducts` calls that hook on the core's executor, right before `waiter.resume`. At the next resume, which is the reply to the facade's `.awaitInitialized`, the hook sends the sender's `.leave`. Inside the batch the send is queued, not stepped.

**The discriminator.** A probe-only record in `rejectSenderIfSuperseded` notes, per player ID, whether the input's intake saw an entry:
- `["noEntry"]`: the leave overtook the intake, the #1055 gap;
- `["entry"]`: the intake admitted a member, and the leave came after it. That is a different question, and this plan's ticket doesn't change it.

The applied log order can't tell the two apart on a tick land, because an input is sequenced at intake and applied at a later tick.

Cases: an action and a client event, each with and without the leave.

**The run.** Environment: Linux, the cloud worker's `swift:6.4.3-noble` build image, debug. Commands: `swift build --build-tests`, then `swift test --skip-build --filter IntakeAfterLeaveCoreProbeTests`, 3 runs. Run 1, verbatim (from #1055, issuecomment-7400014579):
```
#1055 core probe clientEvent leaves=false: intakeSaw=["entry"] total=7 log=["join", "event"] thrown=nil entryAfterCall=Optional((clientID: Optional(c1), sessionID: Optional(s1))) hook=[]
#1055 core probe action leaves=false: intakeSaw=["entry"] total=7 log=["join", "action"] thrown=nil entryAfterCall=Optional((clientID: Optional(c1), sessionID: Optional(s1))) hook=[]
#1055 core probe action leaves=true: intakeSaw=["noEntry"] total=7 log=["join", "leave", "action"] thrown=nil entryAfterCall=nil hook=["resume InputID(raw: 106): leave sent; entry gone inside the hook (false: queued in the batch): false"]
#1055 core probe clientEvent leaves=true: intakeSaw=["noEntry"] total=7 log=["join", "leave", "event"] thrown=nil entryAfterCall=nil hook=["resume InputID(raw: 104): leave sent; entry gone inside the hook (false: queued in the batch): false"]
✘ Test "PROBE #1055 core: a tick land's input whose sender leaves while the facade's .awaitInitialized reply resumes it isn't applied" recorded an issue with 2 arguments input → action, leaves → true at IntakeAfterLeaveCoreProbeTests.swift:167:13: Expectation failed: state.total == 0
✘ Test "PROBE #1055 core: a tick land's input whose sender leaves while the facade's .awaitInitialized reply resumes it isn't applied" recorded an issue with 2 arguments input → clientEvent, leaves → true at IntakeAfterLeaveCoreProbeTests.swift:167:13: Expectation failed: state.total == 0
✘ Test "PROBE #1055 core: a tick land's input whose sender leaves while the facade's .awaitInitialized reply resumes it isn't applied" with 4 test cases failed after 0.029 seconds with 2 issues.
✘ Suite "PROBE #1055: the core path's .awaitInitialized window on a tick land" failed after 0.029 seconds with 2 issues.
✘ Test run with 1 test in 1 suite failed after 0.030 seconds with 2 issues.
```

What it shows:
- **The gap.** Runs 2 and 3 are identical except for the resume `InputID` numbers. With the leave, both inputs give `intakeSaw=["noEntry"]` in all 3 runs: the leave stepped before the input's intake, which then admitted it with no entry and applied it (`total=7`).
- **The hook.** "false: queued in the batch" is expected. The hook's send runs inside `drainProducts`, so the leave is queued there, and the discriminator decides.
- **The controls.** Without the leave, `intakeSaw=["entry"]` and `total=7`. The `intakeSaw.count == 1` control passed.

~~So the `.awaitInitialized` window is a #1055 window for actions and client events alike.~~ Withdrawn: the leave was the hook's, sent inside the batch (P10). A Mac run of an earlier commit, without the discriminator, is withdrawn and not quoted: its log order alone couldn't tell this case from an input admitted while the sender was a member and applied after the leave.

Rev 1's P2 (`probe/1055-tick` @ f545638b, a hold in the adapter) is withdrawn. It made the window it was meant to find, and its run was blocked by the join's flip waiting for a tick.

**P3, the actor path's tick land has no window (verified by read, main 7b3a61b9).**
- `TransportAdapter.swift:118-119`: `public nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }`.
- `LandKeeper.swift:1326-1328`: `private func ensureInitialized() async throws { try throwIfInitializationFailed(); if model.didInitialize { return } …`.
- `submit`: `debugWaitWhileFrozen()` sits inside `if isTickless`.

From the stamp's capture to the intake segment, the only `await` in production that gives up the executor is the routing call, which comes before #1053's check. T4c's hold is a test seam right before `route`, not a second production await.

**P4, both paths reach one intake check (verified, read).** The actor path's entries and the core's four inputs call the same model functions:
```
$ grep -rn "actionIntakeBody(\|clientEventIntake(" Sources | grep -v "func "
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:1219: … m.actionIntakeBody(…      (.admitAction, a tick land's action)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:1241: … m.clientEventIntake(…     (.admitClientEvent, a tick land's event)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:2247: … m.actionIntakeBody(…      (.action, a tickless land's action)
Sources/SwiftStateTree/Runtime/KeeperMachine.swift:2297: … m.clientEventIntake(…     (.clientEvent, a tickless land's event)
Sources/SwiftStateTree/Runtime/LandKeeper.swift:3019: … m.actionIntakeBody(…         (the actor path's submit)
Sources/SwiftStateTree/Runtime/LandKeeper.swift:3089: … m.clientEventIntake(…        (the actor path's handleClientEvent)
```
- The core's four inputs carry a `KeeperCaller`.
- The actor path passes the IDs straight in, with no `KeeperCaller`. So the model functions take the ticket as their own required parameter, `ticket: SenderTicket`, and the core reads it from `KeeperCaller.ticket`.

**P5, the core's freeze barrier keeps the caller (verified, read).** `holdAtFreezeBarrier(store, .action(envelope, who, …, caller: caller))` re-sends the same input, with its `KeeperCaller`, at resume. A ticket in `KeeperCaller` survives the barrier.

**P6, PR A doesn't touch these symbols (verified at #1037's pre-merge head; superseded).** On main, PR A forwards `joinReportingAdmission`, `handleActionEnvelope`, `submitAction` and `handleClientEvent` to the core, and this plan edits those forwards (`KeeperOwner.swift`). See "How it fits #700".
```
$ git diff origin/main...origin/feat/700-4d-5-cutover -- Sources | grep -c 'rejectSenderIfSuperseded\|actionIntakeBody\|clientEventIntake\|struct KeeperCaller\|admitJoiningSession\|struct KeeperJoinOutcome'
0
```
That is at #1037's head 0cbf1bd5.

**P7, the generation's one minting site and the outcome sites (verified, read).**
```
$ git grep -n 'entryGenerations.next()' origin/main -- Sources
Sources/SwiftStateTree/Runtime/LandKeeper.swift:6651:        let entryGeneration = entryGenerations.next()
$ git grep -n 'KeeperJoinOutcome(decision\|JoinOutcome(decision' origin/main -- Sources
KeeperMachine.swift:2158   (the core's J3b, after .admit; no generation in scope)
LandKeeper.swift:2036      (the actor's J3b, after .admit; no generation in scope)
LandKeeper.swift:6664      (joinInsert, no OnJoin, not admitted through the transport)
LandKeeper.swift:6722      (joinAfterAdmission)
LandKeeper.swift:8963      (a deny)
LandKeeper.swift:8976      (refusedStale)
```
`joinInsert` mints the generation, and nothing else writes it. The only in-place write to an entry after that is `onJoinPending`, which keeps the generation (Review on rev 1, checked).

**P8, the non-deferring join's window (verified by read, Review on rev 1).**
- The adapter's `admitJoining` calls `registerPlayer` inside the keeper's join, through `admitJoiningSession`.
- Frames are deferred only when `inTurn.joinResponse` returns a response.
- The legacy `.join` (`performJoin` without a response builder) and a builder that returns nil leave `inTurn` nil.
- On a tickless land with OnJoin, the join then awaits its input turn (`LandKeeper.swift:2048`) before `performJoinQueued` resumes.
- Frames that arrive in that gap are dispatched with the membership published at admission. A generation written after the join returns is too late for them, so it has to be written at the admission. T4b tests this.

**P9, the delivery after an action's resolvers checks the intake ticket (verified, read).** `validateDelivery`, `LandKeeper.swift`:
```swift
if let generation = ticket.entryGeneration, players[item.playerID]?.generation != generation {
```
With the fix, a ticketed input's intake ticket is its admitted generation, so this check covers the resolver window unchanged.

**Prior art.** This is generation fencing: a token minted where the authority admits a client, carried with each request, and checked by the resource against the current one. Examples are Chubby's sequencers, ZooKeeper's epochs, and the fencing token in Kleppmann's 2016 note on distributed locking.
- In this repository, the keeper already fences its own resolver window with the entry generation (P9).
- `Notes/solutions/2026-11-27-after-an-await-recheck-the-slot-by-identity-not-key.md` is the rule: re-check the slot by its identity, never by its key. That is why the generation is carried from the insert, not read back by key.
- `Notes/solutions/2026-12-03-a-nonisolated-async-call-from-an-actor-is-a-suspension-point-check-a-ticket-from-before-it.md` (in #1053) is #1039's adapter-side half of the same window.

**P10, the hook-free handoff (rev 3, MF1).** `IntakeHandoffProbeTests` at b418fa89 (not for merge): a tick land; a frame and an adapter disconnect as two Tasks, with no hold or hook; 300 runs per path and input. Linux x86_64, Swift 6.4.3, debug:

```
actor clientEvent: intake before leave=300
actor action: intake before leave=300
core clientEvent: dropped=13 intake before leave=287
core action: dropped=12 intake before leave=288
```

No run had a window, that is, a frame that passed the stamp check and was then refused at the intake: 0 of 1,200.

The drops come before the check. A v2 of the probe labelled each outcome by flip and deferral, ×3, on the same environment: every outcome read `(not flipped, direct)`. Actor drops: 1 in 1,800 runs; core drops: 55 in 1,800. The disconnect reached the adapter before the frame's direct dispatch, and #1053 dropped the frame. No frame was deferred to a flip on either path.

The read that explains the zero (Review on #1067): on an initialized land, the facade's `.awaitInitialized` steps inside `sendAndWait`'s continuation closure (`TurnActor.swift:59-62`), with `submit` stepping inline (`:352-361`). So the facade gives up no executor between the adapter's check and the intake. A probe alone can't show that a window is absent; the read and the probe together do.

Outside the debug freeze, an adapter leave doesn't reach the gap. (A tickless freeze parks the frame after the check, and an adapter disconnect can end the entry while it is parked: `onDisconnect` → the membership queue's `handleDisconnectQueued`, which invalidates the stamp and unbinds the session, then awaits `keeper.leave`. The fix refuses the parked frame as `left`; T1d runs that path, where T1 ends the entry with a direct keeper call.) Through NIO this window doesn't open: `WebSocketSessionHandler` runs a session's connect, message batches and disconnect on one `InboundTaskChain` (`InboundTaskChain.swift:14-25`, each operation starts after the previous one returned), so a socket close waits for the parked frame's `onMessage`. T1d calls `adapter.onDisconnect` directly while `onMessage` is suspended, as a delegate caller with no per-session order can (a direct host call, another `Transport`, `LandRouter.onDisconnect`): it guards the adapter's contract, since `TransportDelegate` promises no per-session order, not a NIO-reachable path. The windows that remain are keeper-only changes: a kick (Tk), a host's direct `keeper.leave` across the route call (T4c), and the debug freeze (T1, T1d, T2, T2k, T6).
- **febd61e7 (T1d's m1 result in § Tests):** no new probe of its own. It quotes the m1 mutant run already made (Linux, at e0b1ea83, `let ticket = SenderTicket.unfenced` shadowing the parameter in `rejectSenderIfSuperseded`): killed, with T1d failing on both paths and inputs at `IntakeAdmittedMembershipTests.swift`:391–393 while its own control stays green, and 11 of 21 tests failing in all. § Tests replaces the earlier "pending" sentence with it.

## Design

**The ticket.** A package enum in `SwiftStateTree`:
```swift
package enum SenderTicket: Sendable, Hashable, CustomStringConvertible {
    /// The keeper entry generation the sender was admitted under (`KeeperPlayerEntry.generation`).
    case entry(Epoch)
    /// No admitted entry: a direct caller, or a session the adapter registered without one.
    case unfenced
}
```

1. **Minted at the insert, carried as a required value.**
   - `joinInsert` puts `entryGeneration` into what the join carries:
     - `JoinRequest.admit(decided, joinSequence:, entryGeneration:)`;
     - the core's `.admit` handling;
     - `joinAppend`, from `OnJoinCapture.entryGeneration`, which already holds it;
     - `joinAfterAdmission(…, entryGeneration:)`.
   - The join's outcome carries it: `KeeperJoinOutcome.inserted(_:entryGeneration:admitted:)` at the four insert sites, `.notInserted(_:refusedStale:)` at the deny and refusedStale sites. The memberwise init is private, so an inserted outcome can't be built without its generation.
   - Nothing reads it back from `players[playerID]` by key.
2. **Published at admission, in the insert's segment or the OnJoin append's.**
   - The two `LandKeeperTransport` admission requirements take `entryGeneration: Epoch` in place (rev 3), with no second pair:
     - `admitJoiningSession(playerID:clientID:sessionID:joinSequence:entryGeneration:)`, default `.notAdmitted`;
     - `admitJoiningSessionInStep(playerID:clientID:sessionID:joinSequence:entryGeneration:recordsSyncStream:)`, whose default forwards to the first.
   - The keeper calls them from `admitJoiningInTurn` on the actor path and `admitJoiningBody` on the core.
   - The adapter implements them and passes `.entry(entryGeneration)` into its `admitJoining`, which binds it with `registerPlayer` in the same segment.
   - A join that isn't admitted through the transport (not in turn) is admitted by the adapter after the join returns, from `outcome.entryGeneration`, in the segment after the await. That is today's place for the binding, so frames can't arrive before it.
3. **The adapter's lifecycle** (`MembershipCoordinator`):
   - `registerPlayer(sessionID:playerID:authInfo:ticket:)` takes a required `ticket: SenderTicket`. It writes `admittedTickets[sessionID]` first, before the early return for a re-registration of the same membership, with one exception: an `.unfenced` registration never replaces an `.entry` ticket of the same player (never-downgrade). The kept generation can be dead: after a keeper-only leave, a registration that finds no entry, and a keeper rejoin, the session's input is refused as `replaced` until a registration after the insert binds the new generation. `registerSession`'s doc says so, and T6d pins it.
   - The callers and their tickets:

     | Caller | Ticket |
     |---|---|
     | `admitJoining` | from the admission, or from the outcome |
     | `_registerSessionImpl`, from `performJoinQueued` | `.entry` of the outcome |
     | `_registerSessionImpl`, from the public `registerSession` | `.entry` of the generation `entrySession(for:)` now returns, or `.unfenced` when the keeper has no entry for the player |

     `_registerSessionImpl` takes it as a required parameter and writes it after `sessionTickets.resolve`, in `registerPlayer`'s segment.
   - Removed with the binding: in `unregisterSession`, in `removeJoinedPlayer` and in `invalidateMembership`.
   - Read in one segment with the stamp: the inbound capture reads `currentMembershipStamp(for:)`, `clientID(for:)` and `admittedTicket(for:)` together. #1053's `InboundSender` gains a required `ticket: SenderTicket`.
   - A stamp without a ticket can't happen: every bind writes one, and every path that ends a stamp removes it. The capture `assertionFailure`s on it and drops the frame, as for a missing stamp.
4. **The caller carries it.**
   - `KeeperCaller.ticket: SenderTicket`, required.
   - The package entries take a required `ticket:`:
     - `submitAction(_:playerID:clientID:sessionID:ticket:)`;
     - a package `handleClientEvent(_:playerID:clientID:sessionID:ticket:)`;
     - the facade twins of both in `KeeperOwner.swift`.

     The label differs and there's no default. A four-argument `submitAction` overload stays for the direct callers (tests, the determinism check, benchmarks) and passes `.unfenced`; the adapter could call it too, which Review flagged (a nit, renaming it is a follow-up).
   - The public `handleClientEvent` and `handleActionEnvelope` (a `LandKeeperProtocol` requirement) keep their signatures and pass `.unfenced` explicitly. The adapter calls neither of them for client input.
   - `actionIntakeBody` and `clientEventIntake` take `ticket:`. The actor path passes its parameter, and the core passes `caller.ticket`.
   - The adapter passes `admitted.ticket` in `handleActionRequest` and in the client-event branch.
5. **The check** (`rejectSenderIfSuperseded(…, ticket:)`):
   - **`.unfenced`:** today's rule, unchanged: the system exemption, no entry passes, and another client or session is refused.
   - **`.entry(g)`:** no system exemption (#1062 is why). Refused when the player has no entry (reason `left`) or its generation isn't `g` (reason `replaced`). Then the client and session check runs as today (reason `otherSender`): `registerClient` can change a session's client without a new keeper entry (`MembershipCoordinator.registerClient`), and today's check refuses that.
   - The refusal throws `LandInputRejection.senderSuperseded` and counts in `supersededSenderRejections`.
   - The log gets a `reason` key and a message for each reason. Today's message says "a newer session … replaced the sender's" in every case, which is wrong for a leave. `left` and `replaced` log at debug: a session the transport keeps bound after a keeper-only leave would otherwise log a warning per frame. `otherSender` stays a warning.
   - The intake ticket (`actionTicket`) then equals `g`, so delivery after the resolvers checks it (P9).
6. **Server inputs, joins and leaves** are unchanged: none has a sender entry to fence.

## How it fits #700

The check is in the shared model function, so one change covers both paths (P4). The ticket rides `KeeperCaller` on the core, keeps its caller through the freeze barrier (P5), and is a required parameter on the actor path.

**PR C's dependencies.** PR A (#1037) already forwards `joinReportingAdmission`, `handleActionEnvelope`, `submitAction` and `handleClientEvent` to the core on main; this plan edits those forwards (`KeeperOwner.swift`) and the core's join outcome (`KeeperMachine.swift`). PR C's one new obligation from this plan: forward `entrySession` (with its third field, the generation) as a synchronous read, with no hop. Before PR C, on `.core`, `entrySession` reads the actor's model, so on a core keeper it returns nil and the public `registerSession` binds `.unfenced`. That is why T6, T6r, T6t and T6d run on the actor path only; they join `intakeFencePaths` once PR C forwards it.

**Order (Q2).** It lands after #1053 (it extends `InboundSender`) and PR A (#1037), and before PR C, for rebase cost: PR C moves the same intake, admission and `entrySession` code (P10 shows no core-only window). Whether it goes before or after PR B is a rebase question. Their overlap is the facade signatures in `KeeperOwner.swift`. Per the #700 priority rule, its review comes after PR B's.

## Tests

Each test is in one class. "Both paths" means the actor path and `LandKeeperTesting.path = .core`.

**Fails first on main** (through today's API; the run on main is quoted on the pull request):

| Test | What it runs | Expected on the fix |
|---|---|---|
| T1 | Tickless, both paths, action and client event. A library join; freeze; a frame held in the window (the actor's freeze wait, the core's barrier); a keeper leave; resume. | Not applied; refusal `left`. |
| T2 | T1 with a keeper leave and join under the same IDs. | Not applied; refusal `replaced`. |
| T2k | T1 with a keeper join under the same IDs while the entry exists (the kick). | Not applied; refusal `replaced`. |
| T6 | Actor only until PR C. A host join (`registerSession`); T1's window. | Not applied; `left`. |
| T6r | T6 with a keeper rejoin and a re-registration in the window, then a new frame. | Only the new frame is applied (100, not 107). |

**Red under m1** (the intake treats `.entry` as `.unfenced`, main's check), shown on this branch instead of on main: T4c and T1d were written after the fix (T4c's control is the route-call gate); Tk's control waits for the intake's probe label, which main doesn't have. m1's run on Tk covers both paths (rev 5). T1d's m1 run (Linux, at e0b1ea83, whose Sources differ from this head's only in comments; m1 as `let ticket = SenderTicket.unfenced` shadowing the parameter in `rejectSenderIfSuperseded`): killed, no trap or hang; T1d fails on both paths and both inputs at its three outcome assertions (total, log, refusals: `IntakeAdmittedMembershipTests.swift:391`, `:392`, `:393`), while its own control (the disconnect's keeper leave removed the entry) stays green. m1 undoes the whole check, so the same run also fails T1, T2, T2k, T4c, T5, T6, T6d, T6r, T8 and Tk (11 of 21 tests); the registration and binding cases, T4a, T4b, T6t, T7, T8d, T9 and the direct-caller pin stay green.

| Test | What it runs | Expected on the fix |
|---|---|---|
| T1d | T1 with an adapter disconnect (`onDisconnect`: unbind, then the keeper's leave) instead of a keeper leave. | Not applied; refusal `left`. |
| T4c | Both paths. A frame held at `.inboundRouteCall`; a keeper leave (and, in the second row, a keeper join); release. | Not applied; `left` / `replaced`. |
| Tk | Both paths, OnLeave resolvers gated. A second session's library join kicks the first; while the kick's resolvers wait, the first session sends. | Not applied; `left`. |

**Lands with the fix** (it needs `SenderTicket` or the probe labels):

| Test | What it runs | Expected |
|---|---|---|
| T4a | Both paths. A library join, then a frame. | The intake saw `entry(g)`, `g` the entry's generation. |
| T4b | Actor. A non-deferring join waits for its OnJoin input turn (held at `.inputDrain`); a frame sent then. | The intake saw `entry(g)` before the join returned. |
| T5 | Both paths, tickless and tick. `submitAction(ticket:)` and `handleClientEvent(ticket:)` with a matching ticket, a stale one after a leave, a stale one after a rejoin, and `.unfenced` after a leave; `handleActionEnvelope` unfenced. | accepted / `left` / `replaced` / accepted, the same on both paths; the intake saw the ticket sent. |
| T8 | Both paths. A ticketed input from the system player ID, and from the system client ID, with no entry; then the system ID joins and an unfenced input comes from another session. | Refused `left`; the unfenced one reaches the exemption and is applied. |
| T8d | Both paths. The system player joins; a ticketed action with a gated resolver; the entry leaves during the resolver. | Refused at delivery (`actionTicket` keeps the generation). |
| T6t | Actor. `registerSession`'s ticket, and a rebind to a player with no entry. | `entry(g)`, then `unfenced`. |
| T6d | Actor. A keeper-only leave, a `registerSession` with no entry, a keeper rejoin, a frame; then a re-registration and a frame. | Refused `replaced` (the dead generation is kept); after the re-registration, applied. |
| Coordinator | `registerPlayer`'s ticket: written before the early return, never downgraded for the same player, removed on all three teardown paths. | As stated. |

**Guards** (green before and after): T7 (an OnJoin-resolver member's frame after the join is applied), T9 (a matching generation from another client, or another session, is refused `otherSender`), and the pin (a direct unfenced call after a leave in the window is applied).

**Mutants** (on the cloud, listed on the pull request):

| Mutant | What it changes | Expected red |
|---|---|---|
| m1 | The intake treats `.entry` as `.unfenced` | T1, T1d, T2, T2k, T4c, Tk, T6, T6r, T6d, T5's stale rows, T8 |
| m2 | With `.entry`, only the client and session are compared when an entry exists | T2, T2k, T4c's rejoin row, T6r, T6d, T5's `staleAfterRejoin` |
| m3 | `InboundSender.ticket` is always `.unfenced` | T4a, T4b, T6t, T6d, T4c, Tk, and every fails-first row through the adapter |
| m4 | The admission binds `.unfenced`; `performJoin` writes the generation after the join returns | T4b |
| m5a–m5f | One intake site passes `.unfenced`: the actor's action and client event (both land kinds), and the core's `.action`, `.clientEvent` (tickless), `.admitAction` and `.admitClientEvent` (tick) | that site's T5 rows: m5a and m5b on tickless and tick, the core's on their land kind |
| m6 | `registerPlayer` writes the ticket only past its early return | the coordinator's re-registration case, T6r, T6d |
| m7 | The system exemption is kept for `.entry` | T8 |
| m8 | The client and session check is dropped for `.entry` | T9 |
| m9 | `actionTicket` checks the system IDs before the `.entry` line (the exemption first) | T8d |
| m10 | `registerPlayer` always overwrites (no never-downgrade) | the coordinator's `neverDowngrades`, T6d |

## Limits

- **A registration without a keeper entry.** The public `registerSession` for a player the keeper has no entry for registers `.unfenced`, and its inputs keep today's rule, unless the session is already bound to the same player with an `.entry` ticket: then that ticket is kept (never-downgrade), even when its generation is dead (T6d). That path is a direct registration, not a join; #1040 lists it.
- **A session bound after a keeper-only leave.** The adapter doesn't learn of a leave it didn't make, so the session stays bound, and each of its frames is refused as `left` (logged at debug, counted). Unbinding or closing such a session is a follow-up.
- **Callers that stay `.unfenced` on purpose:** the public `handleClientEvent` and `handleActionEnvelope`, `LandKeeperProtocol`'s callers, `DeterminismCheck`, the benchmarks, and tests that call the keeper directly.
- **`_system` at join** (#1062, probe first). This plan only stops ticketed input from using the exemption.
- **Before the adapter.** The `LandRouter` window and the legacy `.join`'s reads by session ID are #1040's.
- **`handleActionRequest`'s answer ticket** (`?? issue(sessionID)` after an await) stays with #546.

## Questions

- **Q1, a new rejection case or a widened one.** Recommendation: widen `LandInputRejection.senderSuperseded`'s meaning, with no new case. A new public case breaks an exhaustive `switch` in adopters' code, and the adapter handles both the same way. The log's `reason` key tells a leave from a replacement.
- **Q2, the order.** Recommendation: after #1053 and PR A, before PR C. P10 shows no core-only window, so the reason is rebase cost: PR C moves the same intake, admission and `entrySession` code, and landing this first keeps one rebase on PR C instead of two.

## Public API

- **`LandKeeperTransport`:** the two admission requirements take `entryGeneration: Epoch` in place (rev 3); the defaults keep `.notAdmitted` and the in-step default forwards. A conformer that implemented the old signatures still compiles, but its methods no longer witness the requirements: the default (`.notAdmitted`) answers instead, so its joins are not admitted in the turn. The library's only conformer is `TransportAdapter`; the change is named in the release notes.
- **`LandInputRejection.senderSuperseded`:** its documented meaning widens to "the membership the sender was admitted under is no longer the player's entry, or another client or session sent it". This is a behavior change: a ticketed input from a membership that left or was replaced is refused at the keeper's intake, where today it is applied as a non-member or as the new membership. `validateDelivery` already throws it for a leave during an action's resolvers.
- **Unchanged:** the public `handleClientEvent`, `handleActionEnvelope` and `LandKeeperProtocol` keep their signatures and pass `.unfenced`.
- **New package-level types:** `SenderTicket`, plus the package parameters above. `Epoch` is already public.
