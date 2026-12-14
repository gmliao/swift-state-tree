# A DEBUG-only turn journal on the replay recorder's capture path (#612)

Status: rev 0.1 (Review on rev 0: no must; the mail precondition and its acceptance test are added, §0 and §5). Rev 0, design note only. Input: the maintainer's design comment on #612 (2026-12-14). The implementation comes with #612's redesign, after the adapter's paths are all on turns (#546 B3, #1312 M1–M4). This note fixes what those migrations must keep, so the journal needs no rework later.

Line numbers are at `origin/main` 5ad807b09.

## 0. The premise

A step is synchronous and deterministic, and every change to a core's model comes from an input. The input stream is therefore the full history. A journal is that stream made readable. It must use the **same capture point** as the replay recorder. With two interceptors, an input the journal sees and the recorder misses would be a hole in replay that nothing flags.

Today the two layers don't share a capture point.

- **Where the replay recorder captures.** It captures in the land keeper's apply paths, not at the core's step entry:
  - lifecycle events at `LandKeeper.swift:6146–6160`;
  - actions, client events, server inputs and lifecycle items at `:6304`, `:6356`, `:6417`, `:6444`;
  - the tick record at `:6786`/`:6794`, submitted through `recorder.recordTick` at `:5600`/`:5617`.
