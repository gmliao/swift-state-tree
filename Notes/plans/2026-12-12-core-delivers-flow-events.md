# #1238: the turn core delivers the flow engine's events (#954 5d)

Status: rev 1, plan only. Issue: #1238. Umbrella: #1335 (after F3).

## 1. What exists (read at bb9bbab7)

`FlowHost` (`Sources/SwiftStateTurns/Flow.swift:1086`) asks each host for three builders:

- `flowResumeInput(_:)`, the input that resumes an instance after its wait's release;
- `flowTimerInput(_:at:)`, the input of a flow timer;
- `flowEffect(_:_:)`, the effect that runs a filed request.

Each host turns the inputs back into engine calls in its own `handle`:

- the keeper: `.flowStep(.resume/.timer/.result)` (`KeeperMachine.swift:892`);
- the adapter, the same way;
- seven test machines under `Tests/SwiftStateTurnsTests/Support/`.

Each host's effect worker turns `flowEffect`'s effect back into a result input. The keeper's is `LiveLandTurns.perform` (`LiveLandTurns.swift:545`).

None of these forwardings is pure. Each wraps the engine call in work of its own:

- the keeper:
  - (a) lends its frame (`withFlowFrame`);
  - (b) after a result, arms the empty-room check (`joinResultArmsEmptyRoom`, F-c);
  - (c) after every event, kicks input turns (`flowKickInputTurns`);
  - (d) in `perform`, holds the join's resolve link as CanJoin's run (`harnessRun(.canJoin)`, F1 seam a).
- `FlowProbeMachine`:
  - wraps a resume in the host call meter;
  - checks the caller's cancel flag in DEBUG;
  - logs a board event after each kind (`FlowProbeMachine.swift:212-227`).
- The late path: each host calls `flowLateResult` from `handleLateResult` (`FlowProbeMachine.swift:281`, `KeeperMachine.swift:1423`).

## 2. Goal and non-goals

**Goal:** a host writes no engine routing. A host that forgets a case can no longer leave an instance parked with no waiter; today only a debug build finds that, with `FlowError.waitLost`.

**Not goals:** the record format; the mailbox; the order of an engine event against the host's inputs. An engine event stays an `M.Input` on the core's queue, so its place in the record and in a replay doesn't move.

## 3. Options

- **A. A core-level input wrapper** (`.host(M.Input) | .flow(FlowEvent)`). It changes every send path, the record's input type and every replay driver. Rejected: it moves the record format for a routing change.
- **B. One builder instead of three, and the host still has one `case` that forwards.** The forgotten-case failure stays possible. Rejected.
- **C. The core routes, and the host keeps hooks for its own work. Chosen.** The design follows.

**C1. The core offers each input to the router first.** `TurnMachine` gets `mutating func routeEngineInput(_ input: Input, late: Bool, _ turn: inout Turn<Self>) -> Bool`, with a default of `false`. `TurnCore.step` and `stepStale` call it before `handle` / `handleLateResult`. On `true`, the host's handler isn't called.

**C2. The router itself is a default in `extension FlowHost`.** It reads `Self.flowEvent(of: input)`. On a value it calls `flowDeliver(event, &turn)`, then `flowStepped(event, &turn)`, and returns `true`.

- P1: this default is the witness for the `TurnMachine` requirement through the core's generic `M`, whether the conformances are declared together or in separate extensions.
- A late result is different. The router runs the engine's `flowLateResult(seam)` and returns `false`, so the host's `handleLateResult` still runs for its own work. In P2 the probe machine's "late" event kept firing.

**C3. Three new `FlowHost` requirements.**

- `static func flowEvent(of:) -> FlowEvent?` is the inverse of the input builders. Its default `nil` keeps a host on hand routing until it adopts.
- `mutating func flowDeliver(_:_:)` runs one event. A host with a frame lends it here.
- `mutating func flowStepped(_:_:)` holds the host's work after an event. Its default is empty.

