# Repository Guidelines

## AI Agent Quick Reference

### Common Commands
- **Run E2E Tests**: When user says "執行 e2e 測試" or "run e2e tests":
 1. **Option 1 - Use test script (recommended)**: `cd Tools/CLI && ./test-e2e-ci.sh`
    - Automatically handles server startup/shutdown
    - Tests all four encoding modes sequentially
    - Shows server logs on failure
 2. **Option 2 - Manual steps**:
    - Start server: `cd Examples/Demo && swift run DemoServer` (background)
    - Wait 2-3 seconds for server startup
    - Run tests: `cd Tools/CLI && npm test`
    - Verify all tests pass before proceeding

- **Run Full Test Suite**: `cd Tools/CLI && npm run test:e2e:with-game` (requires DemoServer + GameServer)

- **Create New Test Scenario**: Add JSON file to `Tools/CLI/scenarios/{land-type}/` directory

- **PR review and replies**: reviewing pull requests and replying to review threads is handled by the maintainer's local tooling. When replying manually, reply inside the thread: `gh api --method POST repos/OWNER/REPO/pulls/PR/comments/COMMENT_ID/replies -f body="..."`.

### Key Testing Locations
- **Unit Tests**: `swift test` (Swift Testing framework)
- **E2E Tests**: `cd Tools/CLI && npm test` (requires DemoServer)
- **Protocol Tests**: `cd Tools/CLI && npm run test:protocol`
- **WebClient Tests**: `cd Examples/Demo/WebClient && npm test`