- **What it captures.** The unit is the *tick* (`ReevaluationTickRecord`, `ActionRecorder.swift:711`). It holds the external inputs by sequence, plus hashes and outputs. It has no per-step entries, no flow links and no mail.
- **What the core already has at its step entry.** Every step enters through `TurnCore.step`/`stepStale`/`stepAbandoned`/`stepMail`/`stepAnswer` (`TurnCore.swift:710–744`). Each one calls `noteDispatch` (`:642`, the step ordinal) and `enterStep` (`:676`).
  - In DEBUG, `enterStep` records the input's case name, parsed from `String(describing:)` (`:680–682`, `:696`).
  - Mail has a recording hook, `onMailTaken` (`TurnCore.swift:419`, called at `Turn.swift:46` and `TurnActor.swift:300`), with a replay side (`replayMail`, `:623`; `onReplayDivergence`, `:425`).
  - Nothing outside `SwiftStateTurns` sets `onMailTaken`: **keeper mail is recorded by nobody today.**
  - Rev 0.1 (Review): this is not a live replay gap. `replayMail` has no production caller either: reevaluation keepers still replay as keeper actor code (#612). The live record is per turn, and a posted failure shows as the terminal record.
  - It is instead a **named precondition of #612's journal step: mail is captured, and replayed, at the core** (`onMailTaken`, `replayMail`) before the journal relies on the step-level record. Its acceptance test is in §5.

**Decision proposed:**
- One capture point at the core's step entry and exit, owned by `SwiftStateTurns`.
- The replay record is the projection of that capture onto *external* inputs. It is a production feature, gated at run time as today (`LandKeeper.swift:1028`).
- The journal is the DEBUG-only projection of the same capture: every input, the link, the outputs, and a field diff.
- The keeper's apply-path capture moves onto the core's capture in #612's redesign. It is not duplicated.

## 1. The input record: a typed value with a stable label

A journal entry's input is the machine's own `Input` value, which is typed. It also carries a **label**: a `StaticString`-like name that survives refactors and payload changes. The label is never parsed from `String(describing:)`. That parse is the DEBUG `caseName` at `TurnCore.swift:696`, which changes whenever a payload's description changes.

Labels that exist today:

| Input kind | Label today | Where |
|---|---|---|
| Keeper input | `KeeperInputRoute` raw value, about 42 cases, `CaseIterable`, with a census of routed and deferred routes | `KeeperMachine.swift:408–412`, used at `:760` |
| Other keeper entries | the strings `"mail"`, `"abandoned"`, `"lateResult"`, `"query"`, `"waitEnded"` | `KeeperMachine.swift:1250, 1327, 1439, 1834, 3594` |
| Flow link | `FlowLink.label: String`, unique within a flow (the builder refuses duplicates), inside `FlowDefinition.name` | `Flow.swift:439–471`, `:580`; `FlowBuilder.swift:157` |
| Flow instance | `FlowInstanceID`, printed as `f<raw>` | `Flow.swift:21` |
| Request | the machine's `Key` value (a user enum, `TurnKey`: `PlainData`, `Hashable`) and a `RequestID` from a counter | `Machine.swift:20`, `TurnKey.swift:40`, `Turn.swift:156–180`; `KeeperKey` at `KeeperMachine.swift:12` |
| Mail record | `MailRecordKey.before(step:index:)` / `.inside(step:take:)`: a position, not a name | `TurnMailbox.swift:299` |

**Naming rules (pin now):**
1. An input's label is `<machine>.<route>`, and the route comes from a declared `String`-backed, `CaseIterable` enum with a census, as `KeeperInputRoute` does. Never a parsed description.
2. A flow link's label is `<flow name>/<link label>`, and the pair is unique. A rename is a journal-format change, the same as a record-version bump (`ActionRecorder.swift:236–286`).
3. A mail's label is `<machine>.mail.<case>`, taken from a declared route like inputs. Its position (`MailRecordKey`) is replay's key, not its name.
4. A request is labelled by its key's case name (declared, as in rule 1) plus the `RequestID`. A key's payload is data, not part of the label.
5. Labels are ASCII identifiers, with no spaces or payload text, so an assertion can match them literally.

**Inputs with no stable label today** (each one is a hole for replay too):
- **The adapter machine's inputs and mail.** `AdapterMachine.Input` (`AdapterMachine.swift:18`) and `AdapterMachine.Mail` (`:122`) have no route enum like `KeeperInputRoute`. A step is named only by DEBUG `caseName`.
- **`interimAct` bodies.** Host code runs from a flow worker outside the model's turns (`Flow.swift:270, 292`), at `TransportAdapter+Flows.swift:454` (`joinEndDecide`) and `:552` (`joinStartAct`). Their fence is the `FlowSeam` (instance, generation, link index), not a label. The act count is frozen (#1427).
- **`assumeIsolated` bridges** into adapter state from flow links and the keeper transport:
  - `TransportAdapter+Flows.swift`: 16, at `:45–119` and `:649`;
  - `TransportAdapter+LandKeeperTransport.swift`: 10, at `:23–152`;
  - `TransportAdapter.swift`: 6, at `:4722, 4774, 4780, 5470, 5501, 5652`.
- **Adapter `Task {}` callbacks that change adapter state:**
  - `startInboundDrain` (`TransportAdapter.swift:703`), `closeSessionDetached` (`:2116, 2123`) and the join waiter's timeout (`:2384`);
  - the join start's completion (`:3415`), `endAndCloseSession` (`:5361`) and `trackActionResponse` (`:7277`);
  - the outbound deadlines (`TransportAdapter+Outbound.swift:295, 312, 316`).
- **Keeper timers and tasks.** The tick and sync loops (`LandKeeper.swift:2562`, `:3046`), the destroy timer (`:7910, 7930`) and `makeJoin`'s task (`:1651`). These get a route once they re-enter as a `KeeperInput` (`tickDue`, `syncDue`, `destroyTimerFired`). The work they do *before* re-entering is not an input.
- **Keeper mail** (`KeeperMail`, `KeeperMachine.swift:707`: `landFailure`, `landFailureSubmitted`, `joinVoided`, `landFailureClaimed`). It has a positional record key but is neither recorded nor labelled.

## 2. Outputs: requests issued and effects

What a step issues is already typed:
- `Turn.request(_:for:holding:)` / `request(_:for:deadline:)` (`Turn.swift:156, 163`) store a `RequestRecord(key:hold:untilRetire:hasDeadline:)` and append a `PendingEffect` (`Turn.swift:178–180`);
- `MailTurn` mirrors this (`MailTurn.swift:53, 59`);
- outputs leave through `drainProducts()` → `flush(outputs)` (`TurnActor.swift:1113–1120`).

A journal entry records, per step:
- the requests issued (key label, `RequestID`, deadline yes/no, hold);
- the requests retired, and the answers taken (`stepAnswer`);
- the `Output` values flushed, by declared case label (rule 1 applied to outputs).

Replay must verify the same list ("the step produced these outputs"). That is #1533's comparable request, §7 of `2026-12-14-turn-execution-domain.md`. Recording it here and comparing it there is one mechanism, not two.

**Pin now:** an output is a typed `Output` case or a request on a typed key, never a closure that does the work. A closure output can't be recorded, compared or labelled.

## 3. A state diff for `@PlainData` models

`@PlainData` generates only the conformance and a compile-time `_plainDataCheck()` (`PlainData.swift:34`; `PlainDataExtension.swift`). It generates no `Equatable` and no diff. Only `@TurnKey` generates `==` and `hash` (`TurnKey.swift:15`). The model is a value type: `TurnCore.init` traps on a class (`TurnCore.swift:481–483`), and classes, closures and `Any` are refused at any depth (`PlainData.swift:5–9`, `:79–110`).

Options:

| Option | What it reports | Cost (DEBUG only) | Verdict |
|---|---|---|---|
| **(a) Macro-generated per-field compare.** In DEBUG, `@PlainData` also emits `_journalChangedFields(from:) -> [StaticString]`, one `!=` per stored property, recursing into `@SubModel` fields | exact top-level and sub-model field names; no false positives | a copy of the model before each step (copy-on-write, so the price is one copy of each collection the step mutates) plus one `==` per field; requires `Equatable` field types | **recommended** |
| (b) `Mirror` reflection compared by description, as `KeeperModel.subModelReport` reads sub-models (`KeeperSubModel.swift:89–98`) | field names, but **false changes**: P1 shows two equal `Set`s reported as changed | a description string per field per step, so allocation scales with the model's size | rejected |
| (c) `SyncEngine` diff (`SyncEngine.swift:35`, `computeDiff` `:665`; per-table `diff` at `SyncTables.swift:488…`) | path-level patches | works on `StateNodeProtocol` land state, not on `PlainData` turn models | doesn't apply |
| (d) A whole-model hash per step | only "changed" or "unchanged" | one hash per step | a cheap fallback for a field that isn't `Equatable` |

Under (a), a field whose type isn't `Equatable` is reported as `changed?` through (d)'s hash of that field, or the macro can require the conformance in DEBUG (open question 1). The diff is field names only, not values. A value dump is a separate, explicit call on a failure (§5), because values are large and the ring buffer must stay small.

## 4. The cost rule: zero in release

**Choice: `#if DEBUG` around the journal's capture calls and its storage access, with the storage itself declared in every build.** This is the precedent `TurnCore` already follows for `stepCase` and `effectCounts`: the fields stay in every build so that inlined code compiled in another configuration still links, and only their filling is under `#if DEBUG` (`TurnCore.swift:426–436`, `:669`, `:680`).

The alternatives, and why they lose:
- **A generic sink with a no-op specialization.** The core is generic over `M` and largely `@inlinable` (`TurnCore.swift:676`). A sink type parameter would spread through every generic signature. Unspecialized calls across modules (the global unspecialized-step hook, `TurnDiagnostics.swift:49`) would still pay a witness call.
- **A no-op sink behind an optional closure.** This is the `HoldPoints` and `TurnTestHooks` model: always compiled, with one nil check per site (`HoldPoints.swift:44–51`, `TurnTestHooks.swift:19`). That is fine for test seams. A journal, though, runs at every step and copies the model for its diff, and that copy must not exist in release at all.

The replay record's capture stays run-time gated in every build, since live recording is a production feature. Only the journal's projection, with its labels, diffs and ring buffer, is DEBUG.

**Ring buffer:**
- a fixed capacity per core (default 256 entries, settable by a test);
- entries are values (label, ordinal, outputs, changed fields), never references to the model;
- overwriting the oldest entry allocates nothing after warm-up;
- the step ordinal (`noteDispatch`, `TurnCore.swift:642`) is the entry's sequence, so a dump shows gaps when entries were overwritten.

## 5. The test API

- **Order and property assertions, not golden journals.** A golden journal breaks on every internal refactor. Assertions name only what a test means:
  - `journal.expect(order: "adapter.flip", before: "adapter.joinEnd", for: session)`;
  - `journal.expectNone { $0.output == "adapter.answerJoinEnd" && $0.answer == .nil }`: #1564's "no step answered nil after the flip".
  These can replace some `ForTesting` accessors, `EventLog` waits and polls (446 `ForTesting` declarations today, `scripts/fortesting-baseline.txt`; 77 wall-clock hits, `scripts/wall-clock-baseline.txt`). A journal assertion is a read of what already happened, so it needs no wall-clock wait.
- **A dump on test failure.** The harnesses already fail through one path: `HarnessFailure` (`TurnDriver.swift:20`; `KeeperTestHarness.swift:109, 150, 252–254, 335, 352, 399, 521, 524`). That path appends the ring buffer's last N entries. A failure from a bare `#expect` outside a harness gets a dump only through an explicit `journal.dumpOnIssue()` scope (open question 3).
- **Per-step invariant checks.** The keeper already checks its sub-model invariants after every entry: each `handle` defers `reportSubModels(turn.behavior, route: input.routeName)` (`KeeperMachine.swift:760`), and the harness installs `onSubModelReport` (`KeeperTestHarness.swift:133–146`; `KeeperSubModel.swift:25`, X1/X2 at `:60–85`). That report is the journal entry's invariant column. Generalised:
  - the journal runs a machine's model invariants after each journaled step;
  - `FlowHarness.violations(after:…)` (`FlowHarness.swift:198`), which today checks after a whole run, runs per step on the journal (its `endedTwice`, `records`, `inFlight`, `unreleased` and `lostWaits` checks).
  A violation then names the step that caused it, not the end of the run.

- **The mail precondition's acceptance test** (rev 0.1, Review). A mail taken in the middle of a step, which changes the turn being recorded, appears in the record and replays to the same turn.
  - Case: a keeper join whose entry is inserted, then voided by a `joinVoided` mail taken inside the same step (`KeeperMail`, `KeeperMachine.swift:707`; the take at `Turn.swift:40–46`).
  - Expect:
    - the record holds the mail at its `MailRecordKey.inside(step:take:)` position (`TurnMailbox.swift:299`);
    - replaying the record through `replayMail` (`TurnCore.swift:623`) gives the same model and outputs, with no `onReplayDivergence` (`:425`);
    - removing the mail from the record makes replay diverge (the test's own red case).
  - It needs a keeper harness and the core's mail hooks, a package build rather than a one-file probe, so it is written with #612's journal step as that step's first row.

## 6. E2E

- **A dump on failure.** A DEBUG server writes, when the E2E runner fails or the server sees a fatal land failure:
  - the journal ring of each live core;
  - the replay record of the land (the `.sstr` log, `ReevaluationRecordLog.swift:25–57`).

  The trigger is an env flag, read through `EnvHelpers` per CLAUDE.md, plus the existing admin route family (`NIOAdminRoutes`). A release server has no journal to dump, and its record is the existing feature.
- **An E2E input record replayed as a unit test.** The building block exists for tick-level records: `KeeperReplay.replay/step` (`SwiftStateTreeTesting/KeeperReplay.swift:20, 41`) over `stepTickOnce`. The engine is `ReevaluationEngine.run` (`ReevaluationEngine.swift:251`).
  - Replaying a failed E2E run *as a unit test* needs the step-level input record: every input of every core, keeper mail and adapter inputs included. Today's record has only the land's external inputs per tick, and keeper mail isn't recorded (§0).
  - That is exactly #612's redesign: replay as a generic `SwiftStateTurns` facility over the core's own capture, with reevaluation keepers on turns. Until #612, an E2E failure gives a dump (useful for reading) and a tick-level replay of the land's external inputs, not of the adapter.

## 7. Pin now, during B3 (#546) and M1–M4 (#1312)

- [ ] Every new adapter input or mail is an `AdapterMachine.Input` / `.Mail` case with a declared route in a `String`-backed, `CaseIterable` enum and a census, as `KeeperInputRoute` has (`KeeperMachine.swift:408–412`). Rule 1.
- [ ] Flow link labels name the decision, not the code location, and are treated as format: a rename is noted in the PR, like a record-version bump.
- [ ] No new `interimAct` (#1427's freeze holds), no new `assumeIsolated` bridge that writes adapter state, and no new `Task {}` that writes adapter state. Each is an unlabelled input (§1). The lint ratchets already count them (`assumeIsolated` and `Task {` counts in `lint-turns`).
- [ ] Outputs are typed `Output` cases or requests on typed keys, never closures (§2).
- [ ] New adapter state lives in the `PlainData` model, not in actor fields beside it. A field outside the model is invisible to replay and to the journal's diff. M3 moves five records into model state (`2026-12-14-m3-land-failure-on-core.md`).
- [ ] New model field types are `Equatable` where it costs nothing, so §3 (a) needs no fallback for them.
- [ ] Keeper mail and adapter mail are posted through `post` (`TurnMailbox.swift:278`) and taken through `takeMail` (`Turn.swift:40`), never read through a side channel, so `onMailTaken` sees them.

## 8. Open questions

1. §3: does `@PlainData` require `Equatable` fields in DEBUG (a compile error), or fall back to a per-field hash with a `changed?` mark?
2. Where does the label enum live for the adapter: generated from `Input` by a macro (a `@Routes` attribute), or hand-written with a census like the keeper's?
3. §5: Swift Testing has no "on failure" callback. Is the dump harness-only (`HarnessFailure`), or do we add a scope trait that dumps when the test recorded an issue?
4. Several cores (keeper, adapter, router) run in one test. Is the journal one merged ring ordered by a shared sequence, or one ring per core joined at dump time? A merged order is what "A flips, then the transport removes the connection" needs. The turn execution domain (#1533) may give a shared ordinal.
5. Is the journal's capture point the same function as replay's record call (the projection is a filter), or two calls at one site? The first guarantees "no input the recorder misses"; the second is simpler to gate.
6. Ring capacity and entry size: fixed per core, or bounded by bytes?

## Probes

- `Notes/plans/probes/2026-12-14-turn-journal/P1-field-diff.swift`: a generated per-field `!=` and a `Mirror` comparison by description name the same changed fields on a real change, but `Mirror` reports two equal `Set`s as changed (`["ended"]`) while the generated form reports none. This supports §3's choice of (a) over (b). Swift 6.4.2, macOS; the output varies with the hash seed.

Probes: none — rev 0.1 adds a precondition and its acceptance test, and makes no new claim about code behaviour: the precondition restates Review's reading of `TurnCore.swift:419, 623` and `LandKeeper.swift:1028`, which §0 already cites, and its acceptance test is the first row of #612's journal step (§5).

## Pull requests

Pull requests: none — a design note. The checklist in §7 rides on the B3 and M1–M4 pull requests that touch each item. The journal itself is planned with #612's redesign, after the adapter's paths are on turns.
