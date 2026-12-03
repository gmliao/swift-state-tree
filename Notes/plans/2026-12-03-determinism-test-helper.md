# A determinism test helper for land authors (#854)

Rev 3. Rev 2 was GO (Review, 2026-12-03, no must-fix); rev 3 folds in its five shoulds and its nits, listed in § Rev 3: what changed. Review re-checks only those deltas.

Line numbers are at main 885aca4b; every cite was rechecked there and is unchanged from ce1ec25b.

## Goal

A land author writes one call in a unit test, with no server:

```swift
try await DeterminismCheck.run(MyLand.definition, initialState: MyState(), script: script, ticks: 600)
```

The issue sketched `assertDeterministic(MyLand.self, inputs:ticks:)`. This plan uses a throwing `run` instead of an `assert…` name, because the helper links no test framework (D2).

It fails, naming the first diverging tick and that tick's inputs, when the land's handlers aren't deterministic. The issue's three test lands must fail it: `Date()` in a handler, an unordered `Dictionary` walk, and a non-read-only service in a handler.

## Prior work consulted

- `Notes/solutions/2026-11-07-encoded-bytes-vary-with-per-process-hash-order.md`: Swift seeds hashing per process, and `SWIFT_DETERMINISTIC_HASHING=1` removes that variation. CI deliberately doesn't set it (`Notes/plans/2026-11-24-determinism-lint.md`), and `scripts/record-differential-goldens.sh` refuses to run under it. The helper follows the same rule; see D4.
- `Notes/solutions/2026-11-25-a-handler-replay-does-not-repeat-must-not-move-replayed-state.md`: state that replay reproduces must be written only by handlers that replay repeats. This is the property the helper checks from outside.
- `Notes/solutions/2026-11-21-a-live-only-predicate-widened-on-a-shared-path-changes-replay.md`: live and replay share functions, so a live-only change can move replay. That is a framework bug, and #612's `TurnComparator` is the place to catch it. This helper checks the author's handlers, not the framework's replay path (D1).

## The fronts: what the helper calls, and why it survives #612

#612 (replay on the turn core, parked at rev 4) deletes the re-evaluation keeper's non-turn replay path:
- `LandMode.reevaluation` and `ReevaluationOutputMode`;
- the replay pull in `runTick`;
- `replayInitializeBeforeTickZero`;
- `ReplayFields` and `setReplayPassObserver`;
- `ReevaluationEngine.run` (replaced by `ReplayRun` + `TurnComparator`);
- `ConcreteReevaluationRunner` and `ReevaluationRunnerProtocol` (S5);
- the per-tick getters of `ReevaluationSource` (replaced by `RecordCursor`);
- `GenericReplayLand`.

