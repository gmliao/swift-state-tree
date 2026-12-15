# A DEBUG-only turn journal on the replay recorder's capture path (#612)

Status: rev 0.5.1, a design note (GO at rev 0.5; this fold: the TaskLocal link with P12, P8's drain deadlines reclassed test-only, P8's census command and profiler reads. Rev 0.5: Review on rev 0.4: two probed musts, P5's unordered cases and P11; five shoulds). Rev 0.4 answered Review on rev 0.3 and Codex's M6, M7, S11–S14. The implementation comes with #612's redesign, after the adapter's paths are all on turns (#546 B3, #1312 M1–M4). This note fixes what those migrations must keep, so the journal needs no rework later.

Line numbers are at `origin/main` 5ad807b09 (rev 0), #1568's head bcddf430a (rev 0.2's probe P2), 089b8addb (rev 0.3's P3, P4) and ca03d4022 (rev 0.4's P5–P10) and 1d5a3f80f (rev 0.5's P5 extension and P11).

## 0. The premise

A step is synchronous and deterministic, and every change to a core's model comes from an input or an observation recorded during the step. The recorded stream is therefore the full history. A journal is that stream made readable, so it must come from the **same recorder** as replay. With two recorders, an observation the journal sees and replay misses would be a hole in replay that nothing flags.

Today the two layers don't share a recorder.

- **Where the replay recorder captures.** It captures in the land keeper's apply paths:
  - lifecycle events at `LandKeeper.swift:6146–6160`;
  - actions, client events, server inputs and lifecycle items at `:6304`, `:6356`, `:6417`, `:6444`;
  - the record built at `:6786`/`:6794`, submitted through `recorder.recordTick` at `:5600`/`:5617`.
  
  It is gated at run time (`:1028`).
- **What it captures.** The record's unit is a turn: a tick, a tickless pass or a terminal record (`ActionRecorder.swift:709–736`; `endsTurn` at `LandKeeper.swift:5596–5617`). It holds the external inputs by sequence, plus hashes and outputs. It has no per-step entries, no flow-link visits and no mail.
- **The core's step entries.**
  - The entry points are `TurnCore.step`, `stepStale`, `stepAbandoned`, `stepMail` and `stepAnswer` (`TurnCore.swift:710–752`), and `stepWaitEnded` (`Barrier.swift:441–447`).
  - `stepMail` does not call `noteDispatch`; the others do.
  - In DEBUG, `enterStep` records the input's case name, which `caseName` takes from `String(describing:)` up to the first `(` (`TurnCore.swift:680–682`, `:696–700`).
- **Mail.**
  - `onMailTaken` (`TurnCore.swift:419`) records takes, both mid-step (`Turn.swift:40–46`) and at the boundary (`TurnActor.swift:290–302`).
  - `replayMail` (`:623`) and `onReplayDivergence` (`:425`) replay them.
  - Nothing under `Sources/` outside `SwiftStateTurns` sets the hook or calls replay. Reevaluation still replays as keeper actor code (`LandKeeper.swift:1141–1148`, #612), and a posted failure shows in the live record as its terminal record (`:5554–5557`). So this is not a live replay gap today. It is a **precondition of #612's journal step** (§5).

**Proposal:**
- One recorder, owned by `SwiftStateTurns`, with several explicit observation sites (§1).
- The replay record is its projection onto the observations replay injects. It is a production feature, gated at run time as today.
- The journal is its DEBUG-only projection: every observation, the outputs and the field diff.
- Every observation has an owner and a replay class:
  - **injected**: replay feeds it back;
  - **consequence**: replay recomputes it;
  - **verified**: replay compares it;
  - **diagnostic**: journal only.
- The keeper's apply-path capture moves onto this recorder in #612's redesign.

## 1. Observations: sites, labels, sequence

**Sites.** One step-entry hook is not enough: a step observes things after it starts. Each site, with its replay class:

| Observation | Site | Class |
|---|---|---|
| External input or admission (caller, stamp, parking, refusal) | `TurnActor.swift:157–161, 421–456` | injected |
| Mid-step mail take (position, contents) | `Turn.swift:40–47` | injected |
| Boundary mail (each mail, its index) | `TurnActor.swift:290–302` | injected |
| Query and its answer; mutating queries (`AdapterMachine.swift:384–401`, for example `.lagTimerAfterPass`) | `TurnCore.swift:744–752` | injected (input), verified (answer) |
| Wait ended without a release: the caller's cancel or withdrawal, a deadline wake (caller, entry, reason, position) | `Barrier.swift:441–447` | injected |
| Wait released by the machine's own `Turn.release(where:)` in a step; `.answered` from a published reply; `.ended` from `endAll()` | `Barrier.swift:324, 414`; `TurnActor.swift:1235, 1154` | consequence (rev 0.4, S11; rev 0.5: the release moved here) |
| Request completion: its identity, its position among the core's inputs, its result | `TurnActor.swift:513–546` | injected |
| Request completion: current or stale, and the hold it retires, given that position | `TurnActor.swift:513–546` | consequence (rev 0.4, S11) |
| Timer or deadline wake (grouping, ticket, kind) | `TurnActor.swift:606–609, 679–729` | injected |
| Follow-up gate return: its identity, its position among the core's other inputs, its result input (rev 0.3, M5) | `TurnActor.swift:1287–1303` (the gate's task), `:870–908` (`gateReturned`) | injected |
| Continuation job: its position among the core's inputs (rev 0.4, M6) | `TurnActor.swift:225–232` (the job, held at `:226` in DEBUG), `:805–840` (`continueBatch`), `:1034–1043` (scheduled) | injected |
| Follow-up eligibility and the queued follow-up's identity, given the gate's return | `TurnActor.swift:897–908`, `:1059–1064` (re-checked before it steps) | consequence |
| Withdraw token as read when a parked input is released (rev 0.4, M7) | `Values.swift:87–103`; read at release, `TurnActor.swift:1046–1054`, and at admission, `:437` | injected |
| Cancellation (withdrawal position; the flags a flow reads) | `TurnActor.swift:69–75, 350–386`; `KeeperFlows.swift:114–116`; `KeeperJoinTypes.swift:38–45` | injected |
| The step's clock reading | `Turn.swift:29–33`; `TurnCore.swift:605` | injected |
| Synchronous cross-actor calls and their answers | `TransportAdapter+LandKeeperTransport.swift:22–57` | injected (the answer) |
| Flow-link visits, several per step | `Flow.swift:2346` | diagnostic (label), consequence (effect) |
| A sink read after a mailbox take | `AdapterMachine.swift:405–408`, read at `TransportAdapter.swift:1879` | injected |

#612's precondition covers all the injected rows, not only mail. **Host reads outside the step's sampled clock** (rev 0.4, S12): the step's clock is sampled once and cached (`TurnCore.swift:605–611`), but some decisions read the clock or a flag outside it: the freeze fence's deadline (`LandKeeper.swift:7688`), an action job's cancel flag (`:5110`), a membership wait budget (`TransportAdapter+Membership.swift:66`). Each is injected (its result recorded as read); P8 is the census, with the diagnostic and test-only reads classed apart (rev 0.5.1: the drain deadlines in `TransportAdapter+Outbound.swift:238–313` are a benchmark's and a test helper's, not a production decision).

**Why the gate's return is injected (rev 0.3, M5).** The gate runs as a task (`TurnActor.swift:1298`) and returns whenever it returns, so its position among the core's other inputs is not decided by any step. The follow-up's fate depends on that position: `gateReturned` marks the follow-up due only if its arm is still waiting (`:897–906`), and the driver re-checks before stepping it (`:1059–1064`). A gate result that ends the key closes the follow-up (`FollowUpTests.swift:353–364`, test 24). Probe P3 runs the same inputs with only the gate's return placed before or after the key's `.end`: the follow-up runs in one order and not in the other. Replay must therefore feed the gate's return back at its recorded position; recomputing it from the step that armed it is not enough.

**Scheduler-owned entries and release-time reads are injected too (rev 0.4, M6, M7).** Replay is piecewise deterministic: a step is a function of its injected inputs, so every entry whose timing the scheduler or another actor owns is recorded at its position, whatever produced it.
- **M6, the continuation job.** An `.afterBatch` follow-up steps in the continuation job (`TurnActor.swift:805–840`), which the core schedules as its own task (`:1034–1043`). Probe P9 holds the job at its start and sends `.end(1)` before or after it: the same inputs give `early: 1 ["armed A", "ran A"]` and `late: 0 ["armed A", "abandoned A keyEnded"]`. So the job's position is injected, like M5's gate return; no step decided it.
- **M7, the withdraw token at release.** A parked input's `WithdrawToken` is read when the input is released (`TurnActor.swift:1046–1054`, `if let token = parked.token, token.isWithdrawn`), and again apart from its admission-time read (`:437`). Probe P10 parks the same input behind a held key and withdraws its token while parked, or not: `kept: stepped [..., "parked P"]`, `withdrawn: not stepped`. So the token's state at release is an injected observation, beyond the flags a flow reads (`KeeperFlows.swift:114–116`).

**External causes and derived events (rev 0.3, S6; reading).** The table mixes two kinds, and the record keeps them apart:
- an **external cause** comes from outside the core's steps: an arriving input, a mail post, a gate's or request's return, a timer firing, a cancellation, a clock reading. Replay injects it at its recorded position.
- a **derived event** is what a step decides from causes and model state: a follow-up becoming due, a key ending, a request abandoned, a reply. Replay recomputes it and, where it leaves the core, verifies it.

A row's class follows from which kind it is; a row that is both (a gate return carries a result input, then makes a follow-up due) is split, as M5's rows are.

**Sequence.** The dispatch ordinal can't serve as the journal's sequence:
- `stepMail` doesn't call `noteDispatch`;
- `noteDispatch` returns at once for a machine whose `Mail` is `Never` (`TurnCore.swift:93, 642–658`);
- the mail steps before a step share its ordinal and differ by index (`TurnActor.swift:293–302`; `MailCreditTests.swift:180–185`);
- admissions take ordinals without a model step (`TurnActor.swift:157–161, 421–456`).

Probe P2 `uniqueOrdinal` is red on this. **Each core gets its own monotonic journal sequence**, advanced once per observation. Each entry also keeps the dispatch ordinal and `MailRecordKey` (`TurnMailbox.swift:299`) as replay coordinates.

**Labels.** An entry carries a label: a declared name that survives refactors, never the payload's description. Labels that exist today:

| Kind | Label | Where |
|---|---|---|
| Keeper input | `KeeperInputRoute`, 42 cases, `CaseIterable`, with a census | `KeeperMachine.swift:408–412`, `:760` |
| Keeper query | a route census of its own | `KeeperMachine.swift:383–388, 464` |
| Keeper's other entries | `"mail"`, `"abandoned"`, `"lateResult"`, `"query"`, `"waitEnded"` | `KeeperMachine.swift:1250, 1327, 1439, 1834, 3594` |
| Flow link | `FlowLink.label`, unique per definition, under `FlowDefinition.name` | `Flow.swift:439–475, 580`; `FlowBuilder.swift:153–157` |
| Flow seam | instance, generation, link index, filing | `Flow.swift:38–42` |
| Request | the machine's `Key` value (a `TurnKey`; primitives conform too) and a `RequestID` | `Machine.swift:20`; `TurnKey.swift:40, 81–89`; `Turn.swift:156–180` |

**Naming rules:**
1. An input, query or mail label is `<machine>.<route>`. The route comes from a declared `String`-backed, `CaseIterable` enum with a census.
2. A flow link is labelled `<flow>/<link>`. Labels stay descriptive. Whether a rename is a format change is decided when the journal has a persisted format.
3. A request is labelled by its key's case name plus the `RequestID`. A primitive key (`Int`, `String`, allowed by `TurnKey.swift:81–89`) is labelled by its type name, never its value: `<machine>.key.Int#<RequestID>`.
4. Each component is an ASCII identifier; `.` and `/` are the only separators.

**No route today:**
- `AdapterMachine.Input` and `.Mail` (`AdapterMachine.swift:18, 122`) and its queries.
- The `interimAct` bodies (`Flow.swift:270, 292`; `TransportAdapter+Flows.swift:454, 552`, frozen by #1427).
- The flow-access bridges (`TransportAdapter+Flows.swift:45–119, 649`; 16, as the lint counts).
- The keeper-transport bridges: 8 executable `assumeIsolated` calls (`TransportAdapter+LandKeeperTransport.swift:23, 34, 43, 50, 57, 94, 106, 152`).
- The adapter's calls into the keeper (`TransportAdapter.swift:4722, 4774, 4780, 5470, 5501, 5652`), reads included.
- The adapter's `Task {}` callbacks that write its state (`TransportAdapter.swift:703, 2384, 3415, 7277`). Some others coordinate transport closes only (`:2116`, `:5361`; `TransportAdapter+Outbound.swift:293–321`).

The keeper's loops (`.loopsDue`, `.tickDue`; `KeeperMachine.swift:192–208, 804–805, 3015–3034`) do have routes once they re-enter as inputs.

## 2. Outputs, replies, answers

These are separate products, recorded separately:
- **requests**: `Turn.request`, `Turn.swift:156–180`; `MailTurn.swift:53–59`;
- **untracked effects**: `Turn.run`, `Turn.swift:207`;
- **outputs**: `drainProducts` → `flush`, `TurnActor.swift:1113–1120`;
- **caller replies**: `Turn.reply`, `Turn.swift:334`; the replies queue, `TurnActor.swift:1123–1128`;
- **query answers**: `stepAnswer`.

Each one is recorded by its declared case label. Replay verifies the output and reply lists. The comparable request form is an open input from #1533 (its plan's §7), not yet a format.

**Pin now:** every product is a typed case or a request on a typed key, never a closure that does the work.

## 3. The field diff for `@PlainData` models

`@PlainData` generates only the conformance and `_plainDataCheck()` (`PlainData.swift:21–35`). It generates no equality. `@TurnKey` generates `==` and `hash` (`TurnKey.swift:16–26`).

Exact equality can't cover today's shapes:
- `FlowTable` is `PlainData` without `Equatable` or `Hashable` (`KeeperModel.swift:24`, `AdapterMachine.swift:171`, `Flow.swift:986–1004, 3159`). Probe P2 `fieldFallback` is red on it.
- Nested sub-models (`KeeperModel.swift:37–41`; `KeeperMembership.swift:18–45`).
- Enums with payloads (`KeeperPendingItem`, `LandKeeper.swift:3124–3139`).
- Arrays of non-`Equatable` elements (`KeeperModel.swift:53–56`).
- `any FlowValue` payloads (`Flow.swift:935–938, 1128, 3131`).
- Floating-point fields, where `NaN != NaN`.

`Hashable` refines `Equatable`, so a hash can't serve as the fallback for a type without equality.

**Contract:** each field compares to one of three results: `unchanged`, `changed` or `unknown`.
- In DEBUG, the macro generates a structural comparison where the field type supports it, **in this order** (rev 0.3, S8; rev 0.4 extends step 2):
  1. floating-point (`Float`, `Double`, `Float16`) by bit pattern, at every depth (IEEE 754-2008 §5.10 `totalOrder`'s identity; Rust `f64::total_cmp`);
  2. **recursively through the containers** (rev 0.4, Review must 1): `Optional`, `Array`, `ContiguousArray`, `Dictionary` (by key, values recursively) and `Result`, down to their leaves, so a float inside any of them is compared by bits. A `Set` whose element type, or a `Dictionary` whose key type, contains a float at any depth reports `unknown` (rev 0.5, Review must 1): its members are matched by their own hashing and `==`, which read `-0` as `+0` (P5: `Set([Pos(+0)]) == Set([Pos(-0)])` and `[+0: 1] == [-0: 1]` are true). Other sets and keys are compared with their own equality. A participating `@PlainData` declaration is walked field by field, before its own `==`;
  3. any other `Equatable` leaf, with its `==`;
  4. everything else `unknown`.

  Without step 2, `==` on a container compares its floats with `==` again (probe P5): `[+0] == [-0]` is true, so a real write of `-0` inside an array, an optional, a dictionary or a nested struct reads `unchanged`, breaking the contract; and `[nan] == [nan]` is false for separate buffers but true for a shared one, so a live diff (one buffer) and a replay comparison (two) disagree. P5's hand-written walk gives the same answer for both and sees `-0` in every container.
- It marks every other field `unknown`, explicitly.
- A fingerprint is optional and stated as probabilistic.
- `unknown` is never reported as `unchanged`.
- Making equality mandatory would add a constraint to existing declarations, so it isn't required.

The alternatives:
- `Mirror` compared by description can report a false change (P1: two equal `Set`s, `["ended"]`).
- The `SyncEngine` diff works on `StateNodeProtocol` land state, not on turn models (`SyncEngine.swift:35, 665`).

The implementation's first step runs the comparison generator over the real keeper and adapter models and reports the share of fields that come out `unknown`, before the plan claims coverage (§7).

## 4. The cost rule

**Release contract:**
- no capture instructions on a step's path;
- no model copies;
- no journal allocation;
- at most one declared storage reference per core, nil in release.

That reference exists only if mixed-configuration linking needs it: `TurnCore` keeps `stepCase` and `effectCounts` declared in every build for that reason (`TurnCore.swift:426–436`), with their filling under `#if DEBUG` (`:669–682`). The capture calls and all journal code are under `#if DEBUG`.

The alternatives lose:
- A generic sink spreads a type parameter through the `@inlinable` core, and the unspecialized path still pays a witness (`TurnDiagnostics.swift:49`).
- An optional-closure sink (`HoldPoints.swift:44–51`, `TurnTestHooks.swift:19`) is fine for test seams, but costs a 16-byte field per core and a check per step.

The release layout and SIL are checked by a probe when the storage representation exists (§7).

**Two contracts, not one (rev 0.4, S13).** #612's replay capture is a production feature, run-time gated (`LandKeeper.swift:1028`); it stays in release. "Zero in release" applies to the **journal-only** code: labels, the diff, the ring, the dump. So the checks below run in two settings, replay recording off and on: with it off, no capture call on a step's path; with it on, only the replay capture's calls, none of the journal's.

**The release contract, as checks** (rev 0.3, S10; rev 0.4 replaces the layout check). The implementation's first step proves, on the pinned toolchain, in a release build:
- the journal's capture calls are absent from a step's SIL in both settings (a `-emit-sil -O` probe on a core with a journaled machine; `-typecheck` alone skips SIL);
- **the journal's storage is one struct field of the core, and `MemoryLayout` of that struct is at most one reference.** `MemoryLayout<TurnCore<M>>.size` can't serve: `TurnCore` is a final class (`TurnCore.swift:86`), so it is a reference's size whatever the class stores (probe P6: 8 bytes for one stored property and for four). P6 shows the struct check failing when a second field is added (16 > 8);
- a DEBUG consumer links against release-built `SwiftStateTurns` (the mixed-configuration case `TurnCore.swift:426–436` exists for).

**The failure lifecycle** (rev 0.3, S10; rev 0.4: Review should 3, Codex S14). Who holds the journal when something ends, and what each case leaves:
- **a step that traps:** the ring is in the dead process. Out of scope; the test sees the trap.
- **a land failure:** the terminal snapshot is taken **where the terminal entry is enqueued** (`LandKeeper.swift:5557`), before the inline clears that follow it in the same segment (`:5558–5567`): pending inputs dropped, action jobs cancelled, players and membership cleared. A snapshot in the failing step's flush would see the cleared state (probe P7, the source order).
- **a core ended through the keeper's `endCore`:** a keeper operation, not a hook of every `TurnCore`. The keeper hands its core's ring to its host before ending it, so a dump after teardown has it.
- **a core whose actor is released without `endCore`:** its ring goes with it; a harness that wants it keeps a reference to the ring, not the core.
- **a failure before the core is registered** (an initialization that throws): no journal exists; the dump says "no journal" rather than an empty one.
- **a Swift Testing `#expect` failure that doesn't throw through the harness wrapper:** the wrapper never sees it, and `Test` has no public accessor for its recorded issues. The harness ships a suite and test trait built on `.compactMapIssues` (`IssueHandlingTrait`), whose closure sets the scope's flag and returns the issue unchanged; the scope dumps when it ends if the flag is set (rev 0.5, Review must 2). **The link (rev 0.5.1):** the harness binds a fresh synchronized flag in a `@TaskLocal` around its body; the trait's closure reads that binding, marks it and returns the issue unchanged. Child tasks are awaited before the scope ends, so their issues count; a detached task inherits no binding, and an issue after the scope ends is not seen. Probe P12: four parallel cases, each with one issue in its body and one in an awaited child task, each count their own two (`scoped hits=2`), and none reaches the unscoped flag. Probe P11: the closure runs synchronously, so the body's next line already sees the flag. A known issue reaches the closure too (`Issue` has no public `isKnown`), so a passing test with known issues also dumps: an extra dump, never a missed one. A failure after the scope ends gets no dump.

**History, not just a ring:**
- An entry is compact: label, sequence, coordinates, product labels and changed fields. It never holds the typed input. Payloads can hold references or callbacks (`KeeperJoinTypes.swift:38–45`), so a payload is kept only through an explicit retention and redaction rule.
- The dump ring has an entry and a byte budget (default 256 entries). It records its retained range and the count it dropped.
- The first invariant failure and the entries around it are pinned against eviction.
- A test assertion reads a **test-scoped complete stream**, or is evaluated online. An assertion that needs an evicted entry fails as "incomplete history"; it never passes.
- Slot reuse avoids growth, but entries with variable-size product lists still allocate in DEBUG.

## 5. The test API

- **Order and property assertions, not golden journals.** These are illustrative; the adapter declares no such outputs today:
  - `journal.expect(order: "adapter.flip", before: "adapter.joinEnd")`;
  - `journal.expectNone { … }` over the complete test stream.
  
  They complement the synchronisation that establishes an observation happened (gates, completion events). They don't replace it. Reading history can't prove that something has happened yet.
- **Invariants, by when they must hold.**
  - `FlowHarness.violations` checks end-of-run properties (`FlowHarness.swift:181–218`), so a healthy parked flow fails it mid-run (`FlowHarnessTests.swift:297–311`). Probe P2 `activeFlow` is red on that.
  - The keeper's cross-model checks are report-only (`KeeperSubModel.swift:30–48`; `KeeperTestHarness.swift:135–145`).

  | Check | When |
  |---|---|
  | Ended twice; commit-clock reads (D27) | after every applicable step |
  | Referential consistency of live flows, requests and owners | after every applicable step |
  | Active reservations, pending requests, parked waits | reported as live state, not failed |
  | Empty records; released resources; no outstanding work | at an explicit completion or teardown |

  Intermediate diagnostics use `FlowHarness.handOffs` (`FlowHarness.swift:228–279`).
- **A dump on failure.** `HarnessFailure` (`TurnDriver.swift:20`) is a shared error type, not an interception point; its throw sites are independent. The harness entry points wrap their bodies and dump on a thrown failure. A failure after a core's teardown dumps the pinned terminal snapshot (§6); a failure before a core exists dumps "no journal" (§4's lifecycle, rev 0.5: one answer).
- **The precondition's acceptance tests** (#612's journal step, first rows):
  - **Structural replay.** It detects an unconsumed entry, a misplaced entry and a leftover entry. Today a missing take reads as an empty take with no divergence: `TurnCore.swift:662–666` returns `[]` on a key mismatch, `MailReplayTests.swift:1009–1023`, and probe P2 `missingTake` is red. Cases:
    - empty takes before a nonempty take;
    - several mails in one take;
    - boundary mail;
    - trailing mail;
    - `finishReplay()`.
  - **Semantic replay.** It compares state and outputs even when structural replay reports nothing.
  - **The first keeper case** is a mid-step `.landFailure` that stops the final commit (`KeeperMachine.swift:1300–1324`). Its oracle (rev 0.3, S9; reading), all of these, compared between the live run and the replay:
    - the keeper model after every step, by the §3 diff, with no field `changed` and every `unknown` field listed in the test (not silently passed);
    - the ordered product lists of every step (§2): outputs, requests, replies;
    - the live record's terminal record (`LandKeeper.swift:5554–5557`): its failure, which must be present and equal. It carries no state hash (`ReevaluationTickRecord(tickId:landFailure:)` leaves `stateHash` nil, `ActionRecorder.swift:581–583`; probe P7), so the hashes compared are the last committed tick record's (`LandKeeper.swift:6700`) and the initialization record's (`:7549`), recorded with `enableLiveStateHashRecording` on, and **required present, not an unavailable-hash marker, and equal** on both sides: two nils would agree vacuously, and `liveStateHash` returns a marker string when the calculation fails (`LandKeeper.swift:4801–4812`), which `ReevaluationEngine.isUnavailableHash` recognizes (`:626`; rev 0.4, Review should 4; rev 0.5). The fixture has an initialization handler and one committed tick before the failure, since initialization recording is conditional (`LandKeeper.swift:7466–7480`);
    - structural replay clean: every recorded take served at its key, none left over at `finishReplay()`;
    - and a negative control: the same record with the failure mail removed replays to a committed step, and the test sees the difference.
  - **`joinVoided` is a later, harder case.** It is a wake-up, not the decision: callers set their flag before posting, posts coalesce (`KeeperCredits.swift:59–76`), and the consumer re-arms and queues `.joinCallerCancelled` (`KeeperMachine.swift:1313–1315`), whose handler scans the flags (`:1008–1014`). Its replay must record and reproduce the cancellation observations (§1).

## 6. E2E

- **A dump on failure.**
  - The terminal snapshot is captured **before** teardown starts clearing state (`LandKeeper.swift:5554–5567`).
  - It is retained with a bound and redacted.
  - It is retrieved through the authenticated admin routes (`NIOAdminRoutes`).
  - A failing runner fetches it before the server shuts down: an explicit handshake.
  - The trigger is read through `EnvHelpers`.
- **An E2E record replayed as a unit test.**
  - Today: `KeeperReplay` drives `stepTickOnce` directly (`SwiftStateTreeTesting/KeeperReplay.swift:20–35, 41–52`), and `ReevaluationEngine.run` (`ReevaluationEngine.swift:251`) is the engine's entry. Both replay a land's external inputs per turn.
  - Replaying a failed E2E run step by step, adapter included, needs every injected observation of §1. That is #612's redesign.

## 7. Pin now, during B3 (#546) and M1–M4 (#1312)

- [ ] Every new adapter input, query (the mutating ones included), mail, wait end, stale result and abandonment has a declared route with a census, as `KeeperInputRoute` does.
- [ ] Flow link labels stay descriptive and unique per definition.
- [ ] No new `interimAct`, no new bridge or `Task {}` that writes adapter state (#1427's freeze; the lint-turns counts). Each migration PR lists the external observations its path still makes (§1's table).
- [ ] Products are typed: outputs, requests, untracked effects, replies, query answers, timers, follow-ups. No closures that do the work.
- [ ] Mail goes through the core: `TurnActor.post` (`TurnActor.swift:174`), credited `MailCredit.post` (`TurnMailbox.swift:261–278`), the boundary delivery to `handleMail`, and `takeMail`. No side channel.
- [ ] Cross-core calls keep their identity, causality and synchronous answers visible at one site per call.
- [ ] Admission stamps, cancellation observations and the step's clock reading stay inputs, not reads of live state.
- [ ] **Model state is the replay state (rev 0.3, S7; reading).** State that a step reads to decide must be in the `PlainData` model or arrive as an injected observation; never in an actor field beside the model, which replay can't rebuild. Each migration PR names the actor fields its path still reads and which later step moves them (for the adapter: the attempt records, the waiters, the ended sets). Until then, the path is listed as "not replayable" in #612's census.
- [ ] Advisory, not a gate: new model field types are `Equatable` where it costs nothing.
- [ ] Note: M3's flow waits for B3 to move the five records into model state (`2026-12-14-m3-land-failure-on-core.md:7–9`). The journal adds no requirement there.

The implementation's first step (with #612):
- the release layout and SIL probe (§4);
- the field-comparison census over the real models (§3);
- the precondition's acceptance tests (§5).

## 8. Open questions

1. A machine and core identity that survives destruction and re-creation (keys for a merged dump).
2. One merged stream across the keeper, adapter and router, ordered by what? The per-core sequences plus the cross-core call records (§1) give a partial order. Is that enough, or is a shared clock needed?
3. The retention and redaction rule for payloads (§4).
4. Whether a structural-replay divergence fails the replay at once or is collected.
5. The default ring budget, in entries and bytes.

## Probes

- `Notes/plans/probes/2026-12-14-turn-journal/P1-field-diff.swift`: a generated per-field `!=` and a `Mirror` comparison by description name the same changed fields on a real change. `Mirror` reports two equal `Set`s as changed (`["ended"]`); the generated form reports none. Swift 6.4.2; the output varies with the hash seed.
- `Notes/plans/probes/2026-12-14-turn-journal/P2-review-counterexamples.md`: four opt-in test counterexamples against rev 0.1 (Codex on #1568), all red as predicted: two mail steps share an ordinal (§1), a deleted take raises no divergence (§5), `FlowHarness.violations` fails a healthy parked flow (§5), and `FlowTable` has neither equality nor hash (§3).

- `Notes/plans/probes/2026-12-14-turn-journal/P3-gate-return-position.md` (rev 0.3, M5): an opt-in test runs the same inputs with only a follow-up gate's return placed before or after the key's `.end`; the follow-up runs in one order and not in the other, so the gate's return position is injected (§1).
- `Notes/plans/probes/2026-12-14-turn-journal/P4-float-precedence.swift` (rev 0.3, S8): two NaNs are `==`-unequal and bit-equal, a synthesized `==` on a struct holding one is false while a structural bit comparison is equal, and `+0`/`-0` are `==`-equal with different bits; this is the comparison order in §3.

- `Notes/plans/probes/2026-12-14-turn-journal/P12-tasklocal-scope.md` (rev 0.5.1, Review should 1; run by Review on a Mac mini, Swift 6.4.3): a `@TaskLocal` flag bound in the body reaches the `.compactMapIssues` closure for the body's and an awaited child task's issues, per case, in parallel (§4's lifecycle).
- `Notes/plans/probes/2026-12-14-turn-journal/P11-issue-trait.md` (rev 0.5, Review must 2): a `.compactMapIssues` trait's closure runs synchronously on a non-throwing `#expect` failure (the body's next line sees the flag) and on a known issue (§4's lifecycle).
- `Notes/plans/probes/2026-12-14-turn-journal/P5-container-floats.swift` (rev 0.4, Review must 1; rev 0.5 adds `Set([Pos(+0)]) == Set([Pos(-0)])`, `Set([+0.0]) == Set([-0.0])` and `[+0: 1] == [-0: 1]`, all true, so such sets and keys are `unknown`): `==` on `Optional`, `Array`, `Dictionary` and `[Pos]` reads `+0`/`-0` as equal and NaN as unequal (equal for a shared array buffer); a hand-written walk to the float leaves by bits gives the same answer for shared and separate storage and sees `-0` in every container (§3, step 2).
- `Notes/plans/probes/2026-12-14-turn-journal/P6-layout-check.swift` (rev 0.4, Review must 2): `MemoryLayout` of a final class is 8 bytes for one stored property and for four, so it can't check the core; `MemoryLayout` of a one-field storage struct is 8, and 16 once a second field is added, so that check fails on growth (§4).
- `Notes/plans/probes/2026-12-14-turn-journal/P7-terminal-record.md` (rev 0.4, Review shoulds 3 and 4): the source order of the failing segment (terminal entry at `LandKeeper.swift:5557`, then the inline clears `:5558–5567`) and the terminal entry's nil `stateHash`, with the keeper's hash sources (§4, §5).
- `Notes/plans/probes/2026-12-14-turn-journal/P8-host-reads.md` (rev 0.4, Codex S12): the census of clock and flag reads outside the step's sampled clock, classed injected, diagnostic or test-only (§1).
- `Notes/plans/probes/2026-12-14-turn-journal/P9-continuation-position.md` (rev 0.4, Codex M6): red, `early: 1`, `late: 0`: the continuation job's position changes whether an `.afterBatch` follow-up runs (§1).
- `Notes/plans/probes/2026-12-14-turn-journal/P10-withdraw-while-parked.md` (rev 0.4, Codex M7): red, `kept: stepped`, `withdrawn: not stepped`: the withdraw token is read at release (§1).

## Pull requests

Pull requests: none — a design note. The checklist in §7 rides on the B3 and M1–M4 pull requests that touch each item. The journal itself, and its first-step probes and tests, are planned with #612's redesign.
