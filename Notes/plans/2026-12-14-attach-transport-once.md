# Attach a keeper's transport once (`attachTransport`), and delete the port-identity rule

Rev 0.1, plan only, DRAFT (rev 0 NOT GO, Review on 1584cf5d: §R0.1). Base: main at 7fd4aa16. Closes the `lkt-anyobject` question and #698's open rebind rule. Inputs: the maintainer's decision of 2026-12-14 (§1), the attach census (P1), and a read of the drain flow's notify link, `setTransportBody` and the failure teardown at 7fd4aa16.

## 1. The decision (maintainer, 2026-12-14)

A live keeper's transport is attached **exactly once**. There is no `AnyObject` identity comparison between ports.

- `LandKeeper.setTransport(_:)` becomes `attachTransport(_:)`.
- A second attach is refused like the keeper's other refused entries. So is an attach after the keeper failed or began to drain.
- The old name stays for one release. It is deprecated and forwards to the new entries.
- The port-identity comparison (`drainFlowIsAnotherPort`, KeeperDrainFlow:297) and its value-port special cases are deleted.
- #698's T8 (`attachDuringOnLandDestroyed`, InitAndDrainSegmentTests:805) flips to the refusal.
- The reevaluation keeper's `setTransport(nil)` detach is kept, under its own name, `detachTransport()` (§3.3).

**Precedent.** Attach-once is the usual contract for a pipeline stage's upstream:
- Combine's `Subscriber.receive(subscription:)` is called once; a subscriber that is handed a second subscription cancels it.
- SwiftNIO's `ChannelHandler.handlerAdded(context:)` runs once per pipeline insertion; a handler isn't moved between pipelines, and a new pipeline gets a new handler instance.

The keeper is the same: one adapter for its life, a new keeper for a new adapter.

**Scope of "no AnyObject" (Main, relaying the maintainer).** The decision is about the protocol: `LandKeeperTransport` doesn't require `AnyObject`. An internal `===` isn't forbidden by it. This plan still removes every port-identity comparison, because attach-once makes a cleaner rule possible (§3.4): the attach hands the port a token, and the keeper checks tokens, not port identities.

## 2. Today

**Who attaches (P1).**
- Sources:
  - `LandManager` attaches once per keeper it creates (LandManager:712);
  - two benchmark runners attach once each (TransportAdapterConcurrentStabilityBenchmarkRunner:150, TransportAdapterSyncBenchmarkRunner:254);
  - the reevaluation keeper detaches (`setTransport(nil)`, LandKeeper+ReplayLegacy:1034).
- Examples: EncodingBenchmark has 8 sites, each a fresh keeper attached once.
- Tests: 221 lines. Almost all are one attach to a fresh keeper.

**What a second attach does today.** It runs `setTransportBody` again (KeeperMachine:2380–2433):
- If the land has failed, the new port's gate is closed (KM:2412–2418), through `drainFlowIsAnotherPort`.
- If the land is draining, the drain flow's notify link tells the captured port and, through the same comparison, a later one (`drainFlowNotifyPayload`, KeeperDrainFlow:288–292; `ports.later`, :126).
- Otherwise it rebinds: `syncBinding.rebind()`, `cancelsWriterDrains`, the bound requester cleared, and the entry-notice sink moved (KM:2426–2431).

