# F5: the keeper's drain and stop onto a flow, and the landFailure mail (#1335 §4)

Status: rev 0.2, with F5-core's code. Rev 0 GO (Review 6304135013); rev 0.1 folded in its two shoulds and a nit. Rev 0.2, from Review's early read on F5-core: the teardown never waits on a key, so the host begins it once no tick is in flight; the commit rule keys on what a step touched, not on its entry; and `flowEndAll` refuses a live teardown. Rev 0.3 (F5-0's take shape, before its code): where a mid-step reader takes the mail, the set-once `notedFailure` its readers share, the final check's take (a core gap), in-step writers that don't post, exactly one consumer per failure, #999's row, and the replay row dropped. Umbrella: #1335 §4:
- F5a, F5b, F5c;
- the `landFailure` mail from #700;
- checked at F5: #698;
- the plan decides #593's OnFinalize item.

It comes after #1238 (merged as plan #1344, code in #1347): the drain flow's events route through `flowRoute`. It is independent of F4's maintainer items.

## 1. What exists (read at origin/main c978ccb4; mac-mini-3's inventory at a22ab5fb)

**How a drain starts.** A live keeper's drain is already a chain of core steps with effects, driven by hand:
- `.shutdown` (KeeperMachine.swift ~:1226), from `LandKeeper.forceShutdown` and `KeeperOwner.forceShutdown` (single flight);
- the empty-room timer (`destroyTimerFired`);
- a land failure (`startFailureTeardownIfNeeded`, KeeperMachine.swift:2706-2712). It emits `.failureTeardown(failure, port:)`, whose task (LiveLandTurns.swift:746-764):
  - awaits `port?.landDidFail(failure)`;
  - then sends `.drainStart`.
- An ordinary drain emits `.drainStarting`, and the owner sends `.drainStart` (:767-790).

**The steps, with `drainPhase` (`DrainPhase`, KeeperModel.swift:616) as a hand-written state machine:**
1. `.drainStart` (KeeperMachine.swift:1118):
   - `loopEpoch` moves;
   - `drainRequested` is set;
   - `drainBegin` (LandKeeper.swift:6699) cancels the destroy timer and drops the pending inputs and the flows' input turns;
   - it then either waits for the tick in flight (`.waitForTick`, resumed by `.tickRecordTaken` at :2522) or goes on.
2. `.runDestroyResolvers(step)` → effect `.destroyResolvers` → `.destroyHandlerResolved` (:1135; `destroyHandlerResolved`, LandKeeper.swift:6817).
   - It runs once per destroy handler kind (OnDestroyWhenEmpty, then OnFinalize).
   - A resolver failure logs and skips the handler.
3. `.runAfterFinalize` → effect `.afterFinalize` (with the step scope) → `.afterFinalizeReturned` (:1145; `drainAfterFinalize` :6838).
4. `.notifyTransport`: the port read again here (`attachedTransport ?? sharedBoundRequester.port`, :1962) → effect → `onLandDestroyed` → `.drainFinished` (:1153). In that step it:
   - runs `drainFinished` (LandKeeper.swift:6850);
   - installs the released stand-in;
   - detaches the transport;
   - answers the stop callers and the `.drainEnded` waits;
   - ends the core, or defers that to the initialization's end.

`drainDrive` (KeeperMachine.swift:1946-1965) maps each `KeeperDrainRequest` onto the core and sets the phase. Every result case preconditions on the phase it expects.

**Reevaluation's teardown** (`runForceShutdown`, LandKeeper.swift:2232; `shutdownIfIdle`, LandKeeper+ReplayLegacy.swift:963) is actor code that awaits and then mutates. It stays with #612, as F4's reevaluation leave does.

**`LandFailureMailbox`** (LandFailureMailbox.swift:14) is a set-once box on the keeper (#732).
- **Writers**:
  - `notePendingFailure` (LandKeeper.swift:395);
  - the adapter's `closeAndNoteOutsideTurn` (TransportAdapter.swift:7119), then `submitNotedFailure` → `keeper.submitLandFailure` → `.landFailure`.
- **Readers at step boundaries**: `applyPendingTransportFailure` (LandKeeper.swift:5765), from `finishApply`, `runTurnOutputs`, `settleBody` and `syncOnlyTurnBody`.
- **About eight mid-step readers**: `applyInputs` :6899/:6904/:6914, the flows' final check (KeeperFlows.swift:179, KeeperJoinFlow.swift:789/:798, KeeperMachine.swift:2507), and others.
- **The core's mailbox already exists**:
  - `Machine.Mail` (Machine.swift:30, default `Never`);
  - `TurnActor.post` (nonisolated, no await);
  - `takeMail` before a step;
  - `Turn.takeMail()` inside a step, recorded for replay by its step and take index (Turn.swift:36-47).
  - No production machine declares `Mail` yet.

**#698**:
- the failure teardown captures the port at KeeperMachine.swift:2708 (for `landDidFail`);
- `.notifyTransport` reads it again at :1962 (for `onLandDestroyed`);
- `setTransportBody` (:2252) refuses only after `destructionFinished`.

So a `setTransport(B)` while the land fails or drains rebinds the transport: B gets `onLandDestroyed`, and A, which was closed, never runs its destroy cleanup. Production's `LandManager` attaches once, but `setTransport` is public.

**#593's OnFinalize item is already done in code.** `OnFinalize`'s body is `(inout State, LandContext) -> Void` (LandDSL.swift:813-818; "The body can't throw (#593)", :803-806), and so is `DestroyWhenEmpty`'s handler (:690-697). The open part is what a resolver failure does: it skips the body (LandKeeper.swift:6817-6830).

## 2. Decisions this plan follows

- **#1335**: the drain moves onto a flow, and the drive is deleted. Each step is a link. No keeper state changes after an await outside a step (the CLAUDE.md reentrancy rule).
- **The mailbox rule** (CLAUDE.md): mail that the keeper must see before its next step is posted to the core's mailbox. `LandFailureMailbox` does the job until a `landFailure` mail replaces it (#700, #732).
- **The F series**: a behavior change ships apart from the mechanical move.

## 3. Design

### 3.0 Core gap: a flow that runs through the drain and the land's failure (F5-core)

The engine can't run this flow today. Read at c978ccb4:
- **`runsDuringDrain()` covers only the begin** (FlowBuilder.swift:563-573). Every later seam runs seam check 2, `if flowIsDraining(turn.behavior) { return .drain }` (Flow.swift:2099). So the drain flow's first request result would exit it with `onDrain`, because the keeper's drain flag is set before link 0 (`flowIsDraining` reads `drainFlag`, KeeperFlows.swift:90).
- **The fail-stop settles every flow on a failed land.** Each step's final check reads `flowFinalCheck` (Flow.swift:2414), and a failure settles the step (`settle`). `noteHostFailure` (:1383) records it for every exit body and the end's walk. P1b shows what that does to a flow whose result steps on a failed land:
  - the step settles (`settlements=1`);
  - no exit runs;
  - the instance waits at that link for the land's end (`awaitingEnd=true link=0`), so its next link and its next request never run.
  - A frameless host's apply still wrote its model (`committed=[7]`). The keeper's frame drops those writes (KeeperFlowFrameTests.swift:468).
  - That frameless write isn't reachable in production: the adapter, the only frameless production host, has a `flowFinalCheck` that is always nil.

  A failure start runs entirely on a failed land, so it would stop at its first request.

The core is fixed first, in two halves (Review's early read, 2026-12-12). (B), keeping the drain a driven chain, and (C), splitting the drain, are rejected.

**Half 1, the drain: a whole-flow drain declaration.**
- `runsDuringDrain(.everySeam)` skips seam check 2 at every seam of the flow.
- Today's begin-only form stays as `runsDuringDrain()` (`.begin`). The leave and stop flows keep it, so they still stop at a later seam.
- Red first on `FlowProbeMachine`: a flow marked `.everySeam` whose request result arrives during the drain commits its next link. The begin-only form exits there with `onDrain` (P1a).

**Half 2, the fail-stop: the premise first.** What must the freeze drain still do on a failed land that the settlement doesn't already do? Read at c978ccb4:
- The settlement ends every other instance with its exit, and `failLand` answers the callers.
- The teardown still makes two **port calls**, so they're requests, not synchronous host work:
  - `landDidFail(failure)` (LiveLandTurns.swift:757-764);
  - `onLandDestroyed` (`.notifyTransport`, KeeperMachine.swift:1962).
- It also runs the **destroy handlers on a failed land**. `drainAfterTicks` (LandKeeper.swift:6721-6740) skips them only on an initialization failure or in reevaluation mode, not on a land failure. OnFinalize can have resolvers (requests), and AfterFinalize is awaited. `LandFailureTests` pins this: "the destroy ran with both players' joins and the action, and no OnLeave" (LandFailureTests.swift:174, `finalized.all == ["finalize:join,join,action"]`).

So a teardown flow commits links on a failed land. That needs the exemption, and these rows:
- **(a) The settlement ends every instance except the teardown, whenever the failure comes.**
  - On a failure start, the teardown begins only after the settlement has ended every other instance.
  - A land can also fail during an ordinary drain (a stop or the empty-room timer). An example is a sync encode failure while OnFinalize's resolvers run. In that case the teardown is already running and leave flows may be live. The settlement ends those and keeps the teardown.
  - Either way, a step on a failed land commits exactly when its staging touched the teardown instance and no other, whatever its entry. A host input's step that begins the teardown commits too. A step that touched the teardown and another instance stops the process (a precondition).
  - Today `startFailureTeardownIfNeeded` returns on `drainRequested` (KeeperMachine.swift ~:2707), so that path makes no `landDidFail` call. F5a keeps that, with a row that pins it. Calling `landDidFail` there would be a separate behavior change, and it isn't made here.
- **(b) No ordinary user code on a failed land.** The destroy handlers are the land's cleanup callback, as Erlang's `terminate/2` and Akka's `postStop` run after a failure, and they keep running, as `LandFailureTests` pins. No OnLeave, action, join or event handler runs after the failure, and no flow other than the teardown begins.
  - The teardown's link bodies run under D27's `FlowTripwire.committing`, except the destroy handlers' own apply, which the tripwire names.
  - **The destroy handlers keep running on a failed land, as today** (pinned by `LandFailureTests.swift:174`).
  - The alternative not taken: drop them on a failed land, so that half 2 shrinks to the two port calls. Nobody proposes changing the pinned behavior.
- **(c) The final check still runs.** A second failure is recorded with the first cause kept. The teardown's own failure (a link that throws) ends it without a retry, and the host goes on to notify and end, as today's drain logs and goes on.
- **(d) At most one teardown definition per host, begun only by the host.**
  - `flowBeginTeardown` has no caller parameter.
  - Its preconditions: the definition is the host's only teardown, and no teardown instance is live.
  - `flowEndAll` has a precondition that no teardown is live, so an early end can't answer the teardown `onDrain` and skip the transport's notice.
- **(e) A teardown step on a failed land doesn't count as settled.** On the keeper, `withFlowFrame` appends `frame.outputs` only when `!flows.stepSettled` (KeeperMachine.swift:2391). If a teardown step counted as settled, its requests would never leave the step: `landDidFail`, the resolvers, AfterFinalize and `onLandDestroyed`. So the exemption is that a step whose only engine work is the teardown instance doesn't set `stepSettled`, and the failure is still recorded, as (c) requires. F5-core's half-2 row runs on a framed machine (`FramedFlowMachine`): the request is filed and the frame's outputs are kept.

P1b shows the premise on main: a request flow on a land that fails during the request is settled, and it never gets past that link.

### 3.1 F5-0: the `landFailure` mail (before the flow)

- `KeeperModel.Mail = KeeperMail`, with one case: `landFailure(LandFailure)`.
- **Writers** post. `notePendingFailure` and the adapter's `closeAndNoteOutsideTurn` call `post(.landFailure(f))`, nonisolated and without an await. The awaited `submitLandFailure` hop goes, because the post wakes the core. The first failure wins, as the set-once box does: the handler ignores a second one.
- **Step-boundary readers**: `handleMail(.landFailure)` runs `applyPendingTransportFailure`'s body, as a control step. That replaces its four call sites at the step boundaries.
- **Mid-step readers take through the step.** Today's box is readable from anywhere at any time; a mail is seen only by a take, and `turn.takeMail()` needs the turn, which most readers don't hold: they run inside `step(behavior, store) { m, side, outputs in … }` bodies or engine closures. Read at f282e8b3, the readers are:
  - `applyInputs` (LandKeeper.swift :6459, :6464, :6474) and `finishApply` / `applyPendingTransportFailure` (:5318, :5325);
  - `runTurnOutputs` (:5846), `settleBody` (:7427), `syncOnlyTurnBody` (KeeperModel+Drivers.swift :144), and `applyReentryFailure` (:5357), which reads the box as the first cause;
  - engine closures with no turn: `KeeperFlowReads.closed` (KeeperFlows.swift :186), `joinFlowDrain` (KeeperJoinFlow.swift :698, :707), and the flow-settle precondition (KeeperMachine.swift :2391);
  - the engine's final fail-stop check, `flowFinalCheck` (KeeperFlows.swift :101), which sees only `behavior.flowReads`: no side and no turn. The engine calls it from `finishStep` (Flow.swift :2512, which holds `turn`) and from `noteHostFailure` (:1450);
  - the debug mirror (KeeperSideStore.swift :163).
- **The shape**:
  - `step(behavior, store, body)` (KeeperMachine.swift :2338, through `stepSubmitting`; 47 call sites) holds no turn, and it doesn't change (the smaller diff, Review's preference). Only the readers' call sites change: each builds a non-escaping `takeFailure: () -> Void` from the `&turn` its handler holds, and passes it into the body's call. That is how the same bodies get `flowInputTurn` and `sendFlowReply` today (KeeperMachine.swift :1129, :2485-2486, :2524, :2809: step bodies whose nested closures capture `&turn` while the step borrows the model). The closure calls `turn.takeMail()` and notes each `.landFailure` into the noted failure (a).
  - **F5-0's first red-first row** pins that shape at compile and run time: a reader's `takeFailure`, built from `&turn` while the step borrows the model `inout`, takes a failure posted from another thread mid-body. **Fallback** if exclusivity refuses it: one take before the body (at the call site, before `step`), plus the final check's take (below). A post during the body is then seen only at the final check, which still stops the commit (D27).
  - The readers in the first two groups call `takeFailure()` where they read the box today, then read the noted failure.
  - The engine closures and the debug mirror never take. They read the noted failure only: what this step or an earlier one took.
  - Each take site is named in the census.
- **The final check takes too (core gap).** The engine's last read before a commit is where a cross-thread post must still stop the commit (D27, P2). `flowFinalCheck` gets the turn: the engine passes `&turn` from `finishStep`, and from `noteHostFailure` where its caller holds one. The keeper's check takes the mail there before it reads the noted failure. This is a `SwiftStateTurns` change, with its own row on `FlowProbeMachine`: a failure posted from another thread after part 1 settles the step. `noteHostFailure`'s callers all hold `inout Turn<Self>` (read at 8b175d06: `flowEndAll` Flow.swift :2041, `flowEndStale` :2111, `exit` :2408; `finishStep` :2512). One exception to the take: a mail's own step has no take (Turn.swift `takeMail`'s doc), and `flowEndAll(_ mail:)` (:2127) enters the engine from a mail step. There the engine passes no take, and the check reads the noted failure only; the mail being stepped is the land's cause, and a post during it steps at the next check.
- **(a) The noted failure.** It lives where every reader reaches it, the side and `behavior.flowReads` alike: a set-once field on `KeeperFlowReads` (`notedFailure`), which replaces the box. The first failure noted stays, and a later one is logged and dropped, as the box does today. Only the core's own takes write it: `handleMail(.landFailure)`, the step's `takeFailure`, and the final check's take, all on the core. The one non-core writer is `noteReentry` on the actor path (c), which has no core mailbox. Anything may read it. Nothing reads the mailbox except those takers. It differs from today's box in who writes it: a writer outside the keeper posts mail and never touches it.
- **(b) One consumer per failure, and the first cause.**
  - The mailbox hands each mail to exactly one taker: a step's take or the boundary's `handleMail`, never both, because the take removes it.
  - Whichever takes it notes it in the noted failure. The land fails on the noted failure at that reader (`failLand`), in the same segment, as today.
  - A take whose reader only refuses (`joinFlowDrain`) leaves the apply to the step's end. The `step` wrapper ends with a backstop: a noted failure on a land not yet failed is applied there, before the step's outputs go out, as `withFlowFrame` applies one after a settled flow step today.
  - "First cause" in `applyReentryFailure`: take first, then the noted failure if there is one, else the sentinel's. That is today's `sharedTransportFailure.failure ?? reported`.
- **(c) Writers inside a step don't post.** Two writers run inside a turn today:
  - `refuseNestedQuery` (LandKeeper.swift :2752), live, when a nested call arrives during a core step;
  - `noteReentry` (:2594), on the actor path.
  
  Their cause is the sentinel's, and the step already fails on it through `applyReentryFailure`. A post from there would hand the same cause to a second consumer at the next boundary. So:
  - `refuseNestedQuery` decides from the refusal itself, in the core's synchronous `refuseNestedQuery` that records it: that call returns whether the refusal landed in a step the sentinel will fail (it counted into the running step's sentinel). It posts only when it didn't. No second read of `isStepping` after the refusal: a check-then-act there could give the cause two consumers;
  - `noteReentry` runs only on the actor path, which has no core mailbox. It notes into `notedFailure` directly, in its own turn, as it notes into the box today.
  
  A row pins it: a nested query refused during a core step fails the land once, and no mail is left in the mailbox after that step.
- **#999.** A tick land had nothing to apply a failure during its initialization: `.landFailure` queued a pending item for a tick, and no tick starts before the initialization ends. The mail steps the core whatever the tick, and `handleMail` fails the land there. `failLand` cancels OnInitialize's resolver run whatever the tick (`side.initializeResolversTask?.cancel()`, LandKeeper.swift :5415, read at 8b175d06; its await returns, and the initialization ends with the failure, #955). So the mail's `handleMail` → `failLand` ends the wait; the row below confirms it, red first.
- **The core's end on a mail**: `flowEndAll(_ mail:)` must not end the core while a teardown is live. A failure during an ordinary drain finds the teardown running, so the mail's step records the failure and leaves the end to the teardown's end. Otherwise it trips F5-core's precondition that no teardown is live at `flowEndAll`. A row pins it: a failure mail while the teardown runs, then the teardown finishes and the core ends once.
- **Deleted**: `LandFailureMailbox`, `pendingTransportFailure`, `sharedTransportFailure`, and the mailbox field in `KeeperFlowReads`.
- **The record**: unchanged. The land failure is still recorded in the tick frame (`ReevaluationTickFrame.landFailure`, 3.4). The core's mail record is the core's own, so the keeper's record format doesn't move.

### 3.2 F5a: the drain flow (behind a selector, both paths)

A `drain` flow on the keeper, declared `.teardown()` (§3.0, which implies `runsDuringDrain(.everySeam)`), `.unsuperseded()` and `.uncancellable()`. One instance per land, begun with `flowBeginTeardown`. Its start value says why it began: `.stop`, `.emptyRoom` or `.failure(LandFailure, port:)`.

**Before the flow, in the host's step** (rev 0.2): the flow never waits on a key. A teardown has no caller, and `parkAtGate` ends a caller-less instance with `noCaller` (Flow.swift ~:2651).
- `.drainStart` runs `drainBegin`'s host part: the destroy timer is cancelled and `loopEpoch` moves.
- With no tick in flight, the step then calls `flowBeginTeardown`.
- With a tick in flight, the step sets one named host field, `teardownOwedAfterTick` (it replaces `drainPhase == .waitingForTick`, and gets a census row). `.tickRecordTaken` calls `flowBeginTeardown` once `ticksInFlight` reaches 0.
- A stop caller that arrives in that window is recorded and answered at the flow's end, as `drainFinished` does today.
- The begin's step is a host input's step (`.drainStart` or `.tickRecordTaken`). It commits because its staging touched the teardown instance and no other (§3.0, rule a). On a failed land, the begin's own staging is enough to mark the step a teardown step.

The links:
1. **begin** (act): `drainAfterTicks`'s body. It drops the flows' input turns and the pending inputs, and applies the initialization gate on the destroy handlers.
   - **The port is captured here**, in the flow's value: `attachedTransport ?? sharedBoundRequester.port`. That is the #698 fix (§3.4).
   - A failure start goes to link 2 with `landDidFail`. Any other start goes to link 3.
2. **failure notice** (request; failure starts only): `port?.landDidFail(failure)`. It is a port call, so it is a request and not a link body (rule 6).
3. **destroy handlers** (one `prepare` per kind: OnDestroyWhenEmpty, then OnFinalize): the resolvers run as a request, and apply runs the handler.
   - A resolver failure follows §3.5.
4. **after finalize** (request): `AfterFinalize`, in the step scope `drainDrive` opens today.
5. **notify** (request): `onLandDestroyed` on the captured port, and on a later-bound port that differs from it (§3.4).
6. **end** (act): `drainFinished`'s body:
   - the released stand-in;
   - `.detachTransport`;
   - the stop callers' and `.drainEnded` waits' answers.

**The core's end** isn't a link. After the flow ends, the host's step ends the core, or defers that to the initialization's end, as `.drainFinished` does today. A link body doesn't end the core it runs on (P1).

**The start**: `.drainStart` begins the flow where it called `drainBegin` before. The failure teardown's task sends `.drainStart(.failure)` without its own `landDidFail`: link 2 makes that call. The owner's holds (`.landFailedTeardown`, `.drainStart`) keep their seams: `.landFailedTeardown` moves onto link 2's worker, before the call.

**The selector** is a keeper declaration, `declareDrainFlow()`, as F1's was for the join. The core differential and the NIO harness take it from the same declaration.

### 3.3 F5b and F5c

- **F5b** flips the drain flow to the live default, with F1's caller sweep: Examples, Tools, scripts, the test twins, and the drivers that wait for a drain.
- **F5c** deletes:
  - `drainDrive`, `KeeperDrainRequest`, `DrainPhase` and `drainPhase`;
  - the result inputs `.destroyHandlerResolved`, `.afterFinalizeReturned` and `.drainFinished`;
  - the drive's effects;
  - their census rows and the drive-only tests.

### 3.4 #698: notify the transport the teardown closed

This fix is internal, and it doesn't change `setTransport`'s public behavior.
- The flow captures the port at its begin, and link 5 notifies that port.
- If `setTransport` bound a different, non-stand-in transport during the drain, link 5 notifies it too, so each transport that was attached runs its destroy cleanup once.

The rejected alternative refuses `setTransport` while failing or draining. That changes a public call's answer for a case production doesn't reach.

A red-first row comes from #698's test: fail a land with A attached; hold between the close and the notify; `setTransport(B)`; release. A's writer finishes and its requested work retires, and B's cleanup runs too.

### 3.5 #593: a destroy handler's resolver failure

The body already can't throw. The open question is the resolver failure.

**The proposal** is parity with #1326: the handler runs with nil outputs and `ctx.resolverFailure` set, instead of being skipped. The reason is the same: a land that frees resources in OnFinalize shouldn't keep them because a resolver timed out.

**This is a maintainer item**, with two options:
- **(a) Run the handler with `ctx.resolverFailure` (proposed).** Parity with #1326. It reuses F4-0's `ResolverFailure` and `ctx.resolverFailure`, so it lands after F4-0, in its own commit of F5a.
  - Cost: a handler that assumed its outputs are present must now check `ctx.resolverFailure`.
- **(b) Keep skipping the handler**, as today. Nothing changes for adopters, but a resolver timeout still skips the cleanup.

Until the answer, the flow keeps (b).

## 4. Public API and maintainer items

- **Public API**:
  - `setTransport` is unchanged (§3.4);
  - #593's resolver-failure parity uses F4-0's public `ctx.resolverFailure`;
  - nothing else is public.
- **Maintainer item**: a destroy handler's resolver failure: (a) run it with `ctx.resolverFailure` (proposed), or (b) keep skipping it (§3.5).
- **#593's non-throwing-bodies box** is ticked when this plan lands, citing LandDSL.swift:803-818 and :690-697.

## 5. Pull requests

| PR | Track | Carries |
|---|---|---|
| F5-core | full (turn core) | `runsDuringDrain(.everySeam)` and the teardown declaration (§3.0), with rows (a)–(d) on a test machine |
| F5-0 | full (keeper concurrency) | The `landFailure` mail; `LandFailureMailbox` deleted |
| F5a | full (keeper flow) | The drain flow behind `declareDrainFlow()`; #698's fix and row; #593 parity if decided |
| F5b | full | The flip and its caller sweep |
| F5c | light | Deleting the drive drain |

F5-0 is independent of #1347 and F5-core. F5a needs #1347 and F5-core merged.

## 6. Tests

Mac-mini-3's teardown trace (at eedc7bd8) names the rows that pin today's teardown.

**F5-core**, on `FlowProbeMachine`:
- half 1: a `.everySeam` flow commits its next link after a request result during the drain, and a begin-only flow exits there with `onDrain` (P1a);
- half 2's rows (a)–(d) (§3.0).

**Rows that flip, or stay**:
- `KeeperFlowFrameTests.swift:468`, "a flow result during a failed teardown takes the failed-land exit":
  - it **stays** for ordinary flows;
  - it gets a twin that **flips** for the teardown flow, whose result commits.
- `InitializeTwoStageTests.swift:711`, "a throwing resolver skips its handler": that is d593's option (b). It **flips** only if the maintainer picks (a) (§3.5).

**Guard rows added before the drain moves** (F5a's first commit):
- A reevaluation keeper runs no destroy handlers (#826, `mode != .live`, LandKeeper.swift:6735-6736). No test pins this today.

**Per-start rows the flow must keep**:
- An initialization failure, or an OnInitialize that never applied, skips the destroy handlers (#104, #946): `InitAndDrainSegmentTests.swift:387` (T2b) and `:488` (T12).
- A land failure still runs them: `LandFailureTests.swift:174`.

**Order rows that stay green on both paths**:
- `InitAndDrainSegmentTests` T5–T8b;
- `DrainTurnTests.swift:328`, `:435` and `:481`;
- `LandDSLTests.swift:708` and `:743`;
- `KeeperCoreDifferentialTests.swift:2833`, `:2853`, `:3206`, `:3225`, `:4024` and `:5854`.

**F5-0**:
- a failure posted from another thread while `applyInputs` runs stops the step's later inputs (`ClosedGatePendingFailureTests`' rows, through the mail);
- a failure posted between steps is handled before the next step (a `HoldPoints` hold at the post);
- a second failure is ignored;
- first: the take's shape (§3.1): a `takeFailure` built from `&turn` inside a step body takes a failure posted from another thread mid-body (else the fallback);
- #999: a tick land with the init deadline off, whose OnInitialize resolver never returns, fails during the initialization; the join waiting for it is answered and the land fails (red on main: the failure waits for a tick that never starts);
- a reader that only refuses (a join at its drain) takes a failure posted mid-step, and the step's end backstop fails the land before the step's outputs go out;
- a failure posted mid-step and a re-entry refused in the same step: the land fails on the posted failure (the first cause);
- a nested query refused during a core step fails the land once and leaves no mail (§3.1 (c));
- on `FlowProbeMachine`: a failure posted from another thread after part 1 is taken by the final check and settles the step (the core gap);
- after #1352 merges (a follow-up row in F5-0's PR, which branches from main): a failure mail while the teardown runs; the teardown finishes and the core ends once (§3.1, the core's end on a mail).

**Dropped from F5-0**: "a replay of a run with a mid-step take reproduces it". It is unreachable: no keeper code records the core's mail (no `onMailTaken` or `mailReplay` outside `SwiftStateTurns`, read at f282e8b3), and the keeper's record keeps the failure in the tick frame (§3.1, the record). The core's own mail-replay rows cover the take's record. Review decides.

**F5a**:
- every drain row runs on both paths: DrainTurnTests, InitAndDrainSegmentTests, ShutdownTurnTests, GracefulShutdownTests, the EmptyRoomTimer suites, LandFailureTests, and KeeperCoreDifferentialTests' drain cells;
- #698's row;
- host side: a drain while a tick is in flight sets `teardownOwedAfterTick` and begins the flow at that tick's record;
- end to end on a failed land: tick in flight → the land fails → the tick record is taken → the teardown begins and reaches the destroy handlers;
- a stop that arrives while the begin is owed is answered after the destroy handlers;
- a failure start calls `landDidFail` once, before the destroy handlers.

Each flow's lost-wait check stays on.

## Probes

Run at 58cbe1c3 with Swift 6.4.2 (macOS). Their test code was appended to the suite files for the run and then removed.

- **P1** (`Notes/plans/probes/2026-12-12-f5-drain-onto-the-flow/P1-teardown-seams.swift`, `.out` next to it), on `FlowProbeMachine`:
  - **P1a** (half 1): a `refusesDuringDrain: false` flow with one request link, begun on a draining land. Its request result exits it: `committed=[] exits=["f1 drain"]`. **Verified**: the begin-only declaration doesn't carry the flow past a later seam.
  - **P1b** (half 2's premise): the land fails while the request runs, then the result steps.
    - Output: `committed=[7] exits=[] landFailure=Optional("land failed") settlements=1 records=[f1: "awaitingEnd=true link=0"]`.
    - **Verified**: the step settles and the instance waits for the land's end, so a teardown flow can't go past its first request on a failed land.
    - **Correction to rev 0's first reading:** the link's apply ran, and a frameless host keeps its model write. The probe's first version expected nothing committed and was red on exactly that. §3.0 states what the settlement drops.
- **P2** (`Notes/plans/probes/2026-12-12-f5-drain-onto-the-flow/P2-cross-thread-take.swift`, `.out` next to it): a step blocks on a semaphore that a Foundation `Thread` signals after posting. The step's `takeMail()` returns the post, and the step's output doesn't go out (`failed == .transportFailed`, `synced == 0`). **Verified**, with the order forced and no timing loop.
Rev 0.3 (F5-0's take shape):
Probes: none — the reader census is read at f282e8b3 (sites listed in §3.1; mac-mini-3's census at cc5bda14 adds `flowFinalCheck` and the two in-step writers); P2 already verifies a cross-thread post seen by a step's `takeMail()`. Fold-in after Review's GO (6306827445): the three claims rev 0.3 left as assumptions are settled by reading. (1) `takeFailure` from `&turn` inside a step body: today's step bodies already capture `&turn` in nested closures (KeeperMachine.swift :1129, :2485-2486, :2524, :2809), and it stays F5-0's first red-first row, with a named fallback. (2) #999's cancel: `failLand` cancels the resolver run on any land (LandKeeper.swift :5415). (3) `noteHostFailure`'s callers hold the turn (Flow.swift :2041, :2111, :2408), with the mail-step exception named.

Rev 0.2.1 (F5-0's note on the core's end on a mail):
Probes: none — wording only. The precondition it names is F5-core's (`flowEndAll` with a live teardown, red in #1352), and the row is F5-0's red-first case.

Rev 0.2:
Probes: none — the facts it rests on are read (`parkAtGate` needs a caller, Flow.swift ~:2651), and F5-core's own rows (FlowEngineRuleTests' teardown rows, FlowHostFrameTests' framed teardown row) are red first in the PR that carries this revision.

Rev 0.1 fold-in:
Probes: none — wording only. The two rows it adds, a failure during an ordinary drain and a teardown step not counted as settled, are F5-core's and F5a's red-first rows. The lines it cites (`startFailureTeardownIfNeeded` returns on `drainRequested`; `withFlowFrame` appends outputs only when the step didn't settle) were read at 2361ec60.

- **Read, not probed**:
  - the half-2 premise's port calls and destroy-handler gate (§3.0; mac-mini-3's teardown trace at eedc7bd8 agrees);
  - #698's two reads (§1).