They are requirements, not extension-only members: an extension-only member dispatches statically, and the default router would never call a host's own version (P1).

`flowDeliver`'s default exists only in `extension FlowHost where Frame == FlowNoFrame`. In the unconstrained extension, `FlowNoFrame` can't be passed as `Self.Frame` (P2's first build: `cannot convert value of type 'FlowNoFrame' to expected argument type 'Self.Frame'`). So a framed host (the keeper, `FramedFlowMachine`) has no default and doesn't compile until it writes its `flowDeliver`. That turns "a framed host forgot to lend its frame" into a compile error.

**C4. `FlowEvent`** is a package enum: `.resume(FlowInstanceID)`, `.timer(FlowInstanceID, at: TurnInstant)`, `.result(FlowSeam, Result<any FlowValue, any Error>)`. After adoption, the three builders shrink to one, `static func flowEventInput(_ event: FlowEvent) -> Input`. Adoption is PR 2; the builders go in PR 3.

**C5. The effect side.** `TurnActor` gets a helper for a flow host's actor: `flowPerform(_ seam:, _ call:) async -> Input`. It runs `flowRun` and builds the result input with `flowEventInput`.

- The keeper's `perform` keeps its one special case, the CanJoin hold (d), around that helper.
- The result still comes back as an input, so the record keeps it.

**What the keeper's hooks hold:**

| Hook | Keeper work |
|---|---|
| `flowDeliver` | (a) the frame |
| `flowStepped` | (b) after `.result`, and (c) after every event |
| `perform` | (d) |

The keeper's `.flowStep` input case stays the carrier, so the core differential's route names don't move. Only its `handle` case goes.

## 4. Pull requests

1. **Core** (full track: turn core):
   - `TurnMachine.routeEngineInput` and the `TurnCore.step` / `stepStale` calls;
   - `FlowEvent`, and `FlowHost`'s `flowEvent(of:)` / `flowDeliver` / `flowStepped` with their defaults;
   - `TurnActor.flowPerform`;
   - the seven test machines move; each `handle` traps on an engine input, as `FlowProbeMachine`'s did in P2;
   - a new row: a `FlowHost` whose `handle` has no engine case completes a flow with a resume, a timer, a request and a late result. Red first, with the router returning `false`.
2. **The keeper and the adapter adopt** (full track: keeper).
   - The keeper writes `flowDeliver` (a) and `flowStepped` (b, c); its `perform` keeps (d) around `flowPerform`.
   - The adapter drops its cases.
   - P3 runs here before the push.
3. **Delete the three builders** (light): `flowEventInput` replaces them. A lint forbids an engine case in a `FlowHost`'s `handle`.

## 5. Tests

- The flow suites run through the core's router unchanged (P2: 224 tests, whole `SwiftStateTurnsTests` 648).
- The keeper: `KeeperJoinFlowTests`, `KeeperFlowFrameTests`, `KeeperCoreDifferentialTests`, `PortlessInitializeRecordTests` and the NIO differential harness, through the router (P3).

## Probes

- `Notes/plans/probes/2026-12-12-core-delivers-flow-events/P1-default-witness.swift`: a `FlowHost`-extension default is the witness for a `TurnMachine` requirement called through a generic core. This holds with the conformances together and when they're split across extensions. A host's own `flowDeliver` wins over the default, and a plain machine keeps `false`. Compiled and run.
- `Notes/plans/probes/2026-12-12-core-delivers-flow-events/P2-probe-machine-routed.md`: with C1–C3 applied and `FlowProbeMachine`'s `handle` trapping on engine inputs, the flow suites pass (224) and so does all of `SwiftStateTurnsTests` (648). It also yielded C3's constrained default (first build red) and C2's late path.
- P3 (assumption until PR 2): the keeper's recorded flow joins replay with every hash reproduced through the router. It is checked in PR 2, before its push.