`failureClosedPort` (KeeperTurnSide:198) exists so that a port bound between a failure and its teardown (#1425: "an attach whose prologue failed the land") doesn't take the failed port's notices (KM:3201–3217).

## 3. The design

### 3.1 The entries

```swift
public enum TransportAttachRefusal: Error, Sendable, Equatable {
    /// The keeper already has its transport (attached here, or at init).
    case alreadyAttached
    /// The land failed, began to drain, or was destroyed.
    case landEnded
}

@discardableResult
public func attachTransport(_ transport: any LandKeeperTransport) async -> Result<Void, TransportAttachRefusal>

public func detachTransport() async

@available(*, deprecated, renamed: "attachTransport(_:)")
public func setTransport(_ transport: (any LandKeeperTransport)?)  // nil → detachTransport(), a port → attachTransport(_:)
```

- A non-nil `transport:` at init counts as the attach.
- The first attach after a detach is refused (`.alreadyAttached`): "once" counts the first attach, not the current binding.
- `nil` is no longer an attach argument; a detach has its own entry.
- **`attachTransport` is `async`** (Review should 1). It awaits the `.attachTransport` input's step and returns that step's answer: on the core path the input may queue behind a running batch, so a synchronous entry couldn't return the decision. `detachTransport` is `async` for the same reason, and answers nothing.

### 3.2 The refusal's form

The refusal has the same shape as the keeper's other refused entries (`LandStateReadRefusal`, a join refused on a draining land):
- It changes nothing. The port isn't asked anything (no witness call, no gate close) and isn't bound.
- The entry answers it: `.failure(.alreadyAttached)` or `.failure(.landEnded)`.
- It is counted on the keeper (`transportAttachesRefused`, package, for the rows), and logged at warning level with the land ID and the reason.

Three things stay as they are:
- **The witness check.** A port that doesn't run its sync phase in turn for this keeper (`runsSyncPhaseInTurn(of:)` false) still stops the process (#546 L2d). That is a wiring error, not a refused entry. The order: the attach-once and ended checks first (no call into a port that will be refused), then the witness.
- **Re-entry.** An `async` entry can't be called synchronously from a port callback inside a step, so `attachTransport` itself has no re-entry path: a callback that wants it must start a Task, which runs after the step. The deprecated `setTransport`, which stays synchronous on the actor, keeps today's re-entry path: called from inside a step, it is refused, changes nothing, and the land ends with `.keeperReentry`. It returns nothing, as today. Row R6b.
- **The reevaluation keeper.** A non-nil attach on a reevaluation keeper stops the process, as today (K2-3, decision A).

On the core path the check runs in the `.attachTransport` input's step, after its prologue. So an attach whose prologue fails the land (#1425) is refused with `.landEnded`, and that port is never bound.

### 3.3 Detach

**Choice (reversible, Code-1, stated for Review):** keep the detach as `detachTransport()`.
- It serves the reevaluation keeper (ReplayLegacy:1034) and 6 test rows.
- On the core it is its own input, `.detachTransport`. The input `.setTransport(port?, owner:)` splits into `.attachTransport(port, owner:)` and `.detachTransport`.
- A detach on an ended land (failed, draining or destroyed) is a no-op. So after a failure the attached port is the port `failLand` closed until the teardown captures it (§4, D3).
- A detach retires the attachment's token (§3.4): a request the port makes after it is refused.

### 3.4 The attachment token, and no bound requester (Review's must; option (b))

Today a keeper never attached accepts sync requests from an adapter built for it, and binds the first one as its **bound requester** (`bindSyncRequester`, LK:5732–5745, #546 L2d). Every later request is then matched to the attached port or the requester by identity:

| | Site | Compares |
|---|---|---|
| I1 | `isSyncPort` (LK:5723–5729) | the request's port against `attachedTransport` or `sharedBoundRequester.object` (`ObjectIdentifier`) |
| I2 | `bindSyncRequester` (LK:5732–5745) | the same, then binds the requester (`sharedBoundRequester.object = port as AnyObject`) |
| I3 | `acceptsCoreFollowUp` (KM:2334–2340) | a follow-up's port against `attachedTransport` |
| I4 | the pending `.afterTurn` slot (KM:1885–1886) | the slot's port against the request's port |
| I5 | `attachedGateMatches` (KeeperTurnSide:333–343) | the gate's copy against `attachedTransport` (`===`, value-port special case) |
| I6 | the re-entry gate check (KM:2416, KeeperModel:445, LK:5518) | a port against the gate the re-entry sentinel closed (`===`) |

**The rule:** (b): an unattached keeper refuses sync requests, and a request carries its attachment's token, not its port.
1. The attach step issues the binding's generation (`syncBinding.rebind()`, kept) and hands it to the port as a `KeeperAttachment`. The port gets it through a new requirement, `func keeperAttached(_ attachment: KeeperAttachment)`. Its default is a no-op, so a port that never makes sync requests (every test sink) needs no change. This is Combine's `receive(subscription:)`: the subscriber gets its token from the attach, and presents it with each request.
2. `syncTurnNow`, `syncTurnTicket`, `settleTurnErased` and the follow-ups take `attachment:` instead of `via port:`. The keeper runs the phase on `attachedTransport`, its one port, and accepts the request when the attachment's generation is current (`syncBinding.isCurrent`). A request with no attachment, or a retired one, gets the refusal each entry gives today for "not this keeper's port" (`.skipped`, `nil`, `.refused(.notCurrent)`).
3. The adapter's six request sites (TA:4594, 4686, 4691, 4696, 8055, 8212) pass `attachment`, which it stored in `keeperAttached`.

**Why (b), not (a).** Under (a) a requester's first sync request would be its one attach. The keeper would still need to recognise that requester on every later request, either by identity (I1–I4 stay) or by handing it a token, which is (b) with a second way to attach. Under (b) there is one way in: production already attaches before any request (LandManager:712; the benchmark runners), and so does every row that doesn't test the requester itself.

**Each site's fate:**
- **I1, I2:** delete, with `sharedBoundRequester`, `KeeperBoundRequester` (KeeperTurnSide:459), its readers (LK:633, LK:2756–2757, LK:5511, LK:6970, KDF:168, KDF:290, KM:2428, KM:3201, KeeperOwner:55, KeeperSideStore:45/57) and `hasHeldTransport` (KeeperModel:205, LK:927, LK:1752, LK:2760, KM:2427, LK:5726, :5737). With no requester, `hasHeldTransport`'s one job, keeping a requester from binding after a detach, has no case.
- **I3:** `followUp.attachment` current.
- **I4:** the slot stores the attachment's generation; matched by equality.
- **I5:** the gate copy and `attachedTransport` are written in the attach step only; the assertion compares the attachment's generation stored with each.
- **I6:** a flag on the side, `reentryClosedAttachedGate`, set where the sentinel closes the attached port's gate. With one port, "is this the gate the sentinel closed" is "did the sentinel close the attached gate".
- **`cancelsWriterDrains` (KM:2426):** delete. It abandoned retries armed under a bound requester when the attach replaced it. With no requester, no retry exists before the attach.

**What stays (not port identity):**
- `syncBinding` and its generation: the attachment's token.
- The entry-notice sink match (KeeperEntryNotices:170, `current === sink`): a sink registration's compare-and-clear, not a port.
- `destroyTicket ===` (KM:833, LK:3046): a ticket object.
- The flow cancellation's `===` (LiveLandTurns+FlowAccess:51): a run object.
- The per-request witness (`syncWitness`, `runsSyncPhaseInTurn(of:)`): a question to the port, not an identity. It stays as it is; removing it is a separate simplification.

### 3.5 LandManager and a refused attach (Review should 2)

LandManager:712 attaches a keeper it just built, so `.alreadyAttached` can't happen there: an `assertionFailure`, then the same path as `.landEnded`. `.landEnded` happens when the land failed during its build: its initialization failed, or a failure was posted in the `.wiring` hold's window.

On `.landEnded`, LandManager does what Combine's subscriber does with a subscription it refuses: it cancels its side.
- It doesn't set the transport's delegate to the adapter (LandManager:715).
- It drops its references to the adapter (and `lastBuiltAdapterForTesting` stays the record), so the adapter, which never received an attachment, is released.
- It returns the container as built. The keeper's teardown, already started by the failure, removes the land through `onLandDestroyed`, as for any failed land. A join that reaches it meanwhile gets the ended land's refusal.

Row R8.

## 4. Deleted paths, each with its proof

Each path below is reached only by an attach that §3 now refuses. A path that also serves the first attach, a detach or the bound requester stays, and says why.

| | Path | Reached today by | Under attach-once | Fate |
|---|---|---|---|---|
| D1 | `drainFlowIsAnotherPort` (KDF:297) and the notify payload's `later` (KDF:288–292, `ports.later` :126) | a port attached after the drain's begin captured `teardownPort` (KDF:168), or after the failure start captured it (KM:3216) | The attach after a drain begins or a failure is refused (`.landEnded`). With no bound requester (§3.4), nothing else binds a port. All three of today's requester binders are drain-gated anyway: the ticket query (`acceptsSyncTurnState`, KM:1855, :2436), the follow-up (`requestJoinSyncTurnBody`'s and `acceptsCoreFollowUp`'s guards, KM:2329, :2335), and the settle (`debugDrainClosed(failure:draining:)`, LK:7649, read for rev 0.1). So at notify time the current port is the captured one, or nil. | delete; notify tells `teardownPort` only |
| D2 | The gate close for a port bound after a failure (KM:2412–2418) | an attach to a failed land | refused before the port is asked anything | delete |
| D3 | `failureClosedPort` (KeeperTurnSide:198; set LK:5514; read KM:2415, KM:3201; cleared KM:1682, KM:3217, KDF:135) | #1425: a step binding another port between the failure and the teardown's capture | No attach after the failure, and a detach on an ended land is a no-op (§3.3). So at the capture, `attachedTransport` is the port `failLand` closed. | delete; KM:3201 reads `attachedTransport`. Review: if the detach stays effective on an ended land, D3 stays. |
| D4 | The value-port special cases in D1 (`type(of:) is AnyClass`) | struct ports in tests | D1 is gone | delete with D1 |
| D5 | `bindKeeperOnce` (TransportTestHelpers:12), an `AnyObject` comparison; 2 callers | tests that may attach twice | Each caller attaches once. | delete; callers call `attachTransport` |

**Stays:**
- **`syncBinding.rebind()` in the attach step (KM:2429):** it issues the attachment's token (§3.4).
- **The entry-notice sink move (KM:2431):** the one attach installs the adapter's sink.
- **The legacy twin's `noteTransportBound` (LK:2759):** reachable only with a non-nil transport on a reevaluation keeper, which the precondition stops (LK:257), and at init. It stays for init, without the requester clear and `hasHeldTransport` (§3.4). Its call in `setTransport` (LK:266) becomes dead and goes with the reevaluation keeper's non-nil branch, which becomes `attachTransport`'s precondition.

The bound requester's paths (`rebind` for a requester, `cancelsWriterDrains`, `hasHeldTransport`, `sharedBoundRequester`) are deleted in §3.4.

## 5. The rows

### 5.1 Each refused site's fate (P1, plus a read of the fixtures)

**Rebind rows** (a second adapter, or the same one, attached to one keeper):

| Row | Site | Fate |
|---|---|---|
| `ticketIsStaleAcrossARebind` | TransportAdapterRequestedSyncTurnTests:131 | becomes the refusal: B's attach `.failure(.alreadyAttached)`, A's ticket stays current |
| `repairArmedBeforeARebindRunsNoPhase` | :147 | becomes the refusal: the attach is refused, and the armed repair runs its phase through A |
| `rebindAbandonsTheOlderBindingsRetry` | :171 | delete: with no bound requester (§3.4), no retry exists before the one attach |
| `registrationFollowsKeeperBindingAcrossARebind` | AdapterLateRegistrationTests:459 | becomes the refusal: registration stays with the first binding |
| `readBeforeARebindRefuses` | :485 | delete: a read across a rebind has no case left; R1 covers the refused attach |
| `shutdownClearSurvivesARebind` | :545 | delete: shutdown then attach is R2 |
| `sharedJoinBindingKeepsTheDrainRetry(rebind: true)` | TransportAdapterSyncBackPressureTests:305 | the `true` arm asserts the refusal and that the retry stays armed |
| `rebindDoesNotEscapeTheNote` | TransportAdapterJoinFlipTests:1372 | becomes the refusal: adapter2's attach is refused, it sends nothing, the note stays on the keeper |
| `unencodableFirstSyncEndsTheLand` | TransportAdapterJoinHeldEventsTests:636 | drop the extra attach (its fixture attached at :264) |
| `foldEndsWithAPortlessTickTurn` | InTurnSyncFoldReportTests:479/:482 | rewritten: the keeper starts with no transport, runs its portless tick turn, then attaches once (no detach) |
| `entriesForwardOutsideAStep` | KeeperCoreDifferentialTests:5537/:5560 (and :5506's entry table) | renamed: attach, then `detachTransport()`; the table's `.setTransport` entry splits into `.attachTransport` and `.detachTransport` |

**After a drain or failure** (#698's family):

| Row | Site | Fate |
|---|---|---|
| T8 `attachDuringOnLandDestroyed` | InitAndDrainSegmentTests:805 | flips to the refusal: `.failure(.landEnded)`, the late port hears nothing (maintainer) |
| `transportAttachedDuringAPortlessDrainHears` | :1068 | flips to the refusal, as T8 |
| `transportReboundDuringTheTeardownBothHear` | :1088 | delete: D1's subject; R2 covers the refused attach, and T8's twin checks the first port hears once |
| `transportReboundBeforeTheFailureTeardownBegins` | :1115 | delete: D3's subject; R3 covers it |
| `checkReplacement`, `attach` | PrologueR3RowsTests:56, :94 | the replacement after the prologue's failure becomes R3: refused, the first port's gate closed once, the second port never asked |
| `postAndAttach` | PrologueFailedStepTests:228 | the attach whose prologue fails the land is refused with `.landEnded`; the row asserts the refusal and no witness call |
| `forceShutdownReleasesTheCycle` | KeeperCorePathTests:778 | the attach moves before `forceShutdown` (the row's subject is the release, not the late attach) |
| `abandonmentAnswersTheParkedTestWait` | :1676 | the attach moves before the end, as above |
| `abandonedRetryAnswersTheSyncWorkWait` | KeeperCoreDifferentialTests:5238 | the attach moves before the end, as above |
| `afterDestructionIsExempt` | TransportRefusalTests:150 | becomes "after the destruction, an attach is refused (`.landEnded`) and the placeholder stays": an exit test that exits normally |

**A keeper never attached that syncs** (the bound requester, §3.4):

| Row | Site | Fate |
|---|---|---|
| `firstRequesterBindsAnUnattachedKeeper` | TransportAdapterRequestedSyncTurnTests:108 | becomes R9: an unattached keeper refuses the request; after the attach, only the attachment's holder is accepted |
| `failureReachesTheBoundRequester` | :278 | the fixture attaches; the row keeps its subject (the failure closes the attached adapter's output; later requests retire) |
| "A keeper never attached settles through the adapter it syncs with" | TransportAdapterDebugFreezeTests:993 | becomes R9's settle arm: refused before the attach |
| "A registration on an adapter the keeper isn't attached to still sees the keeper's retirement" | AdapterLateRegistrationTests:374 | the fixture attaches; the row's subject, the retirement, stays |
| "The first requester's bind installs its sink, and an older adapter's held read refuses" | :558 | rewritten: the one attach installs the sink; a second adapter (never attached, no attachment) is refused |
| Adapters that sync with no attach | TransportAdapterTargetedEventOnceTests, TransportAdapterSkipConvergenceTests, TransportAdapterTurnCoreTests, TransportAdapterSyncPhaseTimingTests, SyncLagCloseDecidedLogTests (their `syncNow` calls); RecordHeaderPayloadEncodingTests, TransportProfilerSyncCountersTests, TransportSessionCloseTests; KeeperStepBench's AdapterStepDriver | each fixture adds its one attach (mechanical, commit 1); P1's file list, read for rev 0.1, names them |
| ModelHoldsLintTests | the lint's `boundSyncRequester` entry | removed with the field |

That is 21 refused rows in 12 files, 5 bound-requester rows in 3 files, 9 fixtures that add their attach, plus `bindKeeperOnce`'s 2 callers.

### 5.2 New rows

- **R1, second attach:** attach A, then attach B. `.failure(.alreadyAttached)`. B is never asked (`runsSyncPhaseInTurn` count 0), A still syncs, the refusal counter is 1. Also the same adapter twice, and attach-detach-attach.
- **R2, attach on a draining land:** the keeper never attached, `forceShutdown`, then an attach. `.failure(.landEnded)`, the port is never asked, and `onLandDestroyed` reaches no one. Second arm: an adapter's requested sync follow-up fires after the drain begins; it binds no requester, and the notify link tells only the captured port. If that arm shows a bind, D1 keeps a captured-or-requester rule, still without an identity comparison.
- **R3, attach after a failure:** attach A, fail the land, attach B. `.failure(.landEnded)`. A's gate is closed once, A hears the end notice once, and B is never asked. Run once with the failure posted so that it lands in the attach's own prologue (#1425's window).
- **R4, init counts:** `transport:` at init, then an attach. `.failure(.alreadyAttached)`.
- **R5, the attachment reaches the port:** after the attach, the adapter holds a `KeeperAttachment` whose generation is current; after `detachTransport()` it isn't, and the adapter's next `syncNow` is `.skipped` with no phase.
- **R6, the forwarder:** `setTransport(port)` attaches, `setTransport(nil)` detaches, and a second `setTransport(port)` is refused. The deprecated entry's one in-repo caller.
- **R6b, the forwarder's re-entry:** `setTransport` called from a port callback inside a step is refused, the port is not bound, and the land ends with `.keeperReentry`.
- **R7, detach on an ended land:** attach A, fail the land, `detachTransport()`. The teardown still tells A (D3's premise).
- **R8, LandManager's refused attach:** a hold at `.wiring`; the land fails in the hold (a failure posted to the keeper); release. The attach answers `.landEnded`, the transport's delegate isn't the adapter, the adapter is released (a weak reference goes nil, `pollUntil`), the land is removed by its teardown, and a join meanwhile gets the ended land's refusal.
- **R9, an unattached keeper refuses sync requests:** an adapter built for a keeper never attached calls `syncNow`, `syncTurnTicket` and a settle: `.skipped`, `nil` and `.refused(.notCurrent)`, with no phase and no witness call. After the attach, the attached adapter's requests run, and a second adapter of the same keeper (no attachment) is still refused.

The reentry row (an attach from a port call inside a step ends the land with `.keeperReentry`) and the witness rows (TransportRefusalTests) keep passing unchanged.

### 5.3 Mutants

- **MA1:** the attach-once check removed, so a second attach is accepted. R1, R4, R6 and the rebind rows of §5.1 go red.
- **MA2:** the ended check removed. R2, R3, T8 and :1068 go red.
- **MA3:** the ended check placed before the prologue, reading the failure before the step. R3's #1425 arm goes red.
- **MA4:** the forwarder sends `nil` to `attachTransport` (as a no-op), not to the detach. R6 goes red.
- **MA5:** a detach on an ended land clears the port. R7 goes red, which shows D3's deletion needs §3.3.
- **MA6:** the witness checked before the refusal. R1 goes red (B asked once).
- **MA7:** a request with no attachment accepted when the keeper has a port (today's bound-requester fallback). R9's second-adapter arm goes red.
- **MA8:** the detach keeps the attachment current. R5 goes red.
- **MA9:** LandManager sets the delegate on `.landEnded`. R8 goes red.

## 6. Pull requests

One pull request on the full track (keeper public API), in two commits:

1. **The mechanical rename plus the forwarder.** `attachTransport` and `detachTransport` are added, and `setTransport` is deprecated and forwards. All 221 test lines, 10 Examples lines and the 4 Sources callers are migrated, and the 9 fixtures that sync without an attach add one. The core input splits. No behaviour change: the attach still rebinds, and the bound requester still works, in this commit. Its gate is the touched suites green, plus a build with no deprecation warning outside R6.
2. **The refusal, the attachment and the deletions.** §3.1–3.5, D1–D5, I1–I6, §5.1's fates, R1–R9, and the mutants in the body.

A solutions entry goes with commit 2: "a stage's upstream is attached once; identity comparison between replaceable ports is the symptom".

## Probes

- **P1, attach census at 7fd4aa16:** `Notes/plans/probes/attach-transport-once/P1-census.md`, output in `Notes/plans/probes/attach-transport-once/P1-census.out`.
- The §4 proofs are reads of the cited lines at 7fd4aa16. The rows R2, R3 and R7 check them in the PR, and MA2, MA3 and MA5 check the rows.
- Probes: none — rev 0.1 is reads at 7fd4aa16, cited inline: the identity sites I1–I6, the settle's drain gate (LK:7649), the adapter's request sites (TA:4594–8212), LandManager:700–720, the unattached fixtures' `@Test` names.

## R0.1 Review on rev 0 (1584cf5d): NOT GO

- **must, the bound requester's identity comparisons:** §3.4, option (b) with an attachment token; I1–I6 each with a fate; why not (a).
- **should 1:** `attachTransport` is `async`; the re-entry path stays only on the synchronous forwarder (§3.2, R6b).
- **should 2:** LandManager on `.landEnded` (§3.5, R8, MA9).
- **should 3:** the settle binder read: drain-gated at LK:7649 (§4 D1). With §3.4 no binder is left. MA7 checks the request rule rather than a drain gate.
