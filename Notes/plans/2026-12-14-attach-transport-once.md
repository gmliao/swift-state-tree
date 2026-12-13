# Attach a keeper's transport once (`attachTransport`), and delete the port-identity rule

Rev 0, plan only, DRAFT. Base: main at 7fd4aa16. Closes the `lkt-anyobject` question and #698's open rebind rule. Inputs: the maintainer's decision of 2026-12-14 (§1), the attach census (P1), and a read of the drain flow's notify link, `setTransportBody` and the failure teardown at 7fd4aa16.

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
public func attachTransport(_ transport: any LandKeeperTransport) -> Result<Void, TransportAttachRefusal>

public func detachTransport()

@available(*, deprecated, renamed: "attachTransport(_:)")
public func setTransport(_ transport: (any LandKeeperTransport)?)  // nil → detachTransport(), a port → attachTransport(_:)
```

- A non-nil `transport:` at init counts as the attach.
- The first attach after a detach is refused (`.alreadyAttached`): "once" counts the first attach, not the current binding.
- `nil` is no longer an attach argument; a detach has its own entry.

### 3.2 The refusal's form

The refusal has the same shape as the keeper's other refused entries (`LandStateReadRefusal`, a join refused on a draining land):
- It changes nothing. The port isn't asked anything (no witness call, no gate close) and isn't bound.
- The entry answers it: `.failure(.alreadyAttached)` or `.failure(.landEnded)`.
- It is counted on the keeper (`transportAttachesRefused`, package, for the rows), and logged at warning level with the land ID and the reason.

Three things stay as they are:
- **The witness check.** A port that doesn't run its sync phase in turn for this keeper (`runsSyncPhaseInTurn(of:)` false) still stops the process (#546 L2d). That is a wiring error, not a refused entry. The order: the attach-once and ended checks first (no call into a port that will be refused), then the witness.
- **Re-entry.** An attach made from inside one of the keeper's own steps is refused as a re-entry, and the land ends with `.keeperReentry`, as today.
- **The reevaluation keeper.** A non-nil attach on a reevaluation keeper stops the process, as today (K2-3, decision A).

On the core path the check runs in the `.attachTransport` input's step, after its prologue. So an attach whose prologue fails the land (#1425) is refused with `.landEnded`, and that port is never bound.

### 3.3 Detach

**Choice (reversible, Code-1, stated for Review):** keep the detach as `detachTransport()`.
- It serves the reevaluation keeper (ReplayLegacy:1034) and 6 test rows.
- On the core it is its own input, `.detachTransport`. The input `.setTransport(port?, owner:)` splits into `.attachTransport(port, owner:)` and `.detachTransport`.
- A detach on an ended land (failed, draining or destroyed) is a no-op. So after a failure the attached port is the port `failLand` closed until the teardown captures it (§4, D3).

## 4. Deleted paths, each with its proof

Each path below is reached only by an attach that §3 now refuses. A path that also serves the first attach, a detach or the bound requester stays, and says why.

| | Path | Reached today by | Under attach-once | Fate |
|---|---|---|---|---|
| D1 | `drainFlowIsAnotherPort` (KDF:297) and the notify payload's `later` (KDF:288–292, `ports.later` :126) | a port attached after the drain's begin captured `teardownPort` (KDF:168), or after the failure start captured it (KM:3216) | The attach after a drain begins or a failure is refused (`.landEnded`). The sync ticket query's requester bind is behind `acceptsSyncTurnState` (KM:1855, :2436). The other two binders (the follow-up, KM:2339; the settle, LK:7678) are not read here as gated; R2's second arm fires a follow-up after the drain begins and expects no bind. With those, the current port at notify time is the captured one, or nil. | delete; notify tells `teardownPort` only |
| D2 | The gate close for a port bound after a failure (KM:2412–2418) | an attach to a failed land | refused before the port is asked anything | delete |
| D3 | `failureClosedPort` (KeeperTurnSide:198; set LK:5514; read KM:2415, KM:3201; cleared KM:1682, KM:3217, KDF:135) | #1425: a step binding another port between the failure and the teardown's capture | No attach after the failure, and a detach on an ended land is a no-op (§3.3). So at the capture, `attachedTransport ?? sharedBoundRequester.port` is the port `failLand` closed. | delete; KM:3201 reads `attachedTransport ?? sharedBoundRequester.port`. Review: if the detach stays effective on an ended land, D3 stays. |
| D4 | The value-port special cases in D1 (`type(of:) is AnyClass`) | struct ports in tests | D1 is gone | delete with D1 |
| D5 | `bindKeeperOnce` (TransportTestHelpers:12), an `AnyObject` comparison; 2 callers | tests that may attach twice | Each caller attaches once. | delete; callers call `attachTransport` |

**Stays (not re-attach-only):**
- **`syncBinding.rebind()`, `cancelsWriterDrains`, `sharedBoundRequester.object = nil` and the entry-notice sink move (KM:2426–2431).** The first attach can follow a bound requester: an adapter of a keeper never attached binds itself as the requester at its first sync request (`bindSyncRequester`, LK:5733–5745). The attach then replaces it, and a retry armed under the requester's binding must be abandoned.
  - The rows that pin this today are `rebindAbandonsTheOlderBindingsRetry` and its kin (§5), whose second attach goes. Their subject stays, as a row with a bound requester followed by the one attach (R5).
  - The generation also serves the detach and the retry tickets (`acceptsCoreFollowUp`).
- **`hasHeldTransport` (KeeperModel:205).** It keeps a requester from binding after a detach (LK:5726, :5737). That is still true after attach-once.
- **The legacy twin's `noteTransportBound` (LK:2759).** It is reachable only with a non-nil transport on a reevaluation keeper, which the precondition stops (LK:257), and at init. It stays for init. Its call in `setTransport` (LK:266) becomes dead: it goes with the reevaluation keeper's non-nil branch, which becomes `attachTransport`'s precondition.

## 5. The rows

### 5.1 Each refused site's fate (P1, plus a read of the fixtures)

**Rebind rows** (a second adapter, or the same one, attached to one keeper):

| Row | Site | Fate |
|---|---|---|
| `ticketIsStaleAcrossARebind` | TransportAdapterRequestedSyncTurnTests:131 | becomes the refusal: B's attach `.failure(.alreadyAttached)`, A's ticket stays current |
| `repairArmedBeforeARebindRunsNoPhase` | :147 | becomes the refusal: the attach is refused, and the armed repair runs its phase through A |
| `rebindAbandonsTheOlderBindingsRetry` | :171 | rewritten as R5: bound requester A, then the one attach of B abandons A's retry |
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

That is 21 rows in 12 files, plus `bindKeeperOnce`'s 2 callers.

### 5.2 New rows

- **R1, second attach:** attach A, then attach B. `.failure(.alreadyAttached)`. B is never asked (`runsSyncPhaseInTurn` count 0), A still syncs, the refusal counter is 1. Also the same adapter twice, and attach-detach-attach.
- **R2, attach on a draining land:** the keeper never attached, `forceShutdown`, then an attach. `.failure(.landEnded)`, the port is never asked, and `onLandDestroyed` reaches no one. Second arm: an adapter's requested sync follow-up fires after the drain begins; it binds no requester, and the notify link tells only the captured port. If that arm shows a bind, D1 keeps a captured-or-requester rule, still without an identity comparison.
- **R3, attach after a failure:** attach A, fail the land, attach B. `.failure(.landEnded)`. A's gate is closed once, A hears the end notice once, and B is never asked. Run once with the failure posted so that it lands in the attach's own prologue (#1425's window).
- **R4, init counts:** `transport:` at init, then an attach. `.failure(.alreadyAttached)`.
- **R5, bound requester then the one attach:** a requester bound by its first sync request arms a writer-drain retry. Then the attach of the adapter succeeds, and the requester's retry is abandoned (KM:2426–2431 kept).
- **R6, the forwarder:** `setTransport(port)` attaches, `setTransport(nil)` detaches, and a second `setTransport(port)` is refused. The deprecated entry's one in-repo caller.
- **R7, detach on an ended land:** attach A, fail the land, `detachTransport()`. The teardown still tells A (D3's premise).

The reentry row (an attach from a port call inside a step ends the land with `.keeperReentry`) and the witness rows (TransportRefusalTests) keep passing unchanged.

### 5.3 Mutants

- **MA1:** the attach-once check removed, so a second attach is accepted. R1, R4, R6 and the rebind rows of §5.1 go red.
- **MA2:** the ended check removed. R2, R3, T8 and :1068 go red.
- **MA3:** the ended check placed before the prologue, reading the failure before the step. R3's #1425 arm goes red.
- **MA4:** the forwarder sends `nil` to `attachTransport` (as a no-op), not to the detach. R6 goes red.
- **MA5:** a detach on an ended land clears the port. R7 goes red, which shows D3's deletion needs §3.3.
- **MA6:** the witness checked before the refusal. R1 goes red (B asked once).

## 6. Pull requests

One pull request on the full track (keeper public API), in two commits:

1. **The mechanical rename plus the forwarder.** `attachTransport` and `detachTransport` are added, and `setTransport` is deprecated and forwards. All 221 test lines, 10 Examples lines and the 4 Sources callers are migrated. The core input splits. No behaviour change: the attach still rebinds in this commit. Its gate is the touched suites green, plus a build with no deprecation warning outside R6.
2. **The refusal, the deletions and the rows.** §3.1–3.3, D1–D5, §5.1's fates, R1–R7, and the mutants in the body.

A solutions entry goes with commit 2: "a stage's upstream is attached once; identity comparison between replaceable ports is the symptom".

## Probes

- **P1, attach census at 7fd4aa16:** `Notes/plans/probes/attach-transport-once/P1-census.md`, output in `Notes/plans/probes/attach-transport-once/P1-census.out`.
- The §4 proofs are reads of the cited lines at 7fd4aa16. The rows R2, R3 and R7 check them in the PR, and MA2, MA3 and MA5 check the rows.