### Before Submitting PRs
- ✅ All `swift test` must pass
- ✅ All E2E tests must pass (both encoding modes: `jsonObject`, `opcodeJsonArray`)
- ✅ No linter errors
- ✅ Code comments in English
- ✅ `scripts/pre-push-checks.sh` passes before every push, to a PR branch or to `main`: CI's build-free checks (lessons, wall-clock polls, ShellCheck 0.11.0, and the deep-research tests or `test_serverenv.py` when the change reaches them). It doesn't replace the build, the tests or E2E.
- Contributor tools (`scripts/pre-push-checks.sh` names each missing tool and exits before running checks):
  - Swift 6.4.3, first on `PATH` (macOS with swiftly: `~/.swiftly/bin` before `/usr/bin`, or the Command Line Tools' older `swift` wins).
  - Python 3.12 or later as `python3` (the scripts use `Path.write_text(newline=)`, which needs 3.10, and the text-encoding lint parses repo files that need 3.12).
  - ShellCheck 0.11.0 exactly, the version CI pins (checked only when a push reaches the shellcheck topic). Linux and the devcontainer already install it. On macOS take the v0.11.0 release from GitHub (koalaman/shellcheck: `shellcheck-v0.11.0.darwin.aarch64.tar.xz` or `.x86_64`) and check `shellcheck --version`; `brew install shellcheck` may install a newer version than CI's pin.
  - The full `swift test` needs Xcode on macOS: the macro test target needs XCTest, and the Command Line Tools alone can't build it.

---

## Project Structure & Module Organization
- `Sources/SwiftStateTree`: core library (Land DSL, Runtime, Sync, StateTree).
- `Sources/SwiftStateTreeTransport`: transport abstraction layer (WebSocket, Land management, routing).
- `Sources/SwiftStateTreeNIO`: NIO-based hosting (NIOLandHost, NIOLandServer, WebSocket). Default server integration; no Hummingbird dependency.
- `Sources/SwiftStateTreeMacros`: compile-time macros (`@StateNodeBuilder`, `@Payload`, `@SnapshotConvertible`).
- `Sources/SwiftStateTreeDeterministicMath`: deterministic math library for server-authoritative games.
  - `Core/`: Fixed-point arithmetic (`FixedPoint`), integer vectors (`IVec2`, `IVec3`).
  - `Collision/`: Collision detection (`IAABB2`, `ICircle`, `IRay`, `ILineSegment`) for 2D games.
  - `Semantic/`: Type-safe semantic types (`Position2`, `Velocity2`, `Acceleration2`).
  - `Grid/`: Grid-based coordinate conversions (`Grid2`).
  - `Overflow/`: Overflow handling policies (`OverflowPolicy`).
  - All operations use Int32 fixed-point arithmetic for deterministic behavior across platforms.
- `Sources/SwiftStateTreeBenchmarks`: benchmark executable.
- `Examples/Demo`: demo project with unified `DemoServer` (NIO) and web client.
- `Archive/SwiftStateTreeHummingbird`: archived Hummingbird integration (reference only; see Archive README).
- `Archive/SwiftStateTreeMatchmaking`: archived in-process matchmaking/lobby (reference only). Matchmaking is now handled by NestJS control plane (`Packages/control-plane`).
- `Tests/SwiftStateTreeTests`: unit tests for the library.

## Build, Test, and Development Commands
- `swift build`: compile all targets; use `-c release` for performance checks.
- `swift test`: run all library tests; use `swift test --filter StateTreeTests.testGetSyncFields` for a single case.
- `swift test list`: list all available tests.
- `swift run DemoServer`: start the unified demo server (from `Examples/Demo`).
- `swift run GameServer`: start the Hero Defense game server (from `Examples/GameDemo`).
- `swift package resolve`: refresh dependencies if `Package.resolved` drifts.
- **E2E Testing**: `cd Tools/CLI && npm test` (requires DemoServer running). See "Testing Guidelines" section for details.

## Schema Generation & Codegen
- **Generate schema**: `cd Examples/Demo && swift run SchemaGen --output schema.json` (generates JSON schema from LandDefinitions).
- **Generate client SDK**: `cd Examples/Demo/WebClient && npm run codegen` (generates TypeScript client code from `schema.json`).
- Schema generation uses `@StateNodeBuilder` and `@Payload` macro metadata to extract types automatically.
- Generated files in `WebClient/src/generated/` should be committed to version control.

## TypeScript SDK
- **Location**: `sdk/ts/` - TypeScript SDK with runtime, codegen, and type definitions.
- **Build SDK**: `cd sdk/ts && npm run build` (compiles TypeScript to `dist/`).
- **Test SDK**: `cd sdk/ts && npm test` (runs vitest tests).
- **SDK structure**: `core/` (runtime, view), `codegen/` (code generation), `types/` (transport types).
- **Usage**: SDK can be used as npm package `@swiftstatetree/sdk` or via local path in demo projects.

## Environment Configuration

Use the unified env pattern instead of scattered `ProcessInfo.processInfo.environment["KEY"]`:

- **EnvHelpers** (`Sources/SwiftStateTree/Support/EnvHelpers.swift`): Core parsing (`getEnvString`, `getEnvBool`, `getEnvInt`, `getEnvUInt16`, etc.).
- **Env keys**: Use constants from `*EnvKeys` enums to avoid typos and enable refactoring:
  - `EnvKeys` (SwiftStateTree): Reevaluation, Logging, Server (`LISTEN_BACKLOG`, `EVENT_LOOP_THREADS`, `WS_PONG_TIMEOUT_MS`: WebSocket keepalive, default 20000 ms, below the 30 s ping interval)
  - `NIOEnvKeys` (SwiftStateTreeNIO): JWT
  - `ProvisioningEnvKeys` (SwiftStateTreeNIOProvisioning): Provisioning
  - `TransportEnvKeys` (SwiftStateTreeTransport): Transport config

- **In-turn joins** (#69), read once at startup:
  - `JOIN_FLIP_BUDGET` (default 64): ready joins completed per committed sync phase at most; the rest wait for the next one, oldest first.
  - `JOIN_TIMEOUT_MS` (default 12000, 0 disables it; #104): the end-to-end join budget from the join request. The flip waits for what is left of it; out of budget, the join fails with `JOIN_DENIED` "Join timed out …" and its session is closed.
  - `JOIN_FLIP_TIMEOUT_MS` (deprecated, #104): when set, it still caps the flip wait inside the budget, with a warning.
  - `JOIN_HELD_EVENTS_MAX` (default 256) and `JOIN_HELD_EVENTS_MAX_BYTES` (default 262144): targeted events held for a joining session until its firstSync, at most. Over either, the join fails with `JOIN_EVENT_OVERFLOW` and its session is closed.
  - `JOIN_DEFERRED_INBOUND_MAX` (default 256) and `JOIN_DEFERRED_INBOUND_MAX_BYTES` (default 262144): frames a session sends while its join completes, waiting to be applied after OnJoin, at most. Over either, the join fails with `JOIN_INBOUND_OVERFLOW`, or after the join the session gets `INBOUND_OVERFLOW`; its session is closed.
  - `FINAL_FRAME_CLOSE_TIMEOUT_MS` (default 1000): how long a closing join error may take to be written before the session is closed anyway.

- **HTTP fetch (provisioning)**: Use `ProvisioningHTTPClient` (`Sources/SwiftStateTreeNIOProvisioning/ProvisioningHTTPClient.swift`) for control plane register/deregister. Cross-platform (AsyncHTTPClient, no `#if`).
  - **Prefer DTOs**: Use `jsonBody` with `Codable` structs (DTOs) instead of `jsonObject` with `[String: Any]`. DTOs provide type safety, align with API contracts (e.g. control plane ServerRegisterDto), and avoid serialization errors.
  - **Status checks**: Use `HTTPURLResponse.isSuccess` (2xx) instead of raw range checks; use `HTTPStatusCode` enum when branching on specific codes.

**Example** (GameServer):
```swift
let host = getEnvString(key: "HOST", defaultValue: "localhost")
let port = getEnvUInt16(key: "PORT", defaultValue: 8080)
if let provBaseUrl = getEnvStringOptional(key: ProvisioningEnvKeys.baseUrl) {
    middlewareBuilder.add(NIOLandHostConfiguration.provisioningMiddleware(...))
}
// For K8s/nginx: set PROVISIONING_CONNECT_HOST, PROVISIONING_CONNECT_PORT, PROVISIONING_CONNECT_SCHEME for client-facing connectUrl.
```

## Coding Style & Naming Conventions
- Swift 6.4+, macOS 15+; follow Swift API Design Guidelines and prefer `Sendable` on public types.
- **DTOs for API payloads**: Define `Codable` structs for HTTP request/response bodies instead of using `[String: Any]`. Align field names with the API contract (e.g. control-plane DTOs).
- Indent with 4 spaces; keep line length reasonable (~120 chars).
- Types: `UpperCamelCase`; methods/variables: `lowerCamelCase`; enums use verb-like cases for commands (`.join`, `.attack`).
- Place new game logic in `Sources/SwiftStateTree`; keep demo-only code inside `Examples/Demo`.
- **Return statements**: Omit `return` for single-expression functions; include `return` for multi-line function bodies.
- **Cross-Platform Compatibility**: Always prioritize cross-platform solutions over platform-specific code. Avoid `#if os(macOS)` or `#if os(Linux)` conditionals unless absolutely necessary (e.g., when platform-specific APIs are required and no cross-platform alternative exists). Prefer using Foundation APIs that work on both macOS and Linux (e.g., `objCType` instead of `CFGetTypeID`). When platform-specific code is unavoidable, document why and consider future alternatives.
- **Turn machine state is plain data**: a type a turn machine stores must be `@PlainData`, marked at its definition (in its own module, not through an extension elsewhere). The plain-data lint (`Tests/SwiftStateTurnsMacrosTests/PlainDataLintTests.swift`, run by `swift test`) refuses a hand-written `PlainData` conformance outside `SwiftStateTurns`, where the built-in types' conformances live. A standard-library or Foundation type that isn't plain, such as `ContinuousClock.Instant`, is replaced by the turn core's value type (`TurnInstant`). See [Plain data and tools](docs/turns/README.md#plain-data-and-tools). A machine's `Key`, `BarrierKey` and `FollowUpSlot` are `@TurnKey`: `@TurnKey` generates their `==` and `hash` (structural at every depth), so a second one in an unconstrained extension is a redeclaration, and the turn-key lint (`Tests/SwiftStateTurnsMacrosTests/TurnKeyLintTests.swift`) refuses a hand-written `TurnKey` conformance (#1169).

### Safe String Formatting (avoid C varargs pitfalls)
- **Avoid** C printf-style formatting with Swift objects: `String(format:)`, `NSString(format:)`, `printf/fprintf`, `NSLog`.
  - **Never use `%s` with Swift `String`/`Substring`**. `%s` expects a C string pointer and can crash in release builds.
- **Prefer**:
  - **String interpolation**: `print("rooms=\(rooms), bytes=\(bytes)")`
  - **SwiftLog `Logger`** with metadata for structured logs.
  - For fixed-width tables, build columns via padding/truncation helpers instead of `String(format:)`.
- **Allowed exception (with care)**:
  - `String(format:)` for **numeric/hex-only** formatting (e.g., `%.3f`, `%02x`) when all arguments are numeric primitives and the format string exactly matches the argument types.
  - If you must format a string with `String(format:)`, use `%@` (bridged object) or switch to interpolation.

### DeterministicMath Usage Guidelines
- **Never use Swift's built-in math functions** (e.g., `cos`, `sin`, `atan2`, `sqrt`, `pow`) in game logic code.
  - These functions are platform-dependent and may produce different results across macOS, Linux, and other platforms.
  - **Do not import `Darwin` or `Glibc`** for math functions.
  - Always use `SwiftStateTreeDeterministicMath` provided methods instead:
    - Angles: Use `IVec2.toAngle()` to get `Angle` from direction vectors.
    - Vector operations: Use `IVec2` methods (`normalizedVec()`, `scaled(by:)`, etc.).
    - Distance calculations: Use `Position2.isWithinDistance(to:threshold:)` or semantic type methods.
- **Never directly manipulate fixed-point scale (e.g., `/1000`, `*1000`)** in game logic code.
- **Never directly use `Int64` return values** from `IVec2` methods (e.g., `distanceSquared()`, `magnitudeSquared()`, `dot()`) in game logic.
- Always use semantic types (`Position2`, `Velocity2`, `Angle`) and their provided helper methods instead of raw `IVec2` operations when possible.
- If you find yourself doing manual fixed-point conversions or distance calculations, check if `SwiftStateTreeDeterministicMath` already provides a helper method:
  - Distance comparisons: Use `Position2.isWithinDistance(to:threshold:)` instead of `distanceSquared()` returning `Int64`.
  - Movement: Use `Position2.moveTowards(target:maxDistance:)` instead of manual direction normalization and scaling.
  - Vector operations: Use `IVec2.scaled(by:)` and `IVec2.normalizedVec()` instead of manual `/1000` conversions.
- **IVec2 methods returning `Int64` are for internal library use only** (collision detection, raycasting, etc.). Game logic should use semantic types (`Position2`, `Velocity2`) instead.
- If a needed helper method doesn't exist, **propose adding it to the DeterministicMath library** rather than implementing workarounds in game logic.
- This ensures code clarity, maintainability, and consistency across the codebase.

### Actor Reentrancy: keeper state changes only in turns
- Every `await` inside an actor is a point where other calls run and the actor's state can change. A decision based on actor state (a lookup, `isEmpty`, `isRunning`, "already joined", "session still connected") holds only until the next `await`.
- **The rule (the target; plan in `Notes/plans/2026-11-05-reentrancy-helpers.md`): keeper state is mutated only inside synchronous turns.** Async work is a request that goes out, and its result comes back as a turn input. The input's handler re-reads the current state and validates a ticket (a generation captured when the request went out); a stale input is rejected, not applied. This is the Elm architecture's `Cmd`/`Msg` split and Erlang/OTP's `gen_server` shape. A suspended keeper function never resumes to mutate keeper state.
  - A live keeper runs every path on its turn core. Not yet true for reevaluation keepers (#612), which still run as actor code that awaits and then mutates keeper state: their join, leave and takeover, their freeze drain, their initialization's replay-header check and replay before tick zero, and their tick replay.
  - The land-stop drain's post-await bookkeeping is a further exception until #522 moves it into a turn (a ticket captured when the stop starts; the drain's completion comes back as a server-originated turn input, #387).
  - After an action's resolvers no land state is mutated.
- **Outside turns** (adapter, transport, router, host, NIO, admin, reevaluation service), use the helpers in `Sources/SwiftStateTree/Support`:
  - `GenerationTable` / `Ticket`: capture a ticket before the `await`; act through `ifCurrent(ticket) { ... }`, whose closure is not `async`, so the check and the act are one synchronous segment. A `Task` started inside the closure escapes the guard.
  - `SingleFlight`: one shared in-flight task per key for create, start or destroy once.
  - `Lifecycle`: start/stop as a state machine set synchronously before the first `await`.
  - Never remove or overwrite keyed state by key alone from a callback that can outlive its instance; compare the ticket.
- Mail that the keeper must see before its next step (a failure found while closing the output gate) is posted to the core's mailbox (`post`, nonisolated, no await), which the next step takes first; an awaited submit can't promise that, because the keeper may run a step before the hop lands. The keeper's `landFailure` mail does this job (#1335 F5-0, replacing #732's `LandFailureMailbox`): a step that reads the land's failure takes the mailbox first (`Turn.takeMail`, lent to the step's body), and the flow engine takes it before its final check, so a failure posted while a step runs still stops that step's commit.
- Order-sensitive per-session or per-player work goes through one serial queue (the adapter's membership queue), not independent Tasks.
- **Handlers and flows:** a handler's or a #954 link's validate and apply run back-to-back in one turn segment; the framework never awaits between them, and a design that needs a wait moves it before validate (`Notes/design/handler-principles.md`, rule 2). From the decision to its effects and its reply is one turn: after the commit point nothing waits, no link body makes an effectful port call, and the calls the commit needs are made by the host in the commit's step, after the final check (rule 6).
- Tests for these paths force the interleaving with a hold at the `await` (`HoldPoints` in library code, `TestGate` in tests); they don't rely on timing. TSan does not catch this class (it is a logic race, not a data race).

### Task.sleep and safeTaskSleep
- `Task.sleep` is fine (#1176). No `Task.sleep` crash was ever reproduced; the old rule against it is withdrawn.
- Use `safeTaskSleep(for:)` / `safeTaskSleep(until:)` (in `Sources/SwiftStateTree/Support/SafeTaskSleep.swift`) when a duration may be huge or negative, or a deadline is far away:
  - `safeTaskSleep(for:)` converts a `Duration` to nanoseconds from `attoseconds`, so it doesn't trap past `Int64.max` seconds (#963), and clamps what `UInt64` nanoseconds can't hold.
  - `safeTaskSleep(until:)` sleeps in chunks of at most an hour and re-reads the clock after each wake.

#### Collision Detection Range Limits

##### ICircle (Invariants)
- **Coordinates**: Must be within `FixedPoint.WORLD_MAX_COORDINATE` (≈ ±1,073,741,823 fixed-point units, or ±1,073,741.823 Float units with scale 1000).
  - **Why Int32.max / 2?** The maximum possible difference between two coordinates is `Int32.max - Int32.min ≈ 4,294,967,295`, and `dx²` would be `1.844e19`, which exceeds `Int64.max (9.22e18)`. To ensure `dx² + dy² ≤ Int64.max`, we need `|dx| ≤ sqrt(Int64.max / 2) ≈ 2,147,483,647`. Since `dx = x1 - x2`, we need `|x| ≤ Int32.max / 2 = 1,073,741,823` to guarantee safety.
- **Radius**: Must be within `FixedPoint.MAX_CIRCLE_RADIUS` (≈ 2,147,483,647 fixed-point units, or 2,147,483.647 Float units with scale 1000).
  - **Why Int32.max?** Since `IAABB2` and `IVec2` use Int32 coordinates, and `boundingAABB()` needs to compute `center ± radius`, we limit radius to `Int32.max` to ensure the result can be represented as Int32.
- **Invariant enforcement**: `ICircle.init` automatically clamps radius to `MAX_CIRCLE_RADIUS`. Coordinates should be validated by the game logic to ensure they are within `WORLD_MAX_COORDINATE`.
- **Overflow handling**: All collision detection methods use `multipliedReportingOverflow` and `addingReportingOverflow` to detect overflow and handle it deterministically (conservative: treat as intersecting if radius overflow, no intersection if distance overflow).

##### IRay and ILineSegment (Upgraded)
- **Coordinates**: Must be within `FixedPoint.WORLD_MAX_COORDINATE` (≈ ±1,073,741,823 fixed-point units, or ±1,073,741.823 Float units with scale 1000).
  - **Upgrade**: Both `IRay.intersects(circle:)` and `ILineSegment.intersects(circle:)` now use direct distance calculation with Int64, avoiding the previous 46.34 unit limit.
  - **ILineSegment.distanceSquaredToPoint**: Also upgraded to use direct Int64 distance calculation.
- **Radius**: Circle radius must be within `FixedPoint.MAX_CIRCLE_RADIUS` to ensure compatibility.
- **Overflow handling**: All methods use overflow detection to handle edge cases deterministically.

##### IAABB2
- **No inherent coordinate limits**: `IAABB2` itself uses only simple comparisons (min/max checks) and does not compute squared distances, so it has no inherent overflow risk.
- **Interaction with other collision types**: When `IAABB2` is used with other collision types:
  - `ICircle.intersects(aabb:)`: Uses direct Int64 distance calculation, supports up to `WORLD_MAX_COORDINATE` (≈ ±1,073,741.823 Float units).
  - `IRay.intersects(aabb:)`: Uses slab method (no distance calculation), supports full `Int32` coordinate range.
- **Note**: The previous 46.34 unit limit was due to `ICircle.intersects(aabb:)` using `IVec2.distanceSquared`, but this has been upgraded and the limit no longer applies.

##### Normal game scenarios
- Most games will never approach these limits. `WORLD_MAX_COORDINATE` (≈ 1 million Float units with scale 1000) is very large for most 2D games.
- Be aware when designing very large worlds or using extreme coordinate values. Use `FixedPoint.clampToWorldRange()` to ensure coordinates are within safe bounds.

## Testing Guidelines
- **Framework: Swift Testing** (Swift 6's new testing framework, not XCTest).
- **Test modules**: `SwiftStateTreeTests` (core), `SwiftStateTreeTransportTests` (transport), `SwiftStateTreeNIOTests` (NIO), `SwiftStateTreeMacrosTests` (macros), `SwiftStateTreeDeterministicMathTests` (deterministic math), `SwiftStateTreeTestingTests` (the determinism check and the keeper's test harness), `SwiftStateTurnsTests` (the turn core).
- Add tests under appropriate test module, mirroring the type under test (e.g., `StateTreeTests.swift`).
- Use `@Test` attribute with descriptive names: `@Test("Description of what is being tested")`.
- Use `#expect()` for assertions instead of `XCTAssert*`.
- Use `Issue.record()` for test failures that should be reported.
- Name test functions with clear intent; prefer arranging with setup/act/assert comments when logic grows.
- Use Arrange‑Act‑Assert structure; keep test files suffixed with `*Tests.swift` matching the type under test.
- When adding public APIs or core game logic, add/refresh tests and run `swift test` before sending changes out.
- Aim to cover new public APIs and concurrency paths; avoid shared mutable state between tests.
- **No wall-clock waits.** Don't poll state against a deadline or sleep until something has happened: step the loop (`stepTickOnce()`), await the real completion (`awaitInitialization()`, a task's `value`) or hold the code at the point (`HoldPoints`, `TestGate`). See `Notes/solutions/2026-11-05-hold-points-not-timing-in-race-tests.md`.
  CI enforces it (`scripts/lint-wall-clock-tests.sh`, #457): a new `while`/`guard` against `ContinuousClock.now` or `Date()`, a `Task.yield()` spin, or a sleep inside a `while`, `repeat` or `for … in` loop in `Tests/` or `Examples/*/Tests` fails the `wall-clock-tests` job. Existing polls are counted in `scripts/wall-clock-baseline.txt`, which only goes down, except for a raise whose reason the PR states (`Baseline raised: …`, below); after rewriting a poll, run `scripts/lint-wall-clock-tests.sh --write-baseline` (#458). A deliberate site (a stuck resolver) carries `// wall-clock: <reason>`.
  Prefer an event (`TestGate`, `HoldPoints`) to `pollUntil`. Use `pollUntil` (a condition poll with a 60 s hang bound) only where no event exists: each call is counted (`poll-helper`), so a new one raises the baseline and the PR states why (for example "no event to await"). A polling helper (a function whose body sleeps in a loop) is counted the same way: each call to it is a `helper-poll` hit (#472), in its own file for a `private` helper and in every file of its test target otherwise, so a new caller raises the baseline too.
- **Wall-clock tests** that measure real time on purpose (the cadence smoke) go in a suite gated on `WALL_CLOCK_TESTS=1`, so the parallel `swift test` skips them. Run them in a process of their own: `WALL_CLOCK_TESTS=1 swift test --no-parallel --filter WallClockCadenceSmokeTests`. CI runs that as its own step and fails when the test didn't run.
- **WebClient tests**: `cd Examples/Demo/WebClient && npm test` (uses vitest for Vue component and business logic tests).
- **Automated E2E Testing (CLI)**: 
  **Quick Command**: When user says "執行 e2e 測試" or "run e2e tests", AI should:
  1. **Start DemoServer**: `cd Examples/Demo && swift run DemoServer` (run in background, default: json encoding).
  2. **Wait for server**: Wait 2-3 seconds for server to start.
  3. **Run E2E tests**: `cd Tools/CLI && npm test` (runs protocol tests + counter/cookie E2E tests in both jsonObject and opcodeJsonArray modes).
  4. **Note**: Tests automatically start servers with correct encoding modes via environment variables.
  5. **Verify results**: All tests must pass. If any test fails, investigate and fix before proceeding.
  
  **Full Test Suite** (including game tests):
  1. **Start DemoServer**: `cd Examples/Demo && swift run DemoServer`.
  2. **Start GameServer** (optional): `cd Examples/GameDemo && swift run GameServer` (runs on same port 8080, different endpoint).
  3. **Run all tests**: `cd Tools/CLI && npm run test:e2e:with-game` (requires both servers running).
  
  **Test Coverage**:
  - ✅ **Core Features**: Actions, Events, State Sync, Error Handling, Multi-Encoding
  - ✅ **Lifecycle**: Tick Handler, OnJoin Handler
  - ⚠️ **Partial**: Per-Player State, Broadcast State (single client only)
  - ❌ **Not Covered**: Multi-Player Scenarios, OnLeave Handler (requires disconnect testing)
  
  **Important Notes**:
  - AI must ensure all tests pass before submitting PRs.
  - **Encoding Modes**: Tests run in all four encoding modes (`json`, `jsonOpcode`, `opcode`, `messagepack`). DemoServer automatically switches encoding based on `TRANSPORT_ENCODING` environment variable:
    - `TRANSPORT_ENCODING=json` → JSON messages + JSON object state updates
    - `TRANSPORT_ENCODING=jsonOpcode` → JSON messages + opcode JSON array state updates
    - `TRANSPORT_ENCODING=opcode` → opcode JSON array messages with positional payloads (payload compression) + opcode JSON array state updates
    - `TRANSPORT_ENCODING=messagepack` → MessagePack binary encoding for both messages and state updates
  - When running tests manually, ensure the server is started with the matching encoding mode.
  - Each test uses unique land instance ID to ensure clean state.
  - Tests verify exact state values (not ranges) for precision.
  - **Connection Info**:
    - **Base URL**: `http://localhost:8080`
    - **WebSocket Endpoints**:
      - `cookie`: `ws://localhost:8080/game/cookie` (DemoServer)
      - `counter`: `ws://localhost:8080/game/counter` (DemoServer)
      - `hero-defense`: `ws://localhost:8080/game/hero-defense` (GameServer)
    - **Admin Keys**: 
      - DemoServer: `demo-admin-key`
      - GameServer: `hero-defense-admin-key`
  - **Proactive Testing**: AI agents are encouraged to create new JSON scenarios in `Tools/CLI/scenarios/` (organized by Land subdirectories) to verify specific features or bug fixes. These scenarios should use the `assert` step to ensure correctness.

## Commit & Pull Request Guidelines
- Messages: short imperative summaries (`Add room snapshot hook`, `Fix attack damage clamp`).
- PRs: describe intent, note new APIs, list test coverage (`swift test` output), and include manual steps for demo changes.
- A PR that raises a count in `scripts/wall-clock-baseline.txt` (CI prints `BASELINE RAISED: <file> <rule> a→b`) states why in its body: `Baseline raised: <file>: <reason>`. Every other PR touching tests writes `Baseline raised: none`.
- Keep changes scoped; separate library additions from demo tweaks when possible.
- The merge verdict is main's copy of `scripts/pr-ci-status.sh` (`git fetch origin && git show origin/main:scripts/pr-ci-status.sh | bash -s <n>`) exiting 0, never the pull request's own copy. A prose-only push to a ready pull request reuses the previous head's full run (#1061; `scripts/ci-prose-paths.txt`), and a code file that reads a `.md` file names the exclude that covers it with a `// ci-prose: <exclude>` annotation (`scripts/check-prose-readers.py`).
- **AI CLI Operations**: When AI agents perform git operations (commit, rebase, merge, etc.) or any CLI commands through tools, all commit messages, branch names, and command outputs must be in English. This ensures consistency and compatibility across different environments and tools.

## Security & Configuration Tips
- Demo server is for local use; avoid committing secrets or tokens.
- Validate inbound WebSocket payloads in transport layer before processing.
- Run `swift build -c release` to catch availability or concurrency issues before tagging.

## Communication & Notes
- Respond in the user's language; keep code comments and examples in English.

## Documentation
- `docs/`: Official, complete documentation for users and developers.
- `Notes/`: Development notes and design documents; may contain outdated or incorrect information.
- `Notes/plans/`: Implementation plans and technical memos for specific features or refactors. AI agents store their task-specific plans here:
  - Name a plan `YYYY-MM-DD-<topic>.md` (an optional Chinese companion is `YYYY-MM-DD-<topic>.zh-TW.md`). Longer design specifications go in `Notes/plans/specs/`.
  - Add a row for a new plan to the status index `Notes/plans/README.md` (status `open`), and update that row when the work merges (`done`, `partial` with the open steps, or `superseded` by a named plan), citing the PR or commit.
  - The index merges with git's union driver (`.gitattributes`): a local `git merge origin/main` keeps both sides' rows instead of a conflict, and a row the other side changed comes out twice. Keep the current version of a duplicated row; `scripts/check-plan-index.sh` (in `scripts/pre-push-checks.sh`, and in CI's Plan index workflow on a push or pull request to `main` or `exp/**` that changes the index, the check or the workflow, index-only changes included) fails until each plan has one row. GitHub's own mergeability check doesn't use the driver, so a PR can still show a conflict there: merge `main` in locally.
  - Every plan, and every new revision of one, has a `## Probes` section. When a design point depends on how Swift or the existing code behaves (defer and return order, reentrancy, generics, what compiles), write a small probe and keep it as files next to the plan, instead of arguing the point in prose:
    ```
    Notes/plans/probes/<plan-file-stem>/
      P1-<slug>.swift     # the probe: one file (or .py, .sh); or P1-<slug>.md naming a throwaway test and its source
      P1-<slug>.out       # its output as observed; first line: `# commit <40-hex sha> · <swift --version first line>`
                          # (a .py or .sh probe records its interpreter's version there instead: `Python 3.13.18`, `GNU bash, version 5.2.37`)
    ```
    The Probes section lists each probe by its path, with a one-line answer. The `.out` file is where the output is quoted: it records the commit and toolchain the probe ran at, and the lines after the header are what the program printed. A one-file `swiftc` probe starts with `// probe: swiftc` (a standalone program, no package imports); `Notes/plans/probes/_example/` shows the form. Write the compiler flags it was run with after the marker (`// probe: swiftc -O -parse-as-library`; Swift 6 mode unless the flags name a `-swift-version`) and append `, output varies` when its output isn't deterministic (timings): CI's Plan index workflow reruns every marked probe with `scripts/rerun-plan-probes.sh` on the pinned Linux image, diffs its stdout against the `.out` lines after the header (lines starting with `#` or `$` are skipped, so a compared probe must not print such lines), only checks the exit status for `-typecheck` and `output varies` probes, and fails on a mismatch. If no probe is needed, say why in one line: `Probes: none — <reason>` (a hyphen or a colon may stand in for the dash; for example `Probes: none — a pure data move proved by the existing tests`, or `Probes: none — status update` for a progress or anchor tick). A review treats a missing section, or prose where a probe would settle the point, as a must-fix. An entry that defers the probe ("red tests in the PR", "will probe later") is not a probe: a deferred acceptance test belongs in the plan's test section. Plans merged before this form keep their inline probes; it applies to new plans and to the entries a new revision adds.
  - `scripts/check-plan-probes.sh` checks the structure, not the content: it fails on a new plan without a Probes section, and on a changed plan whose change adds no Probes entry; it fails when an entry names a `Notes/plans/probes/` path (from the repository root) that doesn't exist, when a probe isn't a pair (a named `.swift`, `.md`, `.py` or `.sh` needs its `.out`, a named `.out` needs its source, and the output kept in another file doesn't count), when an `.out` lacks the commit header or any output after it, when the header's commit isn't reachable from `HEAD` or a remote branch (a commit an amend left behind passes `git cat-file` but not CI), when an entry cites `_example/`, which shows the form and is no plan's evidence, and when the entries name no probe file and have no `Probes: none — <reason>` line. A `none` whose reason defers the probe itself by phrase (`will probe later`, `the probe is deferred`, `red tests in the PR`) fails too, and the failure prints the phrase it matched; a status line that says a design step is `deferred to #612` is fine, and a bare `Probes: none` is told it needs a reason. A change to probe files checks the plans that name a file in the changed directory (#1137 part 2), the plans the change also edits included: a push can't delete or break a merged plan's probe, and a probe file no plan names yet passes; editing a legacy probe directly in `Notes/plans/probes/` checks the plans that name it too. Review judges whether the evidence settles the point. CI's Plan index workflow checks each push on its own (since the branch's previous head, or the target branch's merge base for an opened pull request or a force push), so every revision needs its entry; `scripts/pre-push-checks.sh` checks against `origin/main`'s merge base.
  - Every new plan has a `## Pull requests` section that says how its implementation ships: one row or line per pull request, naming the items it carries (issues, plan steps, D-rows), one commit each. Small items in the same area (the same files, or the same plan step) ship in one pull request; an item gets a pull request of its own only when it needs a maintainer trade-off, a host A/B, is large, or blocks other work, and its row says which. A plan with no implementation (a status update, a decision record, a measurement plan) writes `Pull requests: none — <reason>`. A revision that adds or regroups implementation steps updates the section, and adds one if the plan has none. Review checks the grouping when it reviews the plan. `scripts/check-plan-probes.sh` fails a new plan with neither the section nor a `none` line with a reason; plans merged before this rule keep their form.
  - A claim in a plan about what the turn core or the flow engine does ("if the final check fails, …", "a refused query …", "`runOwed` may …") cites the line that does it: a row of `Notes/design/engine-contracts.md`, or the source `path:line` at the plan's base. A claim with no line is an assumption, marked so, until a probe settles it. Review treats an uncited engine claim that a design step rests on as a must-fix. A review that finds a plan assumed the opposite of the engine adds the contract to that index (2026-12-18: B3-1c PR 2's T4 assumed a settled step rolls back its model writes; Flow.swift's `settle` keeps them).
  - A plan is a record, not maintained documentation. Don't rewrite an old plan to match the code; mark it superseded and write a new one.
- `Notes/solutions/`: Reusable lessons from solved problems (bug classes, traps, measurement pitfalls, testing practices), one per file with YAML frontmatter, indexed in `Notes/solutions/README.md`. The index is generated from each entry's `title:`, `date:` and `tags:`: after adding or changing an entry, run `scripts/solutions-index.py` (the pre-push check and CI run it with `--check`).
  - Before designing a fix, search it for the symptom or bug class (`grep -l -i '<keyword>' Notes/solutions/*.md`).
  - When a fix carries a reusable lesson (a cause that could recur elsewhere, a trap that took more than one attempt, a review finding that names a rule), add an entry and its index row in the same change.
- `deep-research/`: Experiment data only, one folder per experiment with its own README. Plans for an experiment go in `Notes/plans/` like any other plan.
- Drafts, plans and strategy notes for publications don't belong in this repository.

### Bilingual Documentation
- **README**: `README.md` (English, default) and `README.zh-TW.md` (Traditional Chinese)
- **Documentation files**: English versions use original filenames (e.g., `docs/index.md`), Chinese versions use `.zh-TW.md` suffix (e.g., `docs/index.zh-TW.md`)
- **When modifying documentation**: Always check and update both language versions to keep them in sync
  - If adding new content, translate it to both languages
  - If updating existing content, ensure both versions reflect the same changes
  - If fixing errors, apply fixes to both language versions
- **Language switching**: Each documentation file should include language switching links at the top (e.g., `[English](file.md) | [中文版](file.zh-TW.md)`)
- **Internal links**: 
  - English files should link to other English files (`.md`)
  - Chinese files should link to other Chinese files (`.zh-TW.md`)

## Code Comments & Documentation
- **All code comments must be in English** (including `///` documentation comments and `//` inline comments)
- This applies to all source files in `Sources/` directory
- Documentation comments should follow Swift API Design Guidelines
- Use clear, concise English for all code annotations

## Debugging & Troubleshooting

When encountering bugs, test failures, or unexpected behavior, refer to the comprehensive debugging guide:

**📖 See: `Notes/guides/DEBUGGING_TECHNIQUES.md`** for detailed debugging techniques, Swift build system reference, and common debug patterns.

### Quick Reference

**When debugging gets stuck:**
1. **Refer to the guide**: `Notes/guides/DEBUGGING_TECHNIQUES.md` contains:
   - Code search techniques (`codebase_search`, `grep`, pattern matching)
   - Data flow verification methods
   - Incremental testing strategies
   - Swift build system reference (`-c release`, build configurations)
   - Common debug patterns and solutions
   - Real-world examples from this project

2. **Use systematic debugging skill**: `.agent/skills/Superpowers/systematic-debugging/` for structured approach

3. **Check platform differences**: macOS vs Linux (tools, Swift runtime bugs, etc.)

4. **Test in both modes**: Always test in both `debug` and `release` builds (`swift build -c release`)

**Swift Build System Quick Reference:**
- `swift build`: Debug build (default)
- `swift build -c release`: Release build (optimized, for production/benchmarks)
- `swift run -c release ServerLoadTest`: Run with release configuration
- `swift test -c release`: Run tests in release mode
- **Important**: Release builds can expose bugs not visible in debug (e.g., `String(format:)` with `%s` and a Swift `String`)
