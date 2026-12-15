# Attach a keeper's transport once (`attachTransport`), and delete the port-identity rule

Rev 0.3, plan only, DRAFT (rev 0.2 NOT GO, Review on 9d9787aa: §R0.3; rev 0.1 NOT GO, Review on e41be15b: §R0.2; rev 0 NOT GO on 1584cf5d: §R0.1). Base: main at 7fd4aa16. Closes the `lkt-anyobject` question and #698's open rebind rule. Inputs: the maintainer's decision of 2026-12-14 (§1), the attach census (P1), and a read of the drain flow's notify link, `setTransportBody` and the failure teardown at 7fd4aa16.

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

Two identity checks stay, because neither compares ports:
- the witness, `isAttached(to:)` → `keeper === self.keeper` (TA:169–171), a keeper identity;
- Transport.swift:172's delegate check, which belongs to the transport, not the keeper (out of scope).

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

@available(*, deprecated, message: "Use attachTransport(_:) to attach and detachTransport() to detach; a keeper's transport is attached once")
public func setTransport(_ transport: (any LandKeeperTransport)?)  // nil → .detachTransport, a port → .attachTransport, both sent without a reply
```

- **The forwarder** (rev 0.2, Review nit): `message:`, not `renamed:`. A `renamed:` fix-it would turn a synchronous call with an optional argument into an `async` call with a non-optional one, which is wrong for `setTransport(nil)`. The forwarder stays synchronous and sends `.attachTransport` / `.detachTransport` without a reply (`sendNoted`, as today's `LiveLandTurns.setTransport`), not through the async entries, so it answers nothing. That is why R6b's re-entry path stays. Its in-repo callers: R6, and KeeperTurnSkeletonTests:406, which calls it synchronously from inside a port callback (a re-entry row, kept on the forwarder: it is R6b's existing twin).
- **What "attached" is** (rev 0.2, Review should). The init's transport is stored when the side is built (KeeperTurnSide:328), before any step; `bindOwned` then attaches it through an internal `.setTransport` step (LiveLandTurns:366–383), the first input after `.startLand`. So "attached" can't be `attachedTransport != nil`: that check would refuse the keeper's own init attach. It is a bit the attach step sets: today's `hasHeldTransport`, kept and renamed `transportAttachConsumed`. Only the attach step sets it, the init's internal step included (LK:927's direct set at init moves into the step), and a detach doesn't clear it. The init's step runs before any later attach input (both go through the core's FIFO), so it finds the bit clear; every later attach finds it set.
  - **`bindOwned` in the new entries** (rev 0.3, Review should a): today only `forwardSync` calls `bindOwned()` (KeeperOwner:789–795). `attachTransport` and `detachTransport` call `bindOwned()` before they submit, as the forwarder does through `forwardSync`; otherwise the init's internal step could queue behind a later attach. MA15 drops the call: R4 goes red.
  - **The core twin** (rev 0.3, Review should b): the twin sets the bit as a write, `twinModel.hasHeldTransport = twinTransport != nil` (LK:1752), and stores its port and witness directly, with no step (LK:1753–1771). Its rule: a twin built with a transport has `transportAttachConsumed` set and issues its attachment at build (`syncBinding.rebind()` on the twin's model, no `keeperAttached` call, as the twin calls no port but the witness at build today); a twin built without one has the bit clear, and its first attach goes through the twin's `.attachTransport` step like the keeper's.
  - **The early init reads stay** (rev 0.3, Review should c): `transportRecordsFolds` at LK:928 and the witness check at LK:1103 read the stored port before its step. Both stay unchanged: LK:1103 stops the process before OnInitialize can run (#546 L2d), and LK:928 seeds the fold flag the init's step then re-reads. Neither sets the bit or issues an attachment; the step's values win.
- A non-nil `transport:` at init counts as the attach.
- The first attach after a detach is refused (`.alreadyAttached`): "once" counts the first attach, not the current binding.
- `nil` is no longer an attach argument; a detach has its own entry.
- **`attachTransport` is `async`** (Review should 1). It awaits the `.attachTransport` input's step and returns that step's answer: on the core path the input may queue behind a running batch, so a synchronous entry couldn't return the decision. `detachTransport` is `async` for the same reason, and answers nothing.

### 3.2 The refusal's form

The refusal has the same shape as the keeper's other refused entries (`LandStateReadRefusal`, a join refused on a draining land):
- It changes nothing. The port isn't asked anything (no witness call, no gate close) and isn't bound.
- The entry answers it: `.failure(.alreadyAttached)` or `.failure(.landEnded)`.
- It is counted on the keeper (`transportAttachesRefused`, package, for the rows), and logged at warning level with the land ID and the reason.

**The check order** (rev 0.2, Review should), in the `.attachTransport` input's step:
1. the step's prologue;
2. ended (failed, draining or destroyed) → `.landEnded`;
3. `transportAttachConsumed` set → `.alreadyAttached`;
4. the witness and its check (a trap on a live keeper), then the fold flag, each through `callOut`, as today;
5. the attachment: `syncBinding.rebind()` issues the generation, and `keeperAttached(_:)` hands it to the port through `callOut` (§3.4);
6. the commit: `attachedTransport`, `attachedSyncsInTurn`, the fold flag, `transportAttachConsumed`, the entry-notice sink.

Ended comes before already-attached: T8's keeper is attached at init (InitAndDrainSegmentTests:797–798) and R3 attaches A before the failure, and both expect `.landEnded`. MA10 swaps the two checks.

A refused `callOut` in steps 4 or 5 (the port re-enters the keeper) ends the land with `.keeperReentry` in that step, as today's witness refusal does (KM:2389–2391). The step stops there: the port isn't committed, and the generation step 5 issued is inert, because every request on a failed land is refused by `acceptsSyncTurn`'s first guard (live, not failed, not draining). `attachTransport` answers `.landEnded`. For the init's step the port stays what the side was built with, and `failLand` closes it, as for any port a failure finds.

Three things stay as they are:
- **The witness check.** A port that doesn't run its sync phase in turn for this keeper (`runsSyncPhaseInTurn(of:)` false) still stops the process (#546 L2d). That is a wiring error, not a refused entry. It runs after the ended and attach-once checks (no call into a port that will be refused), in the order above.
- **Re-entry.** An `async` entry can't be called synchronously from a port callback inside a step, so `attachTransport` itself has no re-entry path: a callback that wants it must start a Task, which runs after the step. The deprecated `setTransport`, which stays synchronous on the actor, keeps today's re-entry path: called from inside a step, it is refused, changes nothing, and the land ends with `.keeperReentry`. It returns nothing, as today. Row R6b.
- **The reevaluation keeper.** A non-nil attach on a reevaluation keeper stops the process, as today (K2-3, decision A).

On the core path the check runs in the `.attachTransport` input's step, after its prologue. So an attach whose prologue fails the land (#1425) is refused with `.landEnded`, and that port is never bound.

### 3.3 Detach

**Choice (reversible, Code-1, stated for Review):** keep the detach as `detachTransport()`.
- It serves the reevaluation keeper (ReplayLegacy:1034) and 6 test rows.
- On the core it is its own input, `.detachTransport`. The input `.setTransport(port?, owner:)` splits into `.attachTransport(port, owner:)` and `.detachTransport`.
- A detach on an ended land (failed, draining or destroyed) is a no-op. So after a failure the attached port is the port `failLand` closed until the teardown captures it (§4, D3).
- A detach retires the attachment's token (§3.4): a request the port makes after it is refused. It does so by calling `syncBinding.rebind()` (rev 0.2, Review should). At 7fd4aa16 a detach returns before the rebind (`guard port != nil else { return }`, KM:2425); the detach step now rebinds and returns. R5 and MA8 depend on it.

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
   - **Where and when** (rev 0.2, Review should): a synchronous port call from inside the attach step, through `callOut`, after the witness and the fold flag (§3.2 step 5; the bare-port lint asks for `callOut`). A refused call ends the land in the step (§3.2).
   - **Where the adapter keeps it:** a plain stored property on the adapter, written under `assumeIsolated` (the adapter shares the keeper's executor), as `admitJoiningSessionInStep` writes its admission (KeeperJoinFlow:667). Not in the adapter core's state: a write from the keeper's step would be a nested core entry.
   - **Before the return:** the step stores it before it answers, so it is stored before `attachTransport` returns and the first request after the return presents it. R5 pins it.
   - **The init's attach** (`bindOwned`'s internal step) delivers it too.
   - **Why a generation is enough:** the witness runs before the attachment, and a live keeper traps on an adapter built for another keeper. So an attachment reaches only this keeper's own adapter, and a generation without a keeper identity is a sufficient token.
   - **Public API:** `KeeperAttachment` is public, because a public requirement takes it, with no public init, so an adopter can't make or forge one. The PR body's Public API section lists `KeeperAttachment`, `keeperAttached(_:)` and `TransportAttachRefusal`.
2. `syncTurnNow`, `syncTurnTicket`, `settleTurnErased` and the follow-ups take `attachment:` instead of `via port:`. The keeper runs the phase on `attachedTransport`, its one port, and accepts the request when the attachment's generation is current (`syncBinding.isCurrent`). A request with no attachment, or a retired one, gets the refusal each entry gives today for "not this keeper's port" (`.skipped`, `nil`, `.refused(.notCurrent)`).
   - **The follow-ups keep a port** (rev 0.2, Review should): the `.writerDrain` wake awaits `port.waitForWriterDrainForInTurnSync()` (LiveLandTurns:439–448). `SyncTurnFollowUp` keeps the attached port, taken from `attachedTransport` when it is staged, as today (LK:5861–5909), for that wait only. Its acceptance reads the binding alone (I3).
3. The adapter's six request sites (TA:4479, 4571, 4576, 4581, 7906, 8063 at 7fd4aa16) pass `attachment`, which it stored in `keeperAttached`. `syncNow()` returns `Void`, so R5 and R9 read the outcome through `syncNowReportingOutcome()` (TransportAdapter+Sync:14).
4. **Keeper-level tests** (rev 0.2, Review should): 61 lines in 8 files call `syncTurnNow(via:)` / `syncTurnTicket(via:)` / `settleTurn(via:)` with test ports (KeeperCoreDifferentialTests 32, KeeperTurnSkeletonTests 13, KeeperCorePathTests 6, RequestedSyncTurnKeeperTests 3, SettleFenceBindingTests 2, PrologueFailedStepTests 2, InitAndDrainSegmentTests 1, LandKeeperSyncLockTests 1). Test ports take the default no-op `keeperAttached`, so they get the attachment from a package accessor, `LandKeeper.attachmentForTesting` (the current one, or nil). The accessor lives on `LiveLandTurns` and the keeper forwards to its own core; the differential harness reads the twin's with the same accessor on the twin (rev 0.3, Review should: the twin, LK:1743–1775, has its own binding). **Choice (reversible):** the accessor, not a storing test port. These rows test the turn, not the delivery, and R5 pins the delivery; one accessor replaces a stored property in each of the many test port types. A row whose keeper was never attached and synced through the bound requester attaches its port first. The rows that test the requester or a stranger port aren't a mechanical swap; their fates are in §5.1 (rev 0.3).

**Why (b), not (a).** Under (a) a requester's first sync request would be its one attach. The keeper would still need to recognise that requester on every later request, either by identity (I1–I4 stay) or by handing it a token, which is (b) with a second way to attach. Under (b) there is one way in: production already attaches before any request (LandManager:712; the benchmark runners), and so does every row that doesn't test the requester itself.

**Each site's fate:**
- **I1, I2:** delete, with `sharedBoundRequester`, `KeeperBoundRequester` (KeeperTurnSide:459) and its readers (LK:633, LK:2756–2757, LK:5511, LK:6970, KDF:168, KDF:290, KM:2428, KM:3201, KeeperOwner:55, KeeperSideStore:45/57). `hasHeldTransport` (KeeperModel:205) stays as `transportAttachConsumed` (§3.1, rev 0.2): its requester readers go (LK:2760, LK:5726, :5737), the step's set stays (KM:2427), LK:927's set at init moves into the step, and the twin's write at LK:1752 follows the twin's rule (§3.1, rev 0.3).
- **I3:** `followUp.attachment` current.
- **I4:** the slot stores the attachment's generation; matched by equality.
- **I5** (rev 0.2, Review nit; rev 0.3 wording): delete the assertion. The gate copy is written by `attachedTransport`'s `didSet` (KeeperTurnSide:175–177) and by the side's init, which writes both directly (KeeperTurnSide:327–328, no `didSet`), so the two can't drift; and a detach and the released stand-in (KM:2375–2378) carry no attachment to compare.
- **I6** (rev 0.2, Review's must): the sentinel doesn't only close the attached port's gate, so one flag set on every sentinel close can't replace the identity check. `refuseNestedQuery(through:closing:)` closes the **calling** adapter's gate (`refusesNestedCoreEntry` passes `closing: self`, TA:4526), and `KeeperOwner.refuseNestedQuery` / `LandKeeper.refuseNestedQuery` hand it to `sentinel.closeGate` (KeeperOwner:64–67, LK:2772–2788). Any adapter built for this keeper reaches it, attached or not (R9's second adapter). A flag set on every close would make `failLand` (LK:5518) skip the attached port's close after an unattached adapter's refusal, and the attached port would keep its output open past the failure.

  **The rule: the caller says which gate it closes.**
  - The flag lives on the gate box, `KeeperAttachedGate.closedForReentry`, one box per side (a core twin has its own, KeeperTurnSide:178–181). The box also keeps the attachment's generation next to its port, written where `attachedTransport` is written (its `didSet`, and the attach step for the generation).
  - The adapter's refusal passes its attachment: `refuseNestedQuery(through:closing:attachment:)`. The sentinel closes the caller's gate either way; it sets the box's `closedForReentry` only when that attachment's generation is the box's current one. A caller with no attachment, or a retired one, gets its own gate closed and leaves the flag alone.
  - KeeperOwner:55's close (`refusesDuringStep`) is the attached gate by construction (`store.attachedGate.port`), so it sets that box's flag. The twin's arm (`twinGateForTesting`) is the twin's attached gate and sets the twin's box flag.
  - **Readers use the set's predicate** (rev 0.3, Review's must). Only a close of the attached gate consults the box flag: a caller that presents a current attachment, or one that is the attached gate by construction. Such a close is skipped when the flag is set, and sets it otherwise. Every other caller gets its own gate closed, with no dedupe and the flag untouched. Rev 0.2's "the dedupe skips a gate whose box flag is set" checked the flag for every gate: after the attached port A re-entered (KeeperOwner:55 closes A and sets the flag), an unattached B refused in the same turn had its own gate skipped, where 7fd4aa16 told B from A by identity and closed B. `failLand` (LK:5518) closes the attached port, so it reads the flag. `closingGateForReentry` (a close that calls back) stays as it is.
  - **The callers the rule covers:**
    - `KeeperOwner.refusesDuringStep` (KeeperOwner:55): attached by construction (`store.attachedGate.port`); its twin arm (`twinGateForTesting`, set at LK:1785) is the twin's attached gate and uses the twin's box;
    - `LandKeeper.refuseNestedQuery` (LK:2772–2788) and `KeeperOwner.refuseNestedQuery` (KeeperOwner:64–67): the adapter's refusal (TA:4526) passes its attachment; current → the attached gate's rule, otherwise its own gate closed with no dedupe;
    - the legacy `noteReentry` (LK:2618), which closes `transport ?? boundSyncRequester`: after this PR it closes the keeper's own transport, attached by construction (and a reevaluation keeper takes none, LK:257);
    - KeeperJoinFlowTests:247–253, which calls `refuseNestedQuery(through:closing:)` directly from its attached test port: it gains the `attachment:` argument and passes `attachmentForTesting`, keeping today's meaning (the attached port refuses).
  - An unattached adapter's gate isn't deduped across two refusals in one turn, and needn't be: its `closeOutputs` is `outputGate.close(failure)` (TransportAdapter+LandKeeperTransport:112), and the gate is set-once, keeping its first failure (LandOutputGate:4–21). A citation, not an assumption (rev 0.3, Review nit).
  - **Value-type ports** (rev 0.3, Review nit): the box flag closes an attached value-type port once, where 7fd4aa16 closed it twice because it had no identity (KeeperModel:453–457, `gateObject` nil, "closed again by `failLand`"). A behaviour change, intended; R10b covers a value-type port.
  - Rows R10 and R10b; mutants MA11 (the flag set on every close: R10's first arm goes red), MA12 (the flag never set: R10b goes red) and MA13 (the dedupe checks the flag for every gate: R10's A-then-B arm goes red).
- **`cancelsWriterDrains` (KM:2426):** delete. It abandoned retries armed under a bound requester when the attach replaced it. With no requester, no retry exists before the attach.

**What stays (not port identity):**
- `syncBinding` and its generation: the attachment's token.
- The entry-notice sink match (KeeperEntryNotices:170, `current === sink`): a sink registration's compare-and-clear, not a port.
- `destroyTicket ===` (KM:833, LK:3046): a ticket object.
- The flow cancellation's `===` (LiveLandTurns+FlowAccess:51): a run object.
- The per-request witness (`syncWitness`, `runsSyncPhaseInTurn(of:)`): a question to the port, not an identity. It stays as it is; removing it is a separate simplification.

### 3.5 LandManager and a refused attach (Review should 2)

LandManager:712 attaches a keeper it just built, so `.alreadyAttached` can't happen there: an `assertionFailure`, then the same path as `.landEnded`. `.landEnded` happens when the land failed during its build: its initialization failed, or a failure was posted in the `.wiring` hold's window.

Rev 0.2 (Review should): a land that is draining when it is published is never stored. `createLand`'s guard (LandManager:498–509) releases the delegate and throws `JoinError.landShuttingDown`, and the creation's joiners get that error. A failure sets the drain cause, so `isDraining` is true for every `.landEnded`. So `buildLand` only has to not wire what the guard would undo:
- On `.landEnded`, `buildLand` skips `setDelegate` (LandManager:715) and returns the container. It holds the adapter, as every container does (LandManager:721–728); rev 0.1's "drops its references" is withdrawn.
- `createLand`'s existing guard does the rest: the creation throws `.landShuttingDown`, and the land isn't stored.

This is Combine's half of the precedent: a refused subscription is cancelled, not wired. Row R8: the creation throws `.landShuttingDown`, the land isn't stored, and the transport's delegate was never the adapter. That last assertion is the one 7fd4aa16 fails: today the delegate is set before the guard releases it.

## 4. Deleted paths, each with its proof

Each path below is reached only by an attach that §3 now refuses. A path that also serves the first attach, a detach or the bound requester stays, and says why.

| | Path | Reached today by | Under attach-once | Fate |
|---|---|---|---|---|
| D1 | `drainFlowIsAnotherPort` (KDF:297) and the notify payload's `later` (KDF:288–292, `ports.later` :126) | a port attached after the drain's begin captured `teardownPort` (KDF:168), or after the failure start captured it (KM:3216) | The attach after a drain begins or a failure is refused (`.landEnded`). With no bound requester (§3.4), nothing else binds a port. All three of today's requester binders are drain-gated anyway: the ticket query (`acceptsSyncTurnState`, KM:1855, :2436), the follow-up (`requestJoinSyncTurnBody`'s and `acceptsCoreFollowUp`'s guards, KM:2329, :2335), and the settle (`debugDrainClosed(failure:draining:)`, LK:7649, read for rev 0.1). So at notify time the current port is the captured one, or nil. | delete; notify tells `teardownPort` only |
| D2 | The gate close for a port bound after a failure (KM:2412–2418) | an attach to a failed land | refused before the port is asked anything | delete |
| D3 | `failureClosedPort` (KeeperTurnSide:198; set LK:5514; read KM:2415, KM:3201; cleared KM:1682, KM:3217, KDF:135) | #1425: a step binding another port between the failure and the teardown's capture | No attach after the failure, and a detach on an ended land is a no-op (§3.3). So at the capture, `attachedTransport` is the port `failLand` closed. | delete; KM:3201 reads `attachedTransport`. Review: if the detach stays effective on an ended land, D3 stays. |
| D4 | The value-port special cases in D1 (`type(of:) is AnyClass`) | struct ports in tests | D1 is gone | delete with D1 |
| D5 | `bindKeeperOnce` (TransportTestHelpers:12), an `AnyObject` comparison; 2 callers | tests that may attach twice | It is called once per join (TransportTestHelpers:41), so a plain swap for `attachTransport` would refuse the second join's call (rev 0.2, Review should). | delete; the fixture attaches once when it builds the keeper, and its joins don't attach |

**Stays:**
- **`syncBinding.rebind()` in the attach step (KM:2429):** it issues the attachment's token (§3.4).
- **The entry-notice sink move (KM:2431):** the one attach installs the adapter's sink.
- **The legacy twin's `noteTransportBound` (LK:2759):** its only caller is `setTransport` (LK:266); the init path doesn't call it (rev 0.2, Review should: rev 0.1 said it stays for init, which was wrong). That call needs a non-nil transport on a reevaluation keeper, which the precondition stops (LK:257), so it is dead. It is deleted with the reevaluation keeper's non-nil branch, which becomes `attachTransport`'s precondition.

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
| T8b `boundRequesterClearedAfterOnLandDestroyed` (rev 0.2) | InitAndDrainSegmentTests:819 | delete: its subject is the requester; T8's `transport.destroyedCount == 1` covers the attached port hearing the destruction |
| `boundRequesterHearsTheDestruction` (T8b on the core) | KeeperCoreDifferentialTests:3302 | rewritten: an attached port that synced hears the destruction once, on both paths |
| `boundRequesterFollowUp` | KeeperCoreDifferentialTests:5041 | rewritten: an attached port's follow-up is accepted by its attachment, and refused after a detach |
| the harness's `hasBoundRequester` | KeeperCoreDifferentialTests:858, read at :5527 and :5840 | removed; the two rows that read it keep their subjects (the facade's entry table, the witness record) and drop the read |
| `requestThroughAnotherPortIsSkipped` | RequestedSyncTurnKeeperTests:97 | becomes: a request with no attachment, or a retired one, runs nothing |
| `syncEntries`' stranger port (rev 0.3) | KeeperCoreDifferentialTests:2304–2307 | the stranger presents no attachment: `.skipped`, no phase, on both paths |
| `syncStaleTicketAndRefusingWitness` | :2313–2336 | rewritten: it binds A, drops it and binds B (through the weak requester) to make A's ticket stale. Under attach-once a stale ticket comes only from a detach: attach A, take A's ticket, `detachTransport()`, then A's ticket is `.skipped`. The refusing-witness half keeps its subject as a request: the refusing port presents no attachment, so it is `.skipped`, its ticket nil, and nothing bound |
| `frozenPair`'s `.requester` arm | :5516–5529 | deleted with the requester. `Gate` (KeeperCoreDifferentialTests:5466–5470) has two cases, `.attached` and `.requester`, so it collapses: its rows lose the `Gate` argument and run the attached case |
| `entryRefusedFromASyncQueryWitness` | :5617–5644 | the `.requester` arm goes with `frozenPair`'s; the attached arm keeps its subject with the attachment |
| `refusedWitnessEndsTheTicklessRecord` | :5830–5858 | on a keeper with nothing bound, an unattached keeper now refuses before the witness: the callback never runs and the row would wait for a teardown that never comes. Attach first, arm the callback after the attach |
| `nonSettlePortLeavesNoBinding` | SettleFenceBindingTests:50 | becomes R9's settle arm on a frozen keeper never attached: refused; "leaves no binding" has no field left to read |
| KeeperCensusTests' `actor.boundRequester` placement | KeeperCensusTests:76 | removed with the field |

Rev 0.3 count: 21 refused rows in 12 files; 10 bound-requester rows in 7 files, plus the harness read and the census placement; 5 differential rows that test the requester or a stranger port; 9 fixtures that add their attach; `bindKeeperOnce`'s fixture; and 61 keeper-level request lines in 8 files that pass `attachmentForTesting` (§3.4 point 4).

### 5.2 New rows

- **R1, second attach:** attach A, then attach B. `.failure(.alreadyAttached)`. B is never asked (`runsSyncPhaseInTurn` count 0), A still syncs, the refusal counter is 1. Also the same adapter twice, and attach-detach-attach.
- **R2, attach on a draining land:** the keeper never attached, `forceShutdown`, then an attach. `.failure(.landEnded)`, the port is never asked, and `onLandDestroyed` reaches no one. Second arm: an adapter's requested sync follow-up fires after the drain begins; it binds no requester, and the notify link tells only the captured port. If that arm shows a bind, D1 keeps a captured-or-requester rule, still without an identity comparison.
- **R3, attach after a failure:** attach A, fail the land, attach B. `.failure(.landEnded)`. A's gate is closed once, A hears the end notice once, and B is never asked. Run once with the failure posted so that it lands in the attach's own prologue (#1425's window).
- **R4, init counts:** a test port as `transport:` at init (an adapter needs its keeper first, so it can't be the init argument), then an attach. `.failure(.alreadyAttached)`. The init's own step isn't refused: `attachmentForTesting` is current and a request with it runs.
- **R5, the attachment reaches the port:** right after `attachTransport` returns, the adapter holds a `KeeperAttachment` whose generation is current, and its first request runs; after `detachTransport()` it isn't, and the adapter's next `syncNowReportingOutcome()` is `.skipped` with no phase.
- **R6, the forwarder:** `setTransport(port)` attaches, `setTransport(nil)` detaches, and a second `setTransport(port)` is refused. With KeeperTurnSkeletonTests:406 (R6b's existing twin), the deprecated entry's two in-repo callers.
- **R6b, the forwarder's re-entry:** `setTransport` called from a port callback inside a step is refused, the port is not bound, and the land ends with `.keeperReentry`.
- **R7, detach on an ended land:** attach A, fail the land, `detachTransport()`. The teardown still tells A (D3's premise).
- **R8, LandManager's refused attach:** a hold at `.wiring`; the land fails in the hold (a failure posted to the keeper); release. The attach answers `.landEnded`, the creation throws `JoinError.landShuttingDown`, the land isn't stored, and the delegate was never set. **The reader** (rev 0.3, Review should): LandManager builds the per-land `WebSocketTransport` itself (LandManager:613), and at 7fd4aa16 the delegate is set and then released by the publish guard (:498–508), so both versions end with no delegate. R8 reads a package counter on LandManager, `delegatesSetForTesting`, incremented where `buildLand` calls `setDelegate` (:715): 0 for this creation. On the base it is 1, so R8 is red there and MA9 is killed. No `pollUntil` on a weak reference.
- **R9, an unattached keeper refuses sync requests:** an adapter built for a keeper never attached calls `syncNowReportingOutcome()`, `syncTurnTicket` and a settle: `.skipped`, `nil` and `.refused(.notCurrent)`, with no phase and no witness call. After the attach, the attached adapter's requests run, and a second adapter of the same keeper (no attachment) is still refused.

- **R10, an unattached adapter's nested refusal** (I6). **Trigger** (rev 0.3, Review nit): an unattached `TransportAdapter` makes a nested core entry only while its own core steps, and a keeper step calls only the attached port, so the row calls `keeper.refuseNestedQuery(through:closing:attachment:)` from the attached port's callback, as KeeperJoinFlowTests:247–253 does, with B as `closing:` and no attachment.
  - B first: B's gate is closed, the land ends with `.keeperReentry`, and A's gate is closed exactly once (by `failLand`).
  - **A then B** (rev 0.3, Review's must): A re-enters (KeeperOwner:55 closes A and sets the flag), then B is refused in the same turn. B's gate is closed; A's stays closed once. MA13 turns this arm red.
- **R10b, the attached port's nested refusal** (I6): a counting port attached to the keeper re-enters during a step (KeeperOwner:55's path). Its gate is closed exactly once: the sentinel closes it and `failLand` skips it. Run with a class port and a value-type port (rev 0.3: the value-type port is closed once now, twice on the base).
- **R11, a refused `keeperAttached`** (rev 0.3, Review should): a test port whose `keeperAttached` stores the attachment and then re-enters the keeper. Expect: `attachTransport` answers `.landEnded`; the land ends with `.keeperReentry`; `attachedTransport` isn't the port; `transportAttachConsumed` stays clear; the tickless record ends once; and a request presenting the stored attachment is refused. MA14 commits before reading the `callOut` result: R11 goes red.

The reentry row (an attach from a port call inside a step ends the land with `.keeperReentry`) and the witness rows (TransportRefusalTests) keep passing unchanged.

### 5.3 Mutants

- **MA1:** the attach-once check removed, so a second attach is accepted. R1, R4, R6 and the rebind rows of §5.1 go red.
- **MA2:** the ended check removed. R2, R3, T8 and :1068 go red.
- **MA3:** the ended check placed before the prologue, reading the failure before the step. Survives at 4e28862e4: no row reaches the window between the ended read and the prologue (Review-2's run); possibly equivalent on the core path, a hypothesis, tracked in #1105.
- **MA4:** the forwarder sends `nil` to `attachTransport` (as a no-op), not to the detach. R6 goes red.
- **MA5:** a detach on an ended land clears the port. R7 goes red, which shows D3's deletion needs §3.3.
- **MA6:** the witness checked before the refusal. R1 goes red (B asked once).
- **MA7:** a request with no attachment accepted when the keeper has a port (today's bound-requester fallback). R9's second-adapter arm goes red.
- **MA8:** the detach keeps the attachment current. The differential row `detachRetiresTheBinding` (suite KeeperCoreSetTransportTests, KeeperCoreDifferentialTests:4755) goes red; R5 alone doesn't see it, as an unattached keeper skips the request anyway (implementation note, Codex S3 on #1556).
- **MA9:** LandManager sets the delegate on `.landEnded`. R8 goes red.
- **MA10:** the attach-once check before the ended check. R3 and T8 go red (`.alreadyAttached`, not `.landEnded`).
- **MA11:** the box flag set on every sentinel close, whatever the caller's attachment. R10 goes red (A's gate never closed).
- **MA12:** the box flag never set. R10b goes red (the gate closed twice).
- **MA13:** the dedupe checks the box flag for every gate, not only the attached gate's closes. R10's A-then-B arm goes red (B's gate skipped).
- **MA14:** the attach step commits before it reads `keeperAttached`'s `callOut` result. R11 goes red.
- **MA15:** `attachTransport` doesn't call `bindOwned()` before it submits. R4b traps (KeeperSideStore:93: the attach reaches the unbound side store before the init's step binds it); R4 alone stays green (its eager start task binds the owner).

## 6. Pull requests

One pull request on the full track (keeper public API), in two commits:

1. **The mechanical rename plus the forwarder.** `attachTransport` and `detachTransport` are added, and `setTransport` is deprecated and forwards. All 221 test lines, 10 Examples lines and the 4 Sources callers are migrated, and the 9 fixtures that sync without an attach add one. The core input splits. No behaviour change: the attach still rebinds, and the bound requester still works, in this commit. Its gate is the touched suites green, plus a build with no deprecation warning outside R6 and KeeperTurnSkeletonTests:406.
2. **The refusal, the attachment and the deletions.** §3.1–3.5, D1–D5, I1–I6, §5.1's fates, R1–R11, and the mutants MA1–MA15 in the body. R6 and KeeperTurnSkeletonTests:406 are the forwarder's callers; commit 1's no-deprecation-warning gate exempts both.

**Follow-up, not in this PR (Review's design note on rev 0.1):** the attachment is the sync ticket; both are `syncBinding.current` (KM:1859). Under attach-once, with a detach that rebinds, the `syncTurnTicket` query and the `ticket:` parameter carry nothing the attachment doesn't, and the adapter's capture before its wait (TA:4571) could present the attachment instead. That removes one query and one parameter; it is its own change.

A solutions entry goes with commit 2: "a stage's upstream is attached once; identity comparison between replaceable ports is the symptom".

## Probes

- **P1, attach census at 7fd4aa16:** `Notes/plans/probes/attach-transport-once/P1-census.md`, output in `Notes/plans/probes/attach-transport-once/P1-census.out`.
- The §4 proofs are reads of the cited lines at 7fd4aa16. The rows R2, R3 and R7 check them in the PR, and MA2, MA3 and MA5 check the rows.
- Probes: none — wording fold of the MA15 line (review n1); no new run.
- Probes: none — MA3's and MA15's fates come from a worker's run at 4e28862e4 (MA3 survives; MA15 traps in R4b at KeeperSideStore:93, R4 stays green), not a design claim; the tests read are TransportAttachOnceTests, PrologueFailedStep and PrologueR3Rows.
- Probes: none — implementation note on #1556: MA8's killer corrected from the mutant run on the measurement host (a test-row name, no design claim).
- Probes: none — rev 0.3 is reads at 7fd4aa16, cited inline: `noteReentry` (LK:2610–2619), the core twin's build (LK:1740–1790), the early init reads (LK:926–928, LK:1102–1103), `forwardSync` (KeeperOwner:785–797), KeeperJoinFlowTests:240–256, the output gate (LandOutputGate:1–22), `gateObject` (KeeperModel:453–458), the differential rows (KeeperCoreDifferentialTests:2300–2338, 5512–5530, 5615–5646), and LandManager:608–616.
- Probes: none — rev 0.2 is reads at 7fd4aa16, cited inline: the sentinel's gate close (TA:4526, KeeperOwner:50–67, LK:2768–2790, KeeperModel:438–451, LK:5505–5520), the init transport and its attach step (KeeperTurnSide:322–329, LK:920–927, LiveLandTurns:360–383, KM:2370–2431), `setTransport` (LK:250–266), the follow-up wake and staging (LiveLandTurns:436–450, LK:5858–5912, KM:2328–2340), `createLand`'s guard and `buildLand`'s wiring (LandManager:488–512, :696–730), T8 (InitAndDrainSegmentTests:793–816), KeeperTurnSkeletonTests:398–410, and the keeper-level census, `git grep -c -E "(syncTurnNow|syncTurnTicket|settleTurn)\(via:" 7fd4aa16 -- Tests` (SwiftStateTreeTests: 61 lines in 8 files). Rev 0.2's one assumption, the adapter's gate keeping its first close, is a citation in rev 0.3 (LandOutputGate:4–21).
- Probes: none — rev 0.1 is reads at 7fd4aa16, cited inline: the identity sites I1–I6, the settle's drain gate (LK:7649), the adapter's request sites (TA:4594–8212), LandManager:700–720, the unattached fixtures' `@Test` names.

## R0.1 Review on rev 0 (1584cf5d): NOT GO

- **must, the bound requester's identity comparisons:** §3.4, option (b) with an attachment token; I1–I6 each with a fate; why not (a).
- **should 1:** `attachTransport` is `async`; the re-entry path stays only on the synchronous forwarder (§3.2, R6b).
- **should 2:** LandManager on `.landEnded` (§3.5, R8, MA9).
- **should 3:** the settle binder read: drain-gated at LK:7649 (§4 D1). With §3.4 no binder is left. MA7 checks the request rule rather than a drain gate.

## R0.2 Review on rev 0.1 (e41be15b): NOT GO

- **must, I6:** the caller says which gate it closes; the flag on the gate box, set only for a current attachment (§3.4 I6, R10, R10b, MA11, MA12).
- **should, what "attached" is:** `hasHeldTransport` kept as `transportAttachConsumed`, set by the attach step only, the init's included (§3.1); §4's `noteTransportBound` claim fixed.
- **should, the check order:** written down, ended before already-attached (§3.2, MA10).
- **should, `keeperAttached`:** through `callOut` after the witness and fold flag, a refused call's outcome, the adapter's stored property, stored before the return, the init's attach, why a generation suffices, `KeeperAttachment` public with no public init (§3.4 point 1).
- **should, the follow-ups and the detach:** `SyncTurnFollowUp` keeps the port for the writer-drain wait, acceptance by binding alone; the detach rebinds (§3.3, §3.4 point 2).
- **should, §3.5:** `buildLand` skips `setDelegate` and `createLand`'s guard does the rest (§3.5, R8 without `pollUntil`).
- **should, the census:** 61 keeper-level lines and `attachmentForTesting` (§3.4 point 4); the keeper-level bound-requester rows (§5.1); D5 attaches once in the fixture.
- **nits:** TA cites and `syncNowReportingOutcome()` (§3.4 point 3); `message:` and the forwarder's `sendNoted` (§3.1); the two identity checks that stay (§1) and I5 (§3.4).
- **Design note:** recorded as a follow-up (§6).
- Dropped by Main: cross-keeper token collision (answered by the witness argument in §3.4 point 1).

## R0.3 Review on rev 0.2 (9d9787aa): NOT GO

- **must, I6's read side:** the dedupe uses the set's predicate (a current attachment, or the attached gate by construction); the callers listed (KeeperOwner:55 and its twin arm, `refuseNestedQuery`, `noteReentry` LK:2618, KeeperJoinFlowTests:247–253); R10's A-then-B arm, MA13 (§3.4 I6).
- **should, "attached":** `attachTransport`/`detachTransport` call `bindOwned()` (MA15); the twin's bit and attachment at build; the early init reads stay (§3.1).
- **should, the differential rows:** per-row fates for the requester and stranger-port rows; the accessor on `LiveLandTurns`, read on the twin too (§3.4 point 4, §5.1).
- **should, a refused `keeperAttached`:** R11, MA14.
- **should, R8's reader:** `delegatesSetForTesting` on LandManager (R8).
- **nits:** R10's trigger; the set-once gate cited; value-type ports closed once now (R10b); R4 with a test port; the forwarder's two callers; I5's wording.
