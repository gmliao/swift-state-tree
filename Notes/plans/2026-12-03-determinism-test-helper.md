# A determinism test helper for land authors (#854)

Rev 1, plan for review. No code until Review's GO.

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
| `awaitInitialization()` | `:1308` | package | A facade method; the helper target is in this package. |
| `join(playerID:clientID:sessionID:services:)`, `leave(playerID:clientID:sessionID:)` | `:1865`, `:2749` | public | Facade input methods. Live keepers already route through the turn (`routesThroughTurn`, #546 L2d), and 4d-5 reroutes them onto the core. |
| `handleActionEnvelope`, `handleClientEvent`, `submitServerInput` | `:2921`, `:3046`, `:3096` | public | Same. |
| `stepTickOnce()` | `:3323` | public | The manual tick for `autoStartLoops: false`. On the core this becomes `.tickDue` through the facade. |
| `currentState()` | `:1613` | public | Facade query. |
| `fullStateSnapshot()` on the state | `StateNodeProtocol.swift:154` | public | A requirement of every state node, written by `@StateNodeBuilder`. #612 and K2 don't touch the state-tree layer. |
| `DeterministicHash.fnv1a64(_:)`, `toHex64(_:)` | `Core/DeterministicHash.swift:27`, `:129` | public | Used by the helper to hash the snapshot's sorted-keys JSON, the same definition as today's full-state hash. |

The helper computes the hash itself, from those two. It doesn't call `ReevaluationEngine.calculateStateHash`: the #612 plan's §4 deletes `ReevaluationEngine` at S2 ("Replaced by `ReplayRun` and `TurnComparator`"). Its Q7 moves the `Reevaluation*` names too. The per-tick compare is `StateSnapshot` equality (`Equatable`); the hash is only for the report and the trace file (D5).

Not called:
- the recorder (`enableLiveStateHashRecording`, `ReevaluationRecorder`, `setMetadata`), because its format and header change in #612 S1;
- anything on `ReevaluationEngine` (`run`, `calculateStateHash`) and the `.reevaluation` mode;
- `ReevaluationSource` and its file readers;
- any `*ForTesting` method or `KeeperCoreHarness`, which are internal and rewritten in K2 4g.

**Timing.** The issue says "best done after #700". Since the helper uses only the facade, it can land before 4d-5. It then becomes a regression check for the cutover: the same script must give the same hashes before and after. It touches no file that #997 or K2 PR 2 touches. Its files are a new target, one `Package.swift` product, docs, and the facade's `awaitInitialization` (read, not changed).

## Decisions

### D1. Compare two live runs in lockstep, not a record with its replay (v1)

The helper builds two live keepers, **A** and **B**, for the same definition, initial state, land ID and services. It applies each script step to both. After every tick it compares `A.currentState().fullStateSnapshot()` with B's, and stops at the first tick that differs.

- **Lockstep matters.** Both keepers stay alive and step in turn. In P1, an order-dependent walk of a state dictionary diverged in 20 of 20 lockstep sessions, and in 0 of 20 when A ran to the end and was released before B started. Without `SWIFT_DETERMINISTIC_HASHING`, a dictionary's per-instance seed comes from its storage address. A freed run's storage is reused by the next run, so the next run walks the same order: 5 in 1000 differ in P6, against 1000 in 1000 when both stay alive.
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
- **A handler-local dictionary isn't caught in one process.** A dictionary built and walked inside one handler call, and freed at its end, diverged 0 of 20 in both arrangements (P1). A and B take turns, so B's temporary storage reuses A's address. Across processes it diverges every time: tick-0 hashes differed in 3 of 3 separate `swift test` processes (P3), while a deterministic land's hashes were equal across processes (P2).
- **Why no child process.** Re-running the test in a child process depends on the runner's command line. On macOS that is SwiftPM's private `swiftpm-testing-helper --test-bundle-path … --filter …` (P4). On Linux it is a `<target>-test-runner` executable, and XCTest and Swift Testing differ again. That is too fragile for a public API.
- **Instead, an opt-in trace file:** `DeterminismCheck.run(…, trace: URL)`. If the file is missing, the run writes the per-tick hashes there, along with a fingerprint of the script and the land's schema. If the file exists and the fingerprints match, the run compares against it and reports the first diverging tick. Every `swift test` is a new process with its own seed, so a committed trace catches the handler-local walk on the next CI run. If a fingerprint differs, or `SST_DETERMINISM_TRACE_UPDATE=1` is set, the file is rewritten and the run reports that. The trace holds hashes only (hex strings and tick numbers), so it has no dependency on the record format.

### D6. The report

`DeterminismFailure` carries:
- `tick`: the first diverging tick;
- `inputs`: the script steps applied before that tick;
- `fields`: the top-level state fields whose values differ, the keys of the two snapshots' `values` that don't match;
- `hashes`: A's and B's (or the trace's).

Its `description` reads, for example: `tick 0 diverged after [.action("p1", Bump(tag: "t0"))]: fields [stamp] differ (A 6dec…, B 9f3a…)`. Naming the fields is what turns "something differs" into "the `Date()` write in `Bump`'s handler".

### D7. Tickless lands: refused in v1

`stepTickOnce()` on a tickless land "can return before those inputs are applied" (`LandKeeper.swift:3318-3322`), so a per-step compare would race. v1 throws `DeterminismFailure.ticklessLand` for a definition without `Tick`. **Follow-up:** compare after each input turn, which needs a facade wait for "inputs applied". The core's quiescence wait (#702) or K2's facade can provide it.

## Steps (after GO)

1. **Target and product.** `Sources/SwiftStateTreeTesting/`, the `Package.swift` product, and `DeterminismStep`, `DeterminismCheck.run`, `DeterminismFailure`. Tests in a new `Tests/SwiftStateTreeTestingTests/`:
   - a deterministic land passes over 600 ticks;
   - the three flawed lands fail, each at its expected tick with the expected `fields`: `Date()` → `stamp`; a state-dictionary walk → `log`; a shared counter service → `counter`;
   - `SWIFT_DETERMINISTIC_HASHING` set → refused; a tickless land → refused.
   - The env refusal is tested through an injected environment value, not the process's own.
2. **Trace file (D5).** Write, compare, a fingerprint mismatch and the update variable. A handler-local dictionary walk fails against a trace written by a previous process: the test writes the trace in one `swift test` process and compares in the next. That runs as a CI step, not inside a single test run.
3. **Docs.** `docs/core/land-dsl.md`, `docs/core/reevaluation.md` (Best Practices) and `docs/programming-model.md` (6.1) link to a new section in both languages: how to write the test, what it catches, and what it doesn't (a tickless land; nondeterminism both runs share, such as a `Date()` rounded to seconds; framework replay bugs, which are #612's).
4. **#51.** Out of scope; its CI job can call the helper later. Say so on #51.

Mutants for step 1:
- the compare skips A/B equality → the three flawed lands pass, red;
- B gets fresh services → the service land passes, red;
- the env refusal removed → the refusal test is red;
- the report takes the last diverging tick instead of the first → the expected tick differs, red.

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

**Not yet probed** (for the implementation PR, on Linux too):
- P1's table on the pinned 6.4.3 Linux image: the allocator differs, so the lockstep rates may too;
- the trace-file round trip across two processes in CI.

## Open questions for Review

1. D1 keeps the replay leg out of v1. Is a live-vs-live check acceptable as the first public form, with the replay leg filed as a follow-up?
2. D5's trace file: in v1, or as a follow-up after the lockstep check ships?
3. The product name `SwiftStateTreeTesting`.