It also moves the record format from 3.7 to 4.0 (S1). K2 (#700) keeps `LandKeeper<State>` as the public facade ("`ReplayLandOwner` is temporary: #612 deletes it, and the facade stays", K2 plan). At 4d-5 the live keeper moves onto `LiveLandTurns`/`TurnCore` behind the same methods.

So the helper uses **only the live keeper's facade** and none of the above:

| Call | Where (main ce1ec25b) | Access | Why it survives #612 and K2 |
|---|---|---|---|
| `LandKeeper.init(definition:initialState:services:autoStartLoops: false, landID:)`, and `init(land:resolverServices:…)` | `LandKeeper.swift:1079`, `:1118` | public | The facade's live constructor; `mode` keeps its default `.live`. #612 removes the `mode:`/`reevaluation*` parameters, which the helper doesn't pass. |
| `initialize()` (added by #1006: `awaitInitialization` that throws the initialization's error) | beside `awaitInitialization`, `:1308` | package | A facade method; the helper target is in this package. |
| `join(playerID:clientID:sessionID:services:)`, `leave(playerID:clientID:sessionID:)` | `:1865`, `:2749` | public | Facade input methods. Live keepers already route through the turn (`routesThroughTurn`, #546 L2d), and 4d-5 reroutes them onto the core. |
| `submitAction` (package), `handleClientEvent`, `submitServerInput` | `submitAction`'s intake; `:3046`, `:3096` | package, public | Same. As implemented (#1006), actions go through `submitAction`, not `handleActionEnvelope`: an action with resolvers returns at intake instead of waiting for a tick the driver hasn't stepped. |
| `waitForActionJobs()` (added by #1006) | beside `waitForActionJobsForTesting` | package | Observation only; the driver calls it after each action. |
| `ReevaluationSchemaFingerprint.compute(for:)` (#1006 r1) | `SchemaGen/SchemaFingerprint.swift:62` | public | The trace's schema part. #612's Q7 renames the `Reevaluation*` names; the helper follows the rename. |
| `stepTickOnce()` | `:3323` | public | The manual tick for `autoStartLoops: false`. On the core this becomes `.tickDue` through the facade. |
| `currentState()` | `:1613` | public | Facade query. |
| `fullStateSnapshot()` on the state | `StateNodeProtocol.swift:154` | public | A requirement of every state node, written by `@StateNodeBuilder`. #612 and K2 don't touch the state-tree layer. |
| `DeterministicHash.fnv1a64(_:)`, `toHex64(_:)` | `Core/DeterministicHash.swift:27`, `:129` | public | Used by the helper to hash the snapshot's sorted-keys JSON, the same definition as today's full-state hash. |

The helper computes the hash itself, from those two. It doesn't call `ReevaluationEngine.calculateStateHash`: the #612 plan's §4 deletes `ReevaluationEngine` at S2 ("Replaced by `ReplayRun` and `TurnComparator`"). Its Q7 moves the `Reevaluation*` names too. The per-tick compare is `StateSnapshot` equality (`Equatable`); the hash is only for the report and the trace file (D5). As implemented (#1006 r1), the compare is the snapshots' canonical encoding (sorted keys, NaN and the infinities as strings), so NaN compares equal to NaN, as `SyncLeafWritable.syncLeafSame` does.

Not called:
- the recorder (`enableLiveStateHashRecording`, `ReevaluationRecorder`, `setMetadata`), because its format and header change in #612 S1;
- anything on `ReevaluationEngine` (`run`, `calculateStateHash`) and the `.reevaluation` mode;
- `ReevaluationSource` and its file readers;
- any `*ForTesting` method or `KeeperCoreHarness`, which are internal and rewritten in K2 4g.

**Timing.** The issue says "best done after #700". Since the helper uses only the facade, it can land before 4d-5. It then becomes a regression check for the cutover: the same script must give the same hashes before and after. It touches no file that K2's PR 2 (#1004) touches. Its files are a new target, one `Package.swift` product, docs, and the facade's `awaitInitialization` (read, not changed).

## Decisions

### D1. Compare two live runs in lockstep, not a record with its replay (v1)

The helper builds two live keepers, **A** and **B**, for the same definition, initial state, land ID and services. It applies each script step to both. After every tick it compares `A.currentState().fullStateSnapshot()` with B's, and stops at the first tick that differs. After A and B are released, a third keeper **C** runs the same script alone, and its per-tick snapshots are compared with A's recorded hashes. One A/B/C round is a **session**. `run` repeats sessions (`sessions:`) and fails at the first diverging one. C stays (Review, Q4). The default number of sessions is chosen in the implementation PR from a measured 600-tick debug run. Review leans to `sessions: 1`, with the parameter documented for authors who want more.

- **Lockstep matters, and C covers the other platform.** In lockstep, both keepers stay alive and step in turn. Without `SWIFT_DETERMINISTIC_HASHING`, a dictionary's per-instance seed comes from its storage address, so the two arrangements catch different cases, and the rates differ by platform (P1, P1-Linux):

  | Flaw (default hashing, 20 sessions per process) | macOS 6.4.2, lockstep | macOS, run then release | Linux 6.4.3, lockstep | Linux, run then release |
  |---|---|---|---|---|
  | state-dictionary walk | 20/20 (two processes) | 0/20 | 14, 20, 18 /20 (three processes) | 4, 13, 9 /20 |
  | handler-local dictionary walk | 0/20 | 0/20 | 1, 0, 0 /20 | 14, 13, 12 /20 |

  On macOS a freed run's storage is reused by the next run, so the next run walks the same order: 5 in 1000 differ in P6. On Linux P6 gave 0 in 1000 for that row, but the keeper-level run-then-release rows above caught 4–14 of 20. A and B in lockstep catch most state-dictionary cases on both platforms; C adds the run-then-release cases, which on Linux are most of the handler-local ones.
- **In one process this class is caught only with some probability.** No arrangement above reached 20/20 in every process on Linux, and the handler-local walk is never caught in-process on macOS. Repeating sessions raises the rate, but the helper doesn't claim it catches the class in one run. The check that does is across processes: D5's trace file. `Date()` and a shared stateful service are caught every time (20/20, both arrangements, both platforms).
- **Why not record and replay (the issue's steps 1–2).** Today's replay is `ReevaluationEngine.run` on the `.reevaluation` keeper, which is exactly the path #612 deletes, and it reads only a record file (3.x). A public helper built on it would freeze that path or break at #612. The handler nondeterminism the issue lists diverges between two live runs as it would between a run and its replay: both runs execute the same handlers on the same inputs. P1 shows `Date()` and a stateful service at 20 of 20, both arrangements. What a replay leg adds is a check of the framework's replay path, which is #612's `TurnComparator`. **Follow-up:** once #612 S2 lands `ReplayRun`, add a `replay: true` leg that records A and replays it, as a new issue.
- **Same seed.** Both keepers get the same land ID, so `ctx.random` starts from the same seed (`DeterministicSeed.fromLandID`, `LandKeeper.swift:1178`). A test that registers `DeterministicRngService` gets that seed in both.

### D2. Where it lives: a separate library product, `SwiftStateTreeTesting`

Recommendation: a new target `Sources/SwiftStateTreeTesting/` and a library product of the same name. It depends only on `SwiftStateTree`. A land author adds it to a **test** target: `.product(name: "SwiftStateTreeTesting", package: "swift-state-tree")`.

- It is in the same package, so it can call `package` methods such as `awaitInitialization()` without making them public.
- It stays out of server binaries, which `@_spi` in the core module wouldn't do (the code would ship in `SwiftStateTree`).
- An adopter writes a plain `import SwiftStateTreeTesting`, not `@_spi(Testing) import SwiftStateTree`. Today's only `Testing` SPI is `init(fixed:)` at `Land/Types.swift:65`.
- **It imports neither `Testing` nor `XCTest`.** The check throws `DeterminismFailure` (an `Error` with a readable `description`), and a thrown error fails a test under either framework. So the product needs no test framework at link time.

Rejected: putting it in the core behind `@_spi(Testing)`. The SPI is still linked into every server, and the import spelling is unstable.

### D3. Scripted inputs: a value list, not the record format

```swift
let script: [DeterminismStep] = [
    .join("p1"),
    .action("p1", Bump(tag: "a")),       // any ActionPayload
    .ticks(10),
    .event("p1", Ping()),                // any ClientEventPayload
    .serverInput(Spawn(kind: .slime)),   // any ServerInputPayload
    .leave("p1"),
    .ticks(590),
]
```

`DeterminismStep` is an enum with typed static constructors. Steps between two `.ticks` apply before the next tick, in order; `.ticks(n)` steps n ticks and compares after each. A player string becomes `PlayerID`, and the helper derives `ClientID` and `SessionID` from it.

Rejected: the record's input format (`ReevaluationRecordedAction` and the other recorded types, format 3.7). #612 S1 moves it to 4.0, and Q7 may rename the `Reevaluation*` types, so a public test API on it would block #612. **Follow-up** after #612: `DeterminismStep.from(record:)`, so a session recorded in production can be checked.

### D4. Resolvers run live in both runs, on the services the test gives

Recommendation: both runs execute resolvers live, with the services value the test passes. Both runs get the **same instances**, not a factory.

- A resolver is the sanctioned way in for outside data. In a unit test its services are stubs, as in any other test of the land, so their outputs repeat. The helper documents this: a resolver whose service reads the clock or the network fails the check, and the fix is a stub in the test.
- Shared instances are what make a non-read-only service fail. In P1 a counter service shared by A and B diverged in 20 of 20 sessions. A factory that built fresh instances per run would hide it.
- Rejected for v1: recording A's resolver outputs and feeding them to B. The live keeper has no injection point for that; only the replay path does, and that path changes with #612 (`.recorded(RecordedResolverOutput)` in `replayedResolverOutputs`, `LandKeeper.swift:1419`). It comes with the replay leg (D1's follow-up).

### D5. The hash-seed option: no child process; refuse deterministic hashing; an optional trace file

The issue proposes running the session again in a child process "with `SWIFT_DETERMINISTIC_HASHING` unset vs set". The probes change that:

- **Setting it hides the class.** With `SWIFT_DETERMINISTIC_HASHING=1`, the lockstep state-dictionary walk diverged 0 of 20 (P1, deterministic-hashing run). So the helper **throws at once** when the variable is set, as `record-differential-goldens.sh` does: "SWIFT_DETERMINISTIC_HASHING is set; it would hide a hash-order dependency".
- **A handler-local dictionary is caught in one process only sometimes.** A dictionary built and walked inside one handler call, and freed at its end, diverged 0 of 20 in both arrangements on macOS (P1): A and B take turns, so B's temporary storage reuses A's address. On Linux, lockstep caught it 0–1 of 20 and run-then-release 12–14 of 20 (P1-Linux). Across processes it diverges every time on both platforms: tick-0 hashes differed in 3 of 3 separate `swift test` processes (P3, and P3 on Linux), while a deterministic land's hashes were equal across processes, and equal between macOS and Linux (P2).
- **Why no child process.** Re-running the test in a child process depends on the runner's command line. On macOS that is SwiftPM's private `swiftpm-testing-helper --test-bundle-path … --filter …` (P4). On Linux it is `.build/out/Products/Debug-linux-x86_64/SwiftStateTreeTests-test-runner --skip-build --filter Probe854Tests --testing-library swift-testing` (P4 on Linux), and XCTest and Swift Testing differ again. That is too fragile for a public API.
- **Instead, an opt-in trace file:** `DeterminismCheck.run(…, trace: URL)`. The trace holds:
  - a fingerprint of the script and the land's schema;
  - the per-tick hashes (hex strings and tick numbers), so it has no dependency on the record format.

  Every `swift test` is a new process with its own seed, so a committed trace catches the handler-local walk on the next CI run.
- **A trace never passes vacuously** (Review, should 1). The run compares only when the file exists and its fingerprint matches. Otherwise it writes or rewrites the file **only** when `SST_DETERMINISM_TRACE_UPDATE` is truthy. Without the variable, three cases fail with their own `DeterminismFailure` case:
  - the file is missing (`traceMissing`);
  - the fingerprint doesn't match (`traceStale`);
  - a hash differs (`diverged`).

  The variable is read with `EnvHelpers.getEnvBool` through a named constant, `DeterminismEnvKeys.traceUpdate`, in the new target.

  So a deliberate change to handler logic fails its test until the author reruns it with the variable set and commits the new trace. The docs say so. A first run in CI fails until a trace is committed. This is the rule of swift-snapshot-testing (a missing reference fails, and `record` mode writes it) and of Jest's `--ci` (snapshots are never written in CI).
- **Where a trace is valid** (Review, should 2). P2's equal hashes across macOS and Linux used a `Double` that stays 0. P7 runs non-integral values through `makeFull` and the snapshot hash. On macOS `JSONEncoder` writes each in its shortest round-trip form: `0.1`, `0.3333333333333333`, `1e-07`, `1e+300`, `123456789.12345679`, `-0`, `2`. The Linux half is a cloud job.
  - If P7-Linux matches, the trace is platform-independent.
  - If it differs, the fingerprint gains the platform (OS and architecture), and the docs say: write the trace on the platform where CI compares it. A trace from another platform then fails as `traceStale`, not as a divergence.

  `Notes/solutions/2026-11-11-nsnumber-compare-is-a-double-compare-on-linux.md` is the precedent for Foundation number handling that differs on Linux.
- **The environment is the real one by default.** `run` reads `ProcessInfo.processInfo.environment` unless a test passes `environment:` (an internal parameter for the helper's own tests). A test checks that the default reads the process environment, so a build that never reads `ProcessInfo` fails it:
- it sets `SST_DETERMINISM_TRACE_UPDATE` with `setenv`, runs against a missing trace in a temporary directory, expects the file written, and unsets the variable;
- its suite is `.serialized`, and every other trace test passes `environment:` explicitly, so the process-wide variable can't reach them.

### D6. The report

`DeterminismFailure` carries:
- `tick`: the first diverging tick;
- `inputs`: the script steps applied before that tick;
- `fields`: the top-level state fields whose values differ, the keys of the two snapshots' `values` that don't match;
- `hashes`: A's and B's (or the trace's);
- `response`, when the first difference is an action's response, not the state (below).

Its `description` reads, for example: `tick 0 diverged after [.action("p1", Bump(tag: "t0"))]: fields [stamp] differ (A 6dec…, B 9f3a…)`. Naming the fields is what turns "something differs" into "the `Date()` write in `Bump`'s handler".

### D6a. What is compared, and what isn't (Review, should 3)

Compared:
- the full state snapshot after every tick. It holds every `@Sync` field, whatever its policy (`StateNodeProtocol.swift:147-154`);
- each action's response. `handleActionEnvelope` returns it as `AnyCodable` (`LandKeeper.swift:2921-2926`). The helper encodes A's and B's with sorted keys and compares the bytes when the action returns. This is cheap, and a handler can put a nondeterministic value into its response while leaving state alone. C's responses are compared with A's recorded ones, and the trace file holds their hashes too.

Not compared, and named in the docs under "doesn't catch":
- **server events** a handler emits. There's no transport, so the helper sees none. A nondeterministic value that only goes out in an event isn't caught.
- **`@Internal` properties.** `fullStateSnapshot` leaves them out (`StateNodeProtocol.swift:141-142`). A difference there is caught only at the tick where it reaches a `@Sync` field.
- **client events' and server inputs' handlers' effects**, other than through state: these handlers return nothing.
- **nondeterminism that both runs share**, such as a `Date()` rounded to seconds;
- **framework replay bugs**, which are #612's `TurnComparator`'s.

### D7. Tickless lands: refused in v1

`stepTickOnce()` on a tickless land "can return before those inputs are applied" (`LandKeeper.swift:3318-3322`), so a per-step compare would race. v1 throws `DeterminismFailure.ticklessLand` for a definition without `Tick`. **Follow-up:** compare after each input turn, which needs a facade wait for "inputs applied". The core's quiescence wait (#702) or K2's facade can provide it.

## Steps (after GO)

1. **Target and product.** `Sources/SwiftStateTreeTesting/`, the `Package.swift` product, and `DeterminismStep`, `DeterminismCheck.run`, `DeterminismFailure`. Tests in a new `Tests/SwiftStateTreeTestingTests/`:
   - a deterministic land passes over 600 ticks;
   - two flawed lands fail, each at its expected tick with the expected `fields`: `Date()` → `stamp`; a shared counter service → `counter`. Both are caught every time (P1, P1-Linux);
   - the dictionary-walk lands (state and handler-local) aren't asserted in one process: the in-process catch is probabilistic (D1), and an assertion on it would be a flaky test. Their test is step 2's, across processes. Their tick handler appends the whole iteration order, not the first key, so two processes agree only when the orders are equal;
   - `SWIFT_DETERMINISTIC_HASHING` set → refused; a tickless land → refused.
   - a land whose OnInitialize notes each call in a sink service: nine calls at the default (three keepers, three sessions).
   - The env refusal is tested through an injected environment value, not the process's own.
2. **Trace file (D5).** In-process tests cover:
   - with the variable set, a missing trace is written;
   - without it, a missing trace fails (`traceMissing`), a stale fingerprint fails (`traceStale`), and a changed hash fails (`diverged`);
   - the default environment is the process's.

   The two dictionary-walk lands fail against a trace written by a previous process. This is where the issue's "an unordered `Dictionary` walk" requirement is met. It needs two `swift test` processes, so it is a CI step (Review, should 5):
   - **where:** a new step in `.github/workflows/build-and-test.yml`'s `build` job (`name: build (variants)`, ubuntu-22.04), named "Determinism trace across processes", after "Tests". It is a core-path change in the same PR.
   - **what it runs:**
     - `SST_DETERMINISM_TRACE_UPDATE=1 swift test --skip-build --filter DeterminismTraceWriteTests` writes a trace for each dictionary-walk land into `$RUNNER_TEMP`;
     - `swift test --skip-build --filter DeterminismTraceCompareTests` then compares against it in a new process. The step passes when that run reports `diverged` for both lands; the tests assert the failure.
     - Both runs go through `scripts/check-test-run.sh`, so a filter that matches nothing fails the step.
     - Both tests are skipped unless `SST_DETERMINISM_TRACE_DIR` is set, so the plain `swift test` step doesn't run them.
   - **Windows:** `build-and-test-windows.yml` runs `swift test --skip-build` (its line 142), which skips both tests, because that variable isn't set. The cross-process step isn't added there in v1. The in-process tests run on Windows like the others.
3. **Docs.** `docs/core/land-dsl.md`, `docs/core/reevaluation.md` (Best Practices) and `docs/programming-model.md` (6.1) link to a new section in both languages: how to write the test, what it catches, and what it doesn't (a tickless land; nondeterminism both runs share, such as a `Date()` rounded to seconds; framework replay bugs, which are #612's).
4. **#51.** Out of scope; its CI job can call the helper later. Say so on #51.

Mutants for step 1:
- the compare skips A/B equality → the `Date()` and service lands pass, red;
- C is never run, or sessions aren't repeated → a test that counts OnInitialize calls through a sink service (three per session, nine at the default) is red;
- B gets fresh services → the service land passes, red;
- the env refusal removed → the refusal test is red;
- the report takes the last diverging tick instead of the first → the expected tick differs, red;
- a missing trace is written without the variable → the `traceMissing` test is red;
- the default environment never reads `ProcessInfo` → the default-environment test is red;
- responses aren't compared → a land whose action returns `Date()` in its response, with state untouched, passes, red.

## Public API (additive; Review, should 4)

A new library product, `SwiftStateTreeTesting` (Main's pick; question 3 closed), with no change to an existing module's public surface:

```swift
public enum DeterminismCheck {
    public static func run<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>,
        initialState: @autoclosure () -> State,
        services: LandServices = LandServices(),
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int = <measured, D1>,
        trace: URL? = nil
    ) async throws
    public static func run<State: StateNodeProtocol, Services: Sendable>(
        _ land: TypedLand<State, Services>,
        resolverServices: Services,
        initialState: @autoclosure () -> State,
        services: LandServices = LandServices(),
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int = <measured, D1>,
        trace: URL? = nil
    ) async throws
}

public struct DeterminismStep: Sendable {
    public static func join(_ player: String) -> DeterminismStep
    public static func leave(_ player: String) -> DeterminismStep
    public static func action<A: ActionPayload>(_ player: String, _ action: A) -> DeterminismStep
    public static func event<E: ClientEventPayload>(_ player: String, _ event: E) -> DeterminismStep
    public static func serverInput<I: ServerInputPayload>(_ input: I) -> DeterminismStep
    public static func ticks(_ n: Int) -> DeterminismStep
}

public enum DeterminismFailure: Error, CustomStringConvertible {
    case diverged(tick: Int64, inputs: [String], fields: [String], response: String?, hashes: (String, String))
    case traceMissing(URL)
    case traceStale(URL, expected: String, found: String)
    case deterministicHashingSet
    case ticklessLand
    public var description: String { get }
}

public enum DeterminismEnvKeys {
    public static let traceUpdate = "SST_DETERMINISM_TRACE_UPDATE"
}
```

The `ticks` count is the script's total, checked against the `.ticks` steps. The `environment:` parameter is internal, so it isn't in this list. Every name above is new, and nothing existing changes. Main approves the list as additive. A rename at review time changes only this section.

## Probes

All on macOS, Swift 6.4.2, main ce1ec25b, debug build. The source is in `Notes/plans/2026-12-03-determinism-test-helper-probes.swift`. P1–P5 are one throwaway test, copied into `Tests/SwiftStateTreeTests/` for the run and then removed. The land has an action on even ticks and a tick handler. Each flaw is one switch arm:
- `date`: `Date()` in the action;
- `service`: a shared counter service in the action;
- `stateDictWalk`: the tick handler appends the first key of a 16-key state dictionary;
- `localDictWalk`: the same over a dictionary built inside the handler.

A and B use the same land ID. Ten ticks per session, 20 sessions per row.

**P1** (default hashing, two separate `swift test` processes, identical output):

```
PROBE854 flaw=none lockstep=false diverged=0/20 firstTicks=[]
PROBE854 flaw=none lockstep=true diverged=0/20 firstTicks=[]
PROBE854 flaw=date lockstep=false diverged=20/20 firstTicks=[0]
PROBE854 flaw=date lockstep=true diverged=20/20 firstTicks=[0]
PROBE854 flaw=service lockstep=false diverged=20/20 firstTicks=[0]
PROBE854 flaw=service lockstep=true diverged=20/20 firstTicks=[0]
PROBE854 flaw=stateDictWalk lockstep=false diverged=0/20 firstTicks=[]
PROBE854 flaw=stateDictWalk lockstep=true diverged=20/20 firstTicks=[0]
PROBE854 flaw=localDictWalk lockstep=false diverged=0/20 firstTicks=[]
PROBE854 flaw=localDictWalk lockstep=true diverged=0/20 firstTicks=[]
```

The same with `SWIFT_DETERMINISTIC_HASHING=1` differs only in this row:

```
PROBE854 flaw=stateDictWalk lockstep=true diverged=0/20 firstTicks=[]
```

**P2.** A deterministic land's per-tick hashes are equal across processes: default hashing twice, and deterministic once. Every run printed:

```
PROBE854 hashes(none, 4 ticks)=["6dec2ec7bc1829ba", "6dec2ec7bc1829ba", "0c60e9fc2c6109c9", "0c60e9fc2c6109c9"]
```

**P3.** The handler-local walk across three separate processes, default hashing:

```
PROBE854 localDictWalk hashes=["56518b85e7e01c3f", "5dfe5aceb983ca54", "827d901978898018", "d750c89d0579ddad"]
PROBE854 localDictWalk hashes=["805fd6471556ffbc", "29a0135944f5fb56", "e0ab0f5510d67d2b", "b0ec90afbea364d1"]
PROBE854 localDictWalk hashes=["284476a9bd16d992", "51fb52903c90a2ea", "4baa383027013e27", "702988cb2b56fae1"]
```

**P4.** The test process's command line under `swift test` on macOS:

```
PROBE854 argv=["/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper", "--test-bundle-path", "…/.build/out/Products/Debug/SwiftStateTreeTests.xctest/Contents/MacOS/SwiftStateTreeTests", "--skip-build", "--filter", "Probe854Tests", …]
```

**P5.** The headless driving the helper would use works as listed in the table above: `init(autoStartLoops: false)`, `awaitInitialization`, `join`, `handleActionEnvelope` then `stepTickOnce`, and `currentState`. It ran without a transport, and no session hung (P1's 200 sessions per run). The probe compared with `ReevaluationEngine.calculateStateHash`, which is FNV-1a64 over the sorted-keys JSON of `fullStateSnapshot()` (`ReevaluationEngine.swift:547-556`), the same definition the helper computes itself.

**P6** (`swiftc -O`, a standalone program). A 16-key dictionary is built and walked twice in one process:

```
A vs B (A freed before B): 5/1000 differ
reserved capacity, A freed before B: 0/1000 differ
```

With `SWIFT_DETERMINISTIC_HASHING=1`, both rows are 0/1000. When the first dictionary is kept alive (an earlier version of the probe), 1000/1000 rebuilds differ.

**P1-Linux to P6-Linux** (run by the cloud worker: `swift:6.4.3-noble` at the pinned digest, x86_64, debug, at f7724291; the same probe file; build 110 s; every command rc 0). Three default-hashing processes and two deterministic ones. What matched macOS:
- `none` 0/20 in both arrangements;
- `date` and `service` 20/20 with `firstTicks=[0]` in both arrangements;
- `hashes(none, 4 ticks)` identical to macOS's in every run;
- `localDictWalk hashes` differ across the three default processes, and are equal between the two deterministic processes;
- every row 0/20 under `SWIFT_DETERMINISTIC_HASHING=1`;
- P6's reserved-capacity row 0/1000, and both deterministic P6 rows 0/1000.

What differed, per default-hashing process (run1, run2, run3), with `firstTicks=[0]` wherever a session diverged:
- `stateDictWalk lockstep=true`: 14/20, 20/20, 18/20 (macOS 20/20);
- `stateDictWalk lockstep=false`: 4/20, 13/20, 9/20 (macOS 0/20);
- `localDictWalk lockstep=false`: 14/20, 13/20, 12/20 (macOS 0/20);
- `localDictWalk lockstep=true`: 1/20, 0/20, 0/20 (macOS 0/20);
- P6 `A vs B (A freed before B)`: 0/1000 (macOS 5/1000).

P4 on Linux: `argv` is `.build/out/Products/Debug-linux-x86_64/SwiftStateTreeTests-test-runner --skip-build --filter Probe854Tests --testing-library swift-testing`.

**P7** (macOS, Swift 6.4.2, a throwaway test at 6a836d23; its source is in the probes file). A state with non-integral `Double`s, a `Float` and a `[Double]`, through `fullStateSnapshot()` (`makeFull`), `JSONEncoder` with sorted keys, and FNV-1a64:

```
PROBE854D big json={"values":{"big":123456789.12345679}} hash=d27c30b780768c1d
PROBE854D floatThird json={"values":{"floatThird":0.3333333432674408}} hash=e1fccf4daf4c85a3
PROBE854D large json={"values":{"large":1e+300}} hash=5aaf25c01ff0f9f0
PROBE854D list json={"values":{"list":[0.1,0.2,0.30000000000000004]}} hash=cafbbbc62d4000c7
PROBE854D negZero json={"values":{"negZero":-0}} hash=35ee0aba27a6c17e
PROBE854D tenth json={"values":{"tenth":0.1}} hash=3ac754ec8b83626d
PROBE854D third json={"values":{"third":0.3333333333333333}} hash=3128625fb0e3f870
PROBE854D tiny json={"values":{"tiny":1e-07}} hash=763b720cccc1e6dd
PROBE854D whole json={"values":{"whole":2}} hash=6f158bb89f2699b6
PROBE854D state hash=690efff9bb4a6f0f
```

**P7-Linux: pending.** Cloud job `854-doubles-linux` runs the same test at 1ae185b7 on the pinned 6.4.3 image. Its ten lines go here, and question 5 is decided from them.

**Not yet probed** (for the implementation PR):
- the trace-file round trip across two processes in CI;
- the three-keeper session (D1) as one arrangement. Its parts are P1's two rows; the combined rate isn't measured.

## Open questions for Review

Answered by Review on rev 2:
1. Live-vs-live as v1, with the replay leg as a follow-up: **yes**.
2. The trace file is in v1, with should 1's rule.
3. The product name is `SwiftStateTreeTesting` (Main).
4. D1's defaults: C stays. The number of sessions is picked in the implementation PR from a measured 600-tick debug cost; Review leans to `sessions: 1` with the parameter documented.

Open:
5. Should 2's outcome: platform-independent traces, or the platform in the fingerprint. P7-Linux decides it.

## Rev 3: what changed

- Should 1: a missing or stale trace fails unless `SST_DETERMINISM_TRACE_UPDATE` is set, through `getEnvBool` and `DeterminismEnvKeys.traceUpdate`. The docs state that a deliberate logic change fails until the trace is updated (D5).
- Should 2: P7 on macOS; the Linux half as a cloud job; the two outcomes and the rule for each (D5, question 5).
- Should 3: action responses are compared, and a new D6a lists what isn't compared.
- Should 4: the § Public API list.
- Should 5: step 2's CI step: its job, its two runs, the skip variable, and Windows.
- Nits:
  - cites rechecked at 885aca4b;
  - a default-environment test and its mutant;
  - "#997" → "#1004";
  - three new mutants.
- Answers recorded: Q1–Q4.
