#!/usr/bin/env bash
# The turn core's rules that the compiler can't check (Notes/plans/2026-11-18-swift-state-turns-core.md §7).
#
# The authoritative check is the Swift Testing lints on SwiftSyntax's tree: PlainDataLintTests
# (plain-data) and TurnRulesLintTests (let-core, let-mailbox, domain, machine-file, isolated,
# unchecked-state, table-key, the allow markers and the two lists below), under
# Tests/SwiftStateTurnsMacrosTests/. This script stays as a fast pre-filter for the pre-push
# checks (no build): it reads lines, so an unclosed block comment holding
# triple quotes, nested block comments, code after a closing triple quote, a raw string `#"\"#`
# or code inside an interpolation can hide a violation from it. It keeps no state across lines, so
# any block comment that spans lines can trip it, and so can the tail of a nested one. A pass here
# is not a pass; the tests decide. Its copies of ALLOW_MARKERS and
# ISOLATED_BOUNDARIES are kept equal to the tests' by `TurnRulesLintTests.scriptListsMatch`,
# which compares paths and counts: change a list in both places. `facade` has no test; it lives here.
# `flow-act` (no nonisolated(unsafe) or @unchecked Sendable in a flow worker's body, D64) is the
# tests' alone: a line reader can't tell which closure a line is in.
#
# Per Swift file under Sources/, Tests/ and Examples/ (comments and string literals ignored; a
# declaration whose header spans several lines is read as one):
#
#   plain-data   moved to a test on SwiftSyntax's tokens: Tests/SwiftStateTurnsMacrosTests/
#                PlainDataLintTests.swift (no hand-written `_plainDataCheck` or PlainData
#                conformance outside Sources/SwiftStateTurns, no PlainDataCheck in code, no
#                declaration named after a standard wrapper the expansion pins). Its `lint-allow`
#                markers are still validated and counted here, one per line.
#   turn-key     a test on SwiftSyntax's tokens: Tests/SwiftStateTurnsMacrosTests/
#                TurnKeyLintTests.swift (outside Sources/SwiftStateTurns: no hand-written TurnKey
#                conformance or _turnKeyCheck, no TurnKeyCheck, no alias of TurnKey; #1169). A
#                key's == and hash are the macro's members. It has no `lint-allow` marker.
#   domain       a type that conforms to DomainMember (in its declaration, in an extension in any
#                file, or through a protocol that refines it, to any depth) declares `let domain`
#                as a member of its declaration outside any `#if` (a binding that holds in one
#                configuration only is none), no other `domain` (a `var` or a computed property,
#                in the type, in any extension of it, or in an extension of DomainMember or of a
#                refining protocol), and no `unownedExecutor`: the conformance supplies it, so a
#                member can't take another executor than its domain's (#1533). The conformance
#                itself is on the actor's own declaration: one written in an extension is a
#                finding, since a retroactive one can give an actor declared elsewhere (another
#                module, which no lint reads) a domain nothing here checked. `static` members
#                don't count; escaped identifiers are their names. No lint-allow marker covers
#                it. The files of the core targets are exempt: they declare the protocol and its
#                default. This script is a best-effort pre-push check; the SwiftSyntax reader
#                (TurnRulesLintTests) is the gate, and what this one misses is marked `swift-only`
#                in Tests/Fixtures/DomainRule/bad/expected.txt, which --self-test reads: the script
#                must report exactly the other expectations and silence on the good fixtures.
#                Limits of both: a refinement through a `where Self: DomainMember` clause, a
#                conformance through a typealias and one in another module (or `@retroactive`)
#                aren't seen, and an actor of another module can return the right stored `domain`
#                and declare its own executor: only the run-time check of PR 4's handles catches
#                that. Limits of this script alone: an extended type's name split by white space or
#                a comment (`extension Box . A`) reads as `Box`; a type opened on another
#                declaration's line (`enum E { actor A: … }`), a member opened on an extension's
#                header line, and the members after a nested conformer's body aren't read; a block
#                comment is blank only when it opens and ends outside a string.
#   let-core     a type that conforms to TurnActor (in its declaration or in an extension, in any
#                file) declares `let core` as a member of its declaration, and no `var core`
#                member anywhere (the protocol can't require a stored `let`).
#   let-mailbox     a TurnActor's `mailbox` member (in its declaration or an extension) is a stored
#                `nonisolated let mailbox` with no initial value, and every assignment to it in the
#                type's body reads `core.mailbox`: the actor stores the core's own mailbox, never a var,
#                a computed property or another value (#725). No lint-allow marker covers it, so a
#                test actor that replaces its core can't also take mail.
#   machine-file no task (`Task {`, `Task(…)`, `Task<…>`, `Task.init`, `Task.detached`),
#                `nonisolated(unsafe)` or `@unchecked Sendable` in a machine's file, outside
#                Sources/SwiftStateTurns: a machine's file holds its steps, and its steps start
#                no work and share nothing. A file is a machine's when it spells a `TurnMachine`
#                conformance in a declaration's or an extension's clause, or names a turn as an
#                `inout` type on any line (`inout Turn<…>` or `inout MailTurn<…>`, qualified or
#                not: a step's parameter, also on a line of its own, a closure type, a
#                typealias): only a step is handed one. `@TurnMachine` writes the conformance, so most machines spell no clause
#                (#954 step 2b); the rule reads the turn parameter, never the attribute, so no
#                spelling of the attribute (qualified, with arguments, a modifier after it) can
#                hide a machine, and a machine whose steps live in another file than its
#                declaration (the keeper: `KeeperModel.swift` declares it, `KeeperMachine.swift`
#                holds `handle`) is covered where its steps are. The limits: a file that only
#                declares a machine's stored data, with its steps elsewhere, is not a machine's
#                file; a step that takes its turn through a typealias (`typealias StepTurn =
#                Turn<M>`, then `inout StepTurn`) isn't seen, here or in TurnRulesLint; and this
#                pattern reads one `.` qualifier (`SwiftStateTurns.Turn`) and no module selector
#                (`SwiftStateTurns::Turn`), where TurnRulesLint's SwiftSyntax reader takes any
#                tokens after `inout`. The tests decide, so the difference is safe: don't tune one
#                reader to match the other. The files read, for every rule: Sources/, Tests/,
#                Examples/ and Benchmarks/, the trees check-turns-generic-machines.py reads too.
#   isolated     no `assumeIsolated` outside the boundary files listed below, and no more calls in
#                a listed file than its count.
#   unchecked-state  each stored var of the classes in scripts/turns-unchecked-state.txt
#                carries `@exclusivity(unchecked)` under exactly
#                `#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED`, on the three lines above it (#621), unless
#                it is the first member under `#if DEBUG` (a debug-only var, which keeps the checks;
#                comment and blank lines may come between, as TurnRulesLint reads them), and
#                no `@exclusivity(unchecked)` there sits under any other line or inline on a
#                declaration (inline it is unchecked in debug builds too). A stored var is a `var`
#                member with an initial value, or whose brace (on its line or the next) holds
#                observers (`didSet`, `willSet`), or with neither a value nor a getter's brace,
#                whatever its modifiers (`lazy`, `private(set)`, `final`). A missing one
#                isn't unsafe, only a release-build slowdown: every use of that var pays the
#                runtime exclusivity check. Debug builds, and release builds with
#                `-Xswiftc -DTURNS_EXCLUSIVITY_CHECKED`, keep the checks.
#   entry-pairing  every function in Sources/SwiftStateTurns/TurnActor.swift that calls
#                `beginEntry(` has `defer { endEntryIfOpen(…) }` (or the queries' form,
#                `defer { if began { endEntryIfOpen() } }`) on a line before that call, so each
#                entry it opens is ended, and its owed commands handed off, on every return
#                (#546 B3-1c 0a, plan § H1).
#   table-key    one key type per `GenerationTable` (#1198): under Sources/ and Examples/, no key
#                type `X` keys two tables, so a ticket of one table is a compile error at another's.
#                A table is a `var`/`let` binding (each of `var a = …, b = …` and of `;`-separated
#                declarations) that builds one: annotated `GenerationTable<X>` with no initial
#                value, with observers, or with `.init(…)` or `GenerationTable<X>(…)`; or
#                initialized by `GenerationTable<X>(…)` (`.init(…)` too). A copy, a getter, an
#                optional, a collection or a closure type builds none. A line ending in `=` or `:`
#                is read with the next. Keys are compared as spelled. The differences from
#                TurnRulesLint: a key named as a generic parameter (`<Key: …>` after `struct`,
#                `class`, `enum`, `actor`, `func`, `init`, `subscript` or `typealias`) or an
#                `associatedtype` anywhere under Sources/ and Examples/ is skipped (this reader
#                doesn't scope them); a declaration split elsewhere than after `=` or `:` isn't
#                joined. No lint-allow marker covers it.
#   facade       in the file that declares `enum KeeperOwner` (the keeper's facade, #700 K2 plan
#                §3; Sources/SwiftStateTree/Runtime/KeeperOwner.swift since K2-2), on
#                `LandKeeper`'s declaration and its extensions there:
#                - every `public` or `package` entry (func, var, subscript; not init) is one
#                  forwarding expression: `live.…` (`return`, `try` and `await` before it are
#                  fine), a `get` accessor holding one, or a `switch owner` whose every arm is
#                  one forwarding expression to a name its pattern binds. An entry that does
#                  other work fails, a guard or an `if` before the forward included. A file
#                  may have as many unforwarded entries as FACADE_EXCEPTIONS lists for it;
#                - every `assumeIsolated` in the file is `live.assumeIsolated`;
#                - no stored `var` member besides `owner`, and no `nonisolated(unsafe)` member.
#                Known limits: a check moved into a helper that the forward calls, or a
#                `let` of a class with mutable state, passes; so does an extension of the
#                facade in another file.
#
#   task         a ratchet on unstructured tasks in the library (#1253): under Sources/, the count of
#                `Task`, `Swift.Task`, `Task.detached` and `Task.immediate` starts per file may not
#                rise above its row in TASK_COUNTS (`path count reason`, so a new one in a listed
#                file, or in an unlisted file, fails). A start is one of those, optional generics
#                (`Task<Void, Never>`), then call arguments (one level of nested parentheses) and
#                the trailing closure's brace, or `operation:` among the arguments, or the brace
#                itself; a file is read as one text, so a call split over lines counts. A count
#                that fell only prints a hint to lower the row. Tests/, Examples/ and
#                Benchmarks/ are not counted. Script only: no TurnRulesLint twin, and no
#                lint-allow marker.
#
# Every finding the script prints is followed by two indented lines, `  why: ...` and
# `  instead: ...` (the `hint_for` table below), added after the check; the finding's own
# first line is the check's. The self-test compares the two and checks each finding gets both.
#
# A deliberate site (a test that shows at run time what a rule refuses) carries
# `// lint-allow: turns-<rule>: <reason>` on its line, or on any line of a multi-line header. A
# marker is accepted only under Tests/, with a reason of at least ten characters, and in a file
# listed in ALLOW_MARKERS with no more markers than its count.
#
# A list grows only in a change that adds the rule or runtime path its markers witness, with
# each marker mapped to the code it guards; a marker goes when that code goes. A count below
# its listed value fails until the list is lowered in the same change.
#
# Usage: scripts/lint-turns.sh [--self-test] [repo root]

set -euo pipefail

# Boundary files that enter another actor's isolation synchronously, with their call counts and
# the reason each may.
ISOLATED_BOUNDARIES='
Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift 8 the keeper calls the adapter inside its turn (the settle phase, and the in-step admission and the in-step retirement of a turn core included, and the keeperAttached call of the attach step, #1522), on their shared executor
Sources/SwiftStateTreeTransport/TransportAdapter.swift 5 the adapter submits sync streams into its keeper, a flow worker act (B2-1) asks its keeper for a sync ticket and a sync turn, and a nested entry into its core is refused through its keeper, on their shared executor
Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift 3 the adapter flow access (D64, B2-1) has two sync acts, B3-1b added disconnect detach and clear, and B3-2b added one join start act. #546 B3-3d 1c-2c removed the seven join end acts and B3-1c PR 2 removed the flip timeout act added in B3-2c. B3-1c PR 3 removed the join start act, and PR 4 the disconnect detach and clear. The debug nested-entry probe accounts for the third access
Tests/SwiftStateTreeTransportTests/AdapterDomainTests.swift 1 the real adapter, the keeper, its core and a member of the keeper domain share one executor, so the test crosses between every two of them synchronously (#1533 PR 3)
Tests/SwiftStateTreeTransportTests/AdapterRecoveryTests.swift 3 the recovery reporter samples the adapter and keeper cores synchronously on the shared executor the tests verify (#1625 P9)
Tests/SwiftStateTreeTransportTests/NestedEntryRetirementTests.swift 2 the borrow trace samples the adapter core synchronously in its own hooks, on the shared executor (#1625 PR C)
Tests/SwiftStateTreeTests/KeeperDomainTests.swift 1 two members, the core, a forwarder and the keeper share one executor, so the test crosses between every two of them synchronously (#1533 PR 3)
Tests/SwiftStateTurnsTests/DomainMemberTests.swift 3 the members of one domain share its executor, so the test crosses between them synchronously in both directions, with a TurnActor too (#1533 PR 2)
Tests/SwiftStateTurnsTests/NestedEntryTests.swift 1 the nested entry tests synchronously enter a sibling on the same domain executor from a held step (#1625)
Tests/SwiftStateTurnsTests/Support/OwedMember.swift 3 the owed-command rows enter a sibling member synchronously from a step, and a command crosses into another member, one whose machine owes nothing included, to show that the C5 trap of 0a stops it (#546 B3-1c 0a)
Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift 1 a sibling on the same domain injects a current-incarnation completion after detach and before cancellation (#1625 A3)
Tests/SwiftStateTurnsTests/Support/FlowProbeActor.swift 1 the probe flow access (D64) reads the actor model inside a worker act, which runs on the actor
Sources/SwiftStateTree/Runtime/KeeperOwner.swift 1 the synchronous keeper entries forward to its core on the executor they share (4d-5)
'

# Files under Sources/ that start unstructured tasks (`Task {`, `Task.detached {`), with their
# counts and where each is for. A count may only fall; lower its row in the change that removes a
# task. A new task in the library goes through the helpers in Sources/SwiftStateTree/Support
# instead (see the `task` hint).
#
# Known limits (a start the reader can't tell from other code, or can't see): a task made through
# a typealias or a local alias of `Task`, `Task.init {`, and arguments nested deeper than one
# level of parentheses aren't seen; and a function that returns `Task<…>` and opens its body on
# that line (`-> Task<Void, Never> {`) is counted as a start, as it has been since the rule began,
# so its file's row includes it. The tests (SwiftSyntax) don't read this list.
TASK_COUNTS='
Sources/SwiftStateTree/Resolver/ResolverExecutor.swift 4 existing at #1253
Sources/SwiftStateTree/Runtime/KeeperOwner.swift 5 existing at #1253
Sources/SwiftStateTree/Runtime/KeeperTestPort.swift 2 existing at #1253
Sources/SwiftStateTree/Runtime/LandKeeper+StepTicks.swift 4 stepTicks drives a loops-off land from outside the keeper: the call, the join wait and the call watcher touch no keeper state (#954 5c)
Sources/SwiftStateTree/Runtime/KeeperTurnSide.swift 1 existing at #1253
Sources/SwiftStateTree/Runtime/LandKeeper+ReplayLegacy.swift 2 existing at #1253
Sources/SwiftStateTree/Runtime/LandKeeper.swift 17 existing at #1253
Sources/SwiftStateTree/Runtime/LiveLandTurns.swift 6 existing at #1253, plus the DEBUG hold of the mail of an attempt at the hold points of the facade (#546 cut 1, 1c-3): it posts after the hold and writes no keeper state
Sources/SwiftStateTree/Runtime/ReevaluationRecorder.swift 2 existing at #1253
Sources/SwiftStateTree/Runtime/ReevaluationRecorderService.swift 4 existing at #1253
Sources/SwiftStateTree/Support/Deadline.swift 2 existing at #1253
Sources/SwiftStateTree/Support/SingleFlight.swift 2 existing at #1253
Sources/SwiftStateTreeBenchmarks/main.swift 1 existing at #1253
Sources/SwiftStateTreeNIO/HTTP/NIOHTTPRequestHandler.swift 1 existing at #1253
Sources/SwiftStateTreeNIO/HostShutdown.swift 2 existing at #1253
Sources/SwiftStateTreeNIO/InboundTaskChain.swift 1 existing at #1253
Sources/SwiftStateTreeNIO/NIOLandHost.swift 4 existing at #1253
Sources/SwiftStateTreeNIO/NIOLandServer.swift 3 existing at #1253
Sources/SwiftStateTreeNIO/NIOWebSocketServer.swift 3 existing at #1253; two are the Lifecycle start and stop tasks (#101)
Sources/SwiftStateTreeNIO/ReevaluationFeature.swift 1 existing at #1253
Sources/SwiftStateTreeNIOProvisioning/ProvisioningMiddleware.swift 1 existing at #1253
Sources/SwiftStateTreeReevaluationMonitor/ReevaluationRunnerService.swift 2 existing at #1253
Sources/SwiftStateTreeTesting/DeterminismCheck.swift 3 test driver: the join call and its tick-wait race, no keeper state, #954 5c
Sources/SwiftStateTreeTesting/KeeperTestHarness.swift 4 existing at #1253, and the deinit that releases the harness parks in the core: a sync deinit cannot await the core, no keeper state, #1154
Sources/SwiftStateTreeTesting/KeeperReplay.swift 1 test driver: the replay tick loop raced against its hang bound, no keeper state, #1319
Sources/SwiftStateTreeTransport/AdapterTestPort.swift 2 the settle wait bounded as in KeeperTestPort: the call and its timer, which only cancel the call and touch no adapter state (#1626 b)
Sources/SwiftStateTreeTransport/Diagnostics/TransportProfilingActor.swift 2 existing at #1253
Sources/SwiftStateTreeTransport/LandManager.swift 4 existing at #1253
Sources/SwiftStateTreeTransport/LandRouter.swift 5 existing at #1253
Sources/SwiftStateTreeTransport/OutboundWriter.swift 3 existing at #1253
Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift 4 existing at #1253, plus the refused-nested fallback of a writer drop (#546 B3-1c PR 1 commit 5, plan #1698 §4, row O6): a task that only makes the writersDropped answered entry, whose step does every write
Sources/SwiftStateTreeTransport/TransportAdapter+Profiling.swift 2 existing at #1253
Sources/SwiftStateTreeTransport/TransportAdapter.swift 23 existing at #1253, less the debug freeze settle and auto-resume moved onto the core (#1312 M4), plus the owed calls of a join answer after its decision (#546 B3-3d 1c-2c: leave, mapping registration, sync request; its one state change returns as the input joinAnswerLeaveCompleted); the join flip timeout sleeper became a core timer (#1625 C3), and its fire still runs the timeout chain through the membership queue (startFlipTimeout). On writer refusal supersedeClose starts an actor job for the deferred log and a separate weak-self close Task so a stalled transport releases the adapter (#546 B3-1c 0b). The finalClose command runs the writer ceiling line in its own job with no await, so no user log line runs inside the command (#546 B3-1c PR 1 commit 5, #1705). The flipTimedOut arm defers both user log callbacks to one actor job after handoff (#1705, C5). B3-1c PR 3 combines the join outcome and answer in one task. B3-1c PR 4 adds the disconnect commands (keeperLeave, endSessionKeys): one owed task each, whose entries are ticket-checked queries of the core (plan D4), replacing the leave chain worker; keeperLeave is interim per #546 comment 7900533182, removed by the keeper intake (#1741) and cut 1. #1312 M3 step 2 adds the task of the owed landFailureClose command (plan §4): it awaits the 4016 closes of the transport, which its caller awaited itself before, and writes no adapter state after them. #546 1c-2 adds three in the attempts command: the log lines and the failed waiter of an undone admission (C5), those of the joins the end of the land answered, and the sync request that flips a bound mailed join, and two for a mail-mode disconnect in place of the keeperLeave task (its lines after the commit, and its caller after the last reply); none writes adapter state after an await.
Sources/SwiftStateTreeTransport/WebSocketTransport.swift 6 existing at #1253
Sources/SwiftStateTurns/SettleWait.swift 2 a cancelled settle waiter withdraws on the actor (#1154), and an off-actor host-work transfer wakes settle waiters (#1665)
Sources/SwiftStateTurns/TurnDomain.swift 1 continue a bounded batch drain on the domain executor (#1625)
Sources/SwiftStateTurns/TurnActor.swift 10 existing at #1253, plus the edge wake of a mail credit, the same job an ordinary post starts (#546 D0)
Sources/SwiftStateTurnsTesting/TurnDriver.swift 1 existing at #1253
Sources/TurnsBench/FollowUpBenchActor.swift 1 existing at #1253
'

# Public or package entries of the facade that don't forward, per file, with their counts and
# the reason each may (the `facade` rule; none so far).
FACADE_EXCEPTIONS='
'

# Test files that carry allow markers, with their counts.
ALLOW_MARKERS='
Tests/SwiftStateTurnsTests/Support/DemoActor.swift 6 the runtime stops (reentry, a replaced core, a class machine and its checks)
Tests/SwiftStateTreeTests/PrologueR3RowsTests.swift 1 the empty-room re-arm re-enters its keeper during its flush, which the sentinel refuses, so its late re-entry backstop fails the land in the re-arm step (#1425, Codex r3 on #1430)
Tests/SwiftStateTreeTests/KeeperReentryTrapTests.swift 1 a handler that re-enters its keeper, to show the exclusivity trap of the model access (LandKeeper.withHandlerStep)
Tests/SwiftStateTreeTests/DecimalRegistrationTests.swift 1 a Decimal in state for the registration walk (#597), which keeps guarding hand-written witnesses
Tests/SwiftStateTreeTests/KeeperTurnSkeletonTests.swift 5 the keeper refuses a synchronous re-entry from a transport or a staged effect during a turn body, its backstop applies one (and refuses the intake whose input it dropped), and an attach from the callback is refused (#700)
Tests/SwiftStateTreeTests/InTurnSyncFoldReportTests.swift 5 a fold-recording transport calls back into its keeper from a tick turn port call, which the sentinel refuses (#700), and from the phase query of initialization (#901)
Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift 24 the core differential ordered trace and its backstop case: a tracing port and a tick handler re-enter the keeper (or the source keeper of the core twin) mid-step, which the sentinel refuses (#700 K2-1); a sync draft factory and an OnJoin handler re-enter the same way, for the in-body re-entry and the failure of a frozen land, and the settle witness re-enters for its callOut case (#700 K2-2a); the OnInitialize body re-enters, for the T11 late re-entry twin (#966); and a join report re-enters, for the refused report in a shutdown batch, and OnInitialize re-enters again, for a stop parked during the initialization, and the OnInitialize validate re-enters before it throws (#969); and a join admission re-enters, for its callOut case (#700 K2-2 commit 3b); and the fold read and the joins read re-enter, for the turn end of the refused calls (Review r1 on #990); and the draft factory of the clear an admission makes re-enters, for the in-step admission (#700 K2-2 commit 4); and a settle witness calls back into the facade, for the refusal during a step (#700 K2-2 commit 4d-1); and a sync query witness and the sync handler call back into the facade, for the refusal outside a frame (Review r1 on #997); and a payload encoder, the end probe of the empty drain and an unbound witness call back into the facade, for the encode site, the step backstop and the tickless record (Review r2 on #997); and the sync handler re-armed after its unarmed fold control (Review r3 on #997); and a probe reads the facade debug state inside a step, for the in-step debug reads (Review r4 on #1004); and a probe reads entrySession inside a step, for its refusal that fails the land (#1074); and the tick handler re-armed on a failed land, for the second half of the backstop case (#1090)
Tests/SwiftStateTreeTests/TransportAttachOnceTests.swift 4 the keeperAttached call of a port re-enters its keeper inside the attach step (R11), and the sync phase of an attached port re-enters it and refuses the nested query of an unattached adapter (R10, R10b) or one presenting another keeper attachment (Codex M1), which the keeper refuses (#1522)
Tests/SwiftStateTreeTests/KeeperCorePathTests.swift 2 the witness of the init transport re-enters its keeper during the .attachTransport step of the owned core, which the step guard refuses (Review MF1 on #1037); a twin witness reads stateSnapshot() there (Review S2 on #1221)
Tests/SwiftStateTreeTests/ShutdownTurnTests.swift 2 the post-step hook, which runs on the core inside its step, posts a land failure as the next input, for a leave whose OnLeave the failure drops before its drain (droppedLeaveArmsNoDestroyTimer, #700 K2-3), or the empty-room timer firing at the end of the stop step (#1090)
Tests/SwiftStateTreeTests/TickLandFailureBeforeFirstTickTests.swift 1 a sync handler calls the facade outside any frame, for the backstop site outside a tick (#1090)
Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift 3 one reverse admission during an adapter step (#1625 S2), and twice an action handler calls the facade during a tickless input step, which refuses it and ends the land before the output step (#1089 r2, S-A) or, with no port, in the turn (#1090)
Tests/SwiftStateTreeTransportTests/TransportAdapterJoinFlipTests.swift 3 a tick handler (#1089 r1, MF-1), a sync plan (#1095) or the hash of a map key in the table writes of the commit (#1101, #1105) call the facade during the step, which refuses it and ends the land
Tests/SwiftStateTreeTransportTests/TransportAdapterSyncLagTests.swift 1 a log handler run by the sync commit calls the facade, which refuses it after the commit (#1105)
Tests/SwiftStateTreeTransportTests/TransportAdapterJoinHeldEventsTests.swift 1 a log handler run by the sync commit (the joining-event drop line, the error line of the lifecycle log) calls the facade, which refuses it after the commit (#1105)
Tests/SwiftStateTreeTransportTests/FlipTimeoutCommitTests.swift 1 the synchronous timeout log handler reads the adapter handoff flag on its executor without entering the core
Tests/SwiftStateTreeTransportTests/JoinStartCommitTests.swift 1 the synchronous join log handler reads the adapter handoff flag on its executor without entering the core
Tests/SwiftStateTreeTests/InitAndDrainSegmentTests.swift 1 OnInitialize re-enters its keeper outside any call out, which the late backstop applies after the body (T11, #700 K2-1b)
Tests/SwiftStateTreeTests/NestedNodePolicyTests.swift 1 a class in state for the runtime walk (#464), which keeps guarding hand-written witnesses
Tests/SwiftStateTreeTests/SyncRegistrationTests.swift 3 a class, open types and an Any in state for the runtime walks (#464, #535), which keep guarding hand-written witnesses
Tests/SwiftStateTreeTests/SyncTableDiffTests.swift 2 classes in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build
Tests/SwiftStateTreeTests/SyncTableFallbackFieldsTests.swift 1 a class in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build
Tests/SwiftStateTreeTests/SyncWrapperInPlaceTests.swift 1 a shared box that tells a copy of a synced value from an in-place change (the probe is a class holder on purpose)
Tests/SwiftStateTreeTests/SyncValueSemanticsTests.swift 9 classes in state for the runtime walk (#464), which keeps guarding hand-written witnesses
Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift 2 a join admission re-enters its keeper, which the sentinel refuses, for the refused drain and the finalizer case of the join flow (#954 5b-2b-1, cases 2 and 5), and refuses a nested query in a keeper step (#1335 F5-0)
'

RULES='plain-data|let-core|machine-file|isolated'

# Runs one awk program of a check and fails when awk exits nonzero or writes to stderr: a syntax
# error in a program does both. `lint` runs under `if`, where `set -e` is off, so a failed awk
# would otherwise leave its output empty and the lint would pass without having checked.
run_awk() {  # check awk args...
  local check="$1" err rc=0
  shift
  err="$(mktemp)"
  "$@" 2>"$err" || rc=$?
  if [ "$rc" -ne 0 ] || [ -s "$err" ]; then
    cat "$err" >&2
    echo "lint-turns: awk failed in $check" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
}

# Prints the corpus of one file: `path<TAB>line<TAB>allowed rules<TAB>code`, with `//` comments,
# one-line `/* */` comments and string literals (one-line and `"""` blocks) removed. Allowed
# rules: those of a well-formed marker on the line, comma-separated. A malformed marker prints a
# line `path<TAB>line<TAB>!bad<TAB>` instead.
strip() {  # path
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk strip awk -v path="$1" -v rules="$RULES" '
    {
      line = $0
      allow = ""
      if (match(line, /\/\/ lint-allow: turns-[a-z-]+:?.*/)) {
        marker = substr(line, RSTART + 21)
        rule = marker; sub(/:.*/, "", rule)
        reason = marker; if (index(reason, ":") > 0) { sub(/^[^:]*:[ \t]*/, "", reason) } else { reason = "" }
        if (rule ~ ("^(" rules ")$") && length(reason) >= 10) { allow = rule } else { allow = "!bad" }
        # One marker per line: a second would be honored by PlainDataLintTests unseen by the count.
        tail = substr(line, RSTART + 14)
        if (index(tail, "// lint-allow:") > 0) allow = "!two"
      }
      if (inblock) {
        if (index(line, "\"\"\"") > 0) { inblock = 0 }
        print path "\t" NR "\t" allow "\t"
        next
      }
      # A block comment that spans lines is blank until its `*/`; the rest of that line is code.
      if (incomment) {
        k = index(line, "*/")
        if (k == 0) { print path "\t" NR "\t" allow "\t"; next }
        line = substr(line, k + 2); incomment = 0
      }
      out = ""; i = 1; n = length(line)
      while (i <= n) {
        c = substr(line, i, 1)
        if (substr(line, i, 3) == "\"\"\"") { inblock = 1; break }
        if (c == "\"") {
          i++
          while (i <= n && substr(line, i, 1) != "\"") { if (substr(line, i, 1) == "\\") i++; i++ }
          out = out "\"\""; i++; continue
        }
        if (substr(line, i, 2) == "//") break
        if (substr(line, i, 2) == "/*") {
          j = index(substr(line, i + 2), "*/")
          if (j == 0) { incomment = 1; break }
          # A space, so a comment between two tokens can not glue them into one.
          out = out " "; i = i + 2 + j + 1; continue
        }
        out = out c; i++
      }
      # An escaped identifier (`unownedExecutor`) is its name: the backticks go.
      gsub(/`/, "", out)
      print path "\t" NR "\t" allow "\t" out
    }' "$1"
}

# Reads the corpus; prints one row per declaration header, joined over the lines it spans:
# `path<TAB>first line<TAB>allowed rules of its lines<TAB>kind<TAB>name<TAB>header`. A type's or
# extension's header runs to its `{`; a typealias runs while it ends in `=`, `&` or `,`, or the
# next line starts with `&`.
headers() {
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk headers awk -F'\t' '
    function flush() {
      if (pending) print hpath "\t" hline "\t" hallow "\t" hkind "\t" hname "\t" htext
      pending = 0
    }
    # The code is everything after the third tab: a source line may hold tabs of its own.
    function rest(n,   t, i) { t = $0; for (i = 1; i < n; i++) sub(/^[^\t]*\t/, "", t); return t }
    {
      path = $1; code = rest(4)
      if (pending && path != hpath) flush()
      if (pending) {
        if (hkind == "typealias") {
          t = code; sub(/^[ \t]+/, "", t)
          e = htext; sub(/[ \t]+$/, "", e)
          if (e ~ /[=&,]$/ || t ~ /^&/) { htext = htext " " code; hallow = hallow "," $3; spans++ }
          else flush()
        } else {
          htext = htext " " code; hallow = hallow "," $3; spans++
          if (index(code, "{") > 0 || spans > 20) flush()
          next
        }
      }
      if (match(code, /(^|[^A-Za-z0-9_@.])(struct|enum|class|actor|extension|protocol|typealias)[ \t]+[A-Za-z_][A-Za-z0-9_.]*/)) {
        decl = substr(code, RSTART, RLENGTH); sub(/^[^A-Za-z]/, "", decl)
        split(decl, parts, /[ \t]+/)
        hpath = path; hline = $2; hallow = $3; hkind = parts[1]; hname = parts[2]; htext = code; spans = 1
        pending = 1
        if (hkind != "typealias" && index(code, "{") > 0) flush()
        else if (hkind == "typealias") {
          e = code; sub(/[ \t]+$/, "", e)
          if (e !~ /[=&,]$/) flush()
        }
      }
    }
    END { flush() }'
}

lint() {  # root
  local root="$1" file
  cd "$root"
  local corpus heads findings hints
  corpus="$(mktemp)"; heads="$(mktemp)"; findings="$(mktemp)"; hints="$(mktemp)"
  # shellcheck disable=SC2064 # expand now: the paths are local
  trap "rm -f '$corpus' '$heads' '$findings' '$hints'" RETURN
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    strip "$file" >> "$corpus" || return 1
  done < <(find Sources Tests Examples Benchmarks -name '*.swift' -not -path '*/.build/*' -not -path '*/node_modules/*' 2>/dev/null | sort)
  headers < "$corpus" > "$heads" || return 1

  # The rules over the corpus and its headers. A path in the core targets is exempt from
  # plain-data, let-core and machine-file.
  # shellcheck disable=SC2016 # awk program, not shell
  LINT_ISOLATED="$ISOLATED_BOUNDARIES" LINT_MARKERS="$ALLOW_MARKERS" run_awk rules awk -F'\t' '
    function core(p) { return p ~ /^Sources\/SwiftStateTurns(Macros)?\// }
    # The code (or header text) is everything after its field: a source line may hold tabs.
    function rest(n,   t, i) { t = $0; for (i = 1; i < n; i++) sub(/^[^\t]*\t/, "", t); return t }
    function allowed(list, rule) { return index("," list ",", "," rule ",") > 0 }
    function last(n) { sub(/.*\./, "", n); return n }
    function word(text, w) { return text ~ ("(^|[^A-Za-z0-9_])" w "([^A-Za-z0-9_]|$)") }
    # The conformance list of a type, extension or protocol header: after the name, generics,
    # `where` and the body removed.
    function conformances(text,   t, p) {
      t = text
      sub(/[ \t]where[ \t].*/, "", t)
      sub(/\{.*/, "", t)
      while (match(t, /<[^<>]*>/)) t = substr(t, 1, RSTART - 1) substr(t, RSTART + RLENGTH)
      p = index(t, ":")
      return p == 0 ? "" : substr(t, p + 1)
    }
    function braces(code, sign,   i, c, d) {
      d = 0
      for (i = 1; i <= length(code); i++) {
        c = substr(code, i, 1)
        if (c == "{") d++
        else if (c == "}") d--
      }
      return d
    }
    # domain: the protocols that refine DomainMember (to any depth) and the names that conform to
    # it or to one of them, from the headers pass 1 stored.
    function resolveDomain(   i, q, grew, hit) {
      dproto["DomainMember"] = 1
      while (1) {
        grew = 0
        for (i = 1; i <= pn; i++) {
          if (pName[i] in dproto) continue
          hit = 0
          for (q in dproto) if (word(pList[i], q)) hit = 1
          if (hit) { dproto[pName[i]] = 1; grew = 1 }
        }
        if (!grew) break
      }
      for (i = 1; i <= cn; i++) {
        hit = 0
        for (q in dproto) if (word(cList[i], q)) hit = 1
        if (!hit) continue
        dmember[cName[i]] = 1
        if (cKind[i] == "extension") { dqual[cFull[i]] = 1; dretro[i] = 1 }
        else ddecl[cName[i]] = 1
      }
    }
    # domain: one member (the text before its first brace) of a DomainMember type'"'"'s declaration
    # or extension. A static or class member is not the conformance'"'"'s binding; a `let domain`
    # under `#if` (dIf > 0) holds in one configuration only.
    function domMember(path, n, member, kind, loc) {
      if (member ~ /(^|[^A-Za-z0-9_])(static|class)[ \t]/) return
      if (member ~ /(^|[^A-Za-z0-9_])let[ \t]+domain([^A-Za-z0-9_]|$)/) {
        if (kind != "extension" && dIf == 0) dhasLet[loc] = 1
      } else if (member ~ /(^|[^A-Za-z0-9_])var[ \t]+domain([^A-Za-z0-9_]|$)/)
        print path ":" n ": [domain] a DomainMember'"'"'s domain is a stored let, not a var or a computed property"
      if (member ~ /(^|[^A-Za-z0-9_])(var|let)[ \t]+unownedExecutor([^A-Za-z0-9_]|$)/)
        print path ":" n ": [domain] a DomainMember takes its executor from the conformance: it declares no unownedExecutor"
    }
    FNR == 1 { pass++; if (pass == 2) resolveDomain() }
    # Pass 1: the headers.
    pass == 1 {
      path = $1; n = $2; allow = $3; kind = $4; name = $5; text = rest(6)
      # A refinement may be declared in the core; a conformance outside it counts.
      if (kind == "protocol") { pn++; pName[pn] = last(name); pList[pn] = conformances(text) }
      else if (kind != "typealias" && !core(path)) {
        cn++; cName[cn] = last(name); cFull[cn] = name; cKind[cn] = kind; cList[cn] = conformances(text)
        cPath[cn] = path; cLine[cn] = n
      }
      if (core(path)) next
      if (kind == "typealias") next
      list = conformances(text)
      if (word(list, "TurnActor")) {
        actors[last(name)] = 1
        # A qualified extension names its type; a primary declaration names it bare.
        if (kind == "extension") qualified[name] = 1
        else declared[last(name)] = 1
      }
      if (kind != "extension" && kind != "protocol" && word(list, "TurnMachine")) machineFile[path] = 1
      if (kind == "extension" && word(list, "TurnMachine")) machineFile[path] = 1
      next
    }
    # Pass 2: the corpus, for the files that take a turn (a machine'"'"'s steps).
    pass == 2 {
      if (!core($1) && rest(4) ~ /(^|[^A-Za-z0-9_])inout[ \t]+([A-Za-z_][A-Za-z0-9_]*[ \t]*\.[ \t]*)?(Mail)?Turn[ \t]*</) machineFile[$1] = 1
      next
    }
    # Pass 3: the corpus, line by line, with brace depth per file.
    pass == 3 {
      path = $1; n = $2; allow = $3; code = rest(4)
      if (path != lastPath) { depth = 0; body = 0; pendingName = ""; dbody = 0; dpName = ""; dcont = ""; dIf = 0; lastPath = path }
      if (allow == "!bad") {
        print path ":" n ": [allow] a lint-allow marker names a rule (" RULES ") and a reason of at least ten characters"
      } else if (allow == "!two") {
        print path ":" n ": [allow] one lint-allow marker per line"
      } else if (allow != "") {
        if (path !~ /^Tests\//) print path ":" n ": [allow] lint-allow markers are accepted only under Tests/"
        else markers[path]++
      }
      if (!core(path)) {
        # machine-file
        if ((path in machineFile) && !allowed(allow, "machine-file") &&
            code ~ /(^|[^A-Za-z0-9_.])Task[ \t]*(\{|\(|<|\.init|\.detached|$)|nonisolated\(unsafe\)|@unchecked[ \t]+Sendable/)
          print path ":" n ": [machine-file] no task, nonisolated(unsafe) or @unchecked Sendable in a machine'"'"'s file"
        # let-mailbox: an assignment anywhere in a conforming type'"'"'s body reads core.mailbox.
        if (body > 0 && depth >= body && code ~ /^[ \t]*(self\.)?mailbox[ \t]*=[^=]/ &&
            code !~ /=[ \t]*(self\.)?core\.mailbox[ \t]*$/)
          print path ":" n ": [let-mailbox] a TurnActor'"'"'s mailbox is assigned from core.mailbox only"
        # let-core: a member of a conforming type'"'"'s declaration or extension.
        if (body > 0 && depth == body) {
          # Only what precedes the first brace on the line is at member level.
          member = code; sub(/\{.*/, "", member)
          if (member ~ /(^|[^A-Za-z0-9_])let[ \t]+core([^A-Za-z0-9_]|$)/ && bodyKind != "extension") hasLet[bodyLoc] = 1
          if (member ~ /(^|[^A-Za-z0-9_])var[ \t]+core([^A-Za-z0-9_]|$)/) {
            if (allowed(allow, "let-core")) markedVar[bodyLoc] = 1
            else print path ":" n ": [let-core] a TurnActor'"'"'s core is a stored let, not a var"
          }
          if (member ~ /(^|[^A-Za-z0-9_])var[ \t]+mailbox([^A-Za-z0-9_]|$)/)
            print path ":" n ": [let-mailbox] a TurnActor'"'"'s mailbox is a stored nonisolated let, not a var"
          else if (member ~ /(^|[^A-Za-z0-9_])let[ \t]+mailbox([^A-Za-z0-9_]|$)/ &&
                   (member !~ /nonisolated[ \t]+let[ \t]+mailbox/ || member ~ /let[ \t]+mailbox[^=]*=/))
            print path ":" n ": [let-mailbox] a TurnActor'"'"'s mailbox is a nonisolated let, with no initial value"
        }
        # domain: a member of a DomainMember type'"'"'s declaration or extension.
        if (dbody > 0 && depth == dbody) {
          if (code ~ /^[ \t]*#if/) dIf++
          else if (code ~ /^[ \t]*#endif/) dIf--
          member = code; sub(/\{.*/, "", member)
          # A declaration split after `var` or `let` is read with its next line.
          if (dcont != "") { member = dcont " " member; dcont = "" }
          if (member ~ /(^|[^A-Za-z0-9_])(var|let)[ \t]*$/) dcont = member
          else domMember(path, n, member, dBodyKind, dBodyLoc)
        }
        # The first type keyword on the line: a type nested on another declaration'"'"'s line is
        # not read (pass 1 sees one header per line), a listed limit.
        if (match(code, /(^|[^A-Za-z0-9_@.])(actor|extension)[ \t]+[A-Za-z_][A-Za-z0-9_.]*/)) {
          ddecl_s = substr(code, RSTART, RLENGTH)
          dn = split(ddecl_s, dwords, /[ \t]+/)
          dparts[1] = dwords[dn - 1]; dparts[2] = dwords[dn]
          dc = 0
          if (dparts[1] == "actor" && (last(dparts[2]) in dmember)) dc = 1
          if (dparts[1] == "extension") {
            if (last(dparts[2]) in dproto) dc = 1
            else if (last(dparts[2]) in dmember) {
              dc = 1
              if (index(dparts[2], ".") > 0 && !(dparts[2] in dqual) && !(last(dparts[2]) in ddecl)) dc = 0
            }
          }
          if (dc) { dpName = last(dparts[2]); dpKind = dparts[1]; dpLine = n }
        }
        if (match(code, /(^|[^A-Za-z0-9_@.])(struct|class|actor|extension)[ \t]+[A-Za-z_][A-Za-z0-9_.]*/)) {
          decl = substr(code, RSTART, RLENGTH); sub(/^[^A-Za-z]/, "", decl)
          split(decl, parts, /[ \t]+/)
          # A TurnActor is an actor (the protocol refines Actor), so a namesake struct or class
          # is not one. A qualified extension counts when that qualified name conforms, or when
          # the type declared the conformance itself.
          candidate = last(parts[2]) in actors
          if (candidate && parts[1] != "actor" && parts[1] != "extension") candidate = 0
          if (candidate && parts[1] == "extension" && index(parts[2], ".") > 0 &&
              !(parts[2] in qualified) && !(last(parts[2]) in declared)) candidate = 0
          if (candidate) { pendingName = last(parts[2]); pendingKind = parts[1]; pendingLine = n }
        }
      }
      before = depth
      depth += braces(code)
      if (dpName != "" && index(code, "{") > 0) {
        dbody = before + 1; dBodyKind = dpKind; dBodyLoc = path ":" dpLine; dpName = ""; dIf = 0; dcont = ""
        if (dBodyKind != "extension") dprimary[dBodyLoc] = 1
        if (depth < dbody) {
          # The type opens and closes on this line: its members are between the braces.
          dbody = 0
          inner = code; sub(/^[^{]*\{/, "", inner); sub(/\}[^}]*$/, "", inner)
          # Only the members'"'"' own `;` split them: what is inside a nested brace is not a member.
          while (match(inner, /\{[^{}]*\}/)) inner = substr(inner, 1, RSTART - 1) "~" substr(inner, RSTART + RLENGTH)
          np = split(inner, pieces, ";")
          for (pi = 1; pi <= np; pi++) { m = pieces[pi]; sub(/\{.*/, "", m); domMember(path, n, m, dBodyKind, dBodyLoc) }
        }
      } else if (dbody > 0 && depth < dbody) {
        dbody = 0
      }
      if (pendingName != "" && index(code, "{") > 0) {
        # The body opens on this line: its members are one level below the brace.
        body = before + 1; bodyName = pendingName; bodyKind = pendingKind; pendingName = ""
        bodyLoc = path ":" pendingLine
        if (bodyKind != "extension") { primary[bodyLoc] = bodyName }
        if (depth < body) body = 0
      } else if (body > 0 && depth < body) {
        body = 0
      }
      next
    }
    END {
      # Each primary declaration of a TurnActor name needs its own `let core`: two nested
      # types can share a bare name.
      for (loc in primary) {
        if (!(loc in hasLet) && !(loc in markedVar))
          print loc ": [let-core] a TurnActor declares '"'"'let core'"'"' as a member"
      }
      # Each primary declaration of a DomainMember name needs its own `let domain`.
      for (loc in dprimary) {
        if (!(loc in dhasLet))
          print loc ": [domain] a DomainMember declares '"'"'let domain'"'"' as a stored member, outside any #if"
      }
      for (i in dretro)
        print cPath[i] ":" cLine[i] ": [domain] a DomainMember conformance is on the actor'"'"'s own declaration, not in an extension: a retroactive one can give an actor declared elsewhere a domain this lint never read"
      # Allow markers and assumeIsolated calls, against their lists.
      split(ENVIRON["LINT_MARKERS"], rows, "\n")
      for (i in rows) { split(rows[i], f, " "); if (f[1] != "") listedMarkers[f[1]] = f[2] }
      for (p in markers) {
        a = (p in listedMarkers) ? listedMarkers[p] : 0
        if (markers[p] + 0 > a + 0) print p ": [allow] " markers[p] " marker(s), " a " listed in ALLOW_MARKERS"
      }
      for (p in listedMarkers) {
        c = (p in markers) ? markers[p] : 0
        if (c + 0 < listedMarkers[p] + 0) print p ": [allow] " c " marker(s), listed " listedMarkers[p] ": lower ALLOW_MARKERS"
      }
    }' RULES="$RULES" "$heads" "$corpus" "$corpus" > "$findings" || return 1

  # isolated: unmarked assumeIsolated calls per file, against the list.
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk isolated-count awk -F'\t' '
    $3 != "" && index("," $3 ",", ",isolated,") > 0 { next }
    { code = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", code) }
    code ~ /(^|[^A-Za-z0-9_])assumeIsolated([^A-Za-z0-9_]|$)/ { count[$1]++ }
    END { for (p in count) print p " " count[p] }' "$corpus" > "$findings.counts" || return 1
  # shellcheck disable=SC2016 # awk program, not shell
  LINT_COUNTS="$(cat "$findings.counts")" LINT_LISTED="$ISOLATED_BOUNDARIES" run_awk isolated-list awk '
    BEGIN {
      n = split(ENVIRON["LINT_LISTED"], rows, "\n")
      for (i = 1; i <= n; i++) { split(rows[i], f, " "); if (f[1] != "") listed[f[1]] = f[2] }
      n = split(ENVIRON["LINT_COUNTS"], rows, "\n")
      for (i = 1; i <= n; i++) { split(rows[i], f, " "); if (f[1] != "") found[f[1]] = f[2] }
      for (p in found) {
        a = (p in listed) ? listed[p] : 0
        if (found[p] + 0 > a + 0)
          print p ": [isolated] " found[p] " assumeIsolated call(s), " a " allowed: a step doesn'"'"'t call out; list a boundary file only with a reason"
      }
      for (p in listed) {
        c = (p in found) ? found[p] : 0
        if (c + 0 < listed[p] + 0)
          print p ": [isolated] " c " assumeIsolated call(s), listed " listed[p] ": lower the list in scripts/lint-turns.sh"
      }
    }' >> "$findings" || return 1
  rm -f "$findings.counts"

  table_key "$corpus" >> "$findings" || return 1
  unchecked_state >> "$findings" || return 1
  entry_pairing >> "$findings" || return 1
  facade_rule "$heads" "$corpus" >> "$findings" || return 1
  task_ratchet "$corpus" "$hints" >> "$findings" || return 1
  [ ! -s "$hints" ] || cat "$hints" >&2

  if [ -s "$findings" ]; then
    sort "$findings"
    return 1
  fi
}

# task, over the corpus: the count of unstructured tasks per file under Sources/ against
# TASK_COUNTS (LINT_TASK_COUNTS replaces the list when set; `off` skips the check, for the
# self-test's other fixtures). A rise is a finding on stdout; a fall is a hint line appended to the
# hints file, which `lint` prints to stderr.
task_ratchet() {  # corpus hints-file
  local corpus="$1" hints="$2" listed
  listed="${LINT_TASK_COUNTS-$TASK_COUNTS}"
  [ "$listed" != off ] || return 0
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk task-count awk -F'\t' '
    $1 !~ /^Sources\// { next }
    # A file is read as one text (its code lines joined by a space), so a call split over several
    # lines counts. A site is `Task`, `Swift.Task`, `Task.detached` or `Task.immediate`, then
    # optional generics, then call arguments (one level of nested parentheses) and the opening
    # brace of the trailing closure, or `operation:` among the arguments, or the brace itself.
    {
      code = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", code)
      text[$1] = text[$1] " " code
    }
    END {
      site = "(^|[^A-Za-z0-9_.])(Swift[.])?Task([.]detached|[.]immediate)?[ \t]*(<[^<>]*>)?[ \t]*"
      site = site "(([(]([^()]|[(][^()]*[)])*[)][ \t]*[{])|([(]([^()]*,)?[ \t]*operation:)|[{])"
      for (p in text) {
        t = text[p]
        while (match(t, site)) {
          count[p]++
          t = substr(t, RSTART + RLENGTH)
        }
      }
      for (p in count) print p " " count[p]
    }' "$corpus" > "$hints.counts" || return 1
  # shellcheck disable=SC2016 # awk program, not shell
  LINT_COUNTS="$(cat "$hints.counts")" LINT_LISTED="$listed" LINT_HINTS_FILE="$hints" run_awk task-list awk '
    BEGIN {
      n = split(ENVIRON["LINT_LISTED"], rows, "\n")
      for (i = 1; i <= n; i++) { split(rows[i], f, " "); if (f[1] != "") listed[f[1]] = f[2] }
      n = split(ENVIRON["LINT_COUNTS"], rows, "\n")
      for (i = 1; i <= n; i++) { split(rows[i], f, " "); if (f[1] != "") found[f[1]] = f[2] }
      for (p in found) {
        a = (p in listed) ? listed[p] : 0
        if (found[p] + 0 > a + 0)
          print p ": [task] " found[p] " Task { / Task.detached { site(s), " a " listed in TASK_COUNTS"
      }
      for (p in listed) {
        c = (p in found) ? found[p] : 0
        if (c + 0 < listed[p] + 0)
          print "lint-turns: hint: " p " has " c " Task { / Task.detached { site(s), listed " listed[p] ": lower its row in TASK_COUNTS in scripts/lint-turns.sh" > ENVIRON["LINT_HINTS_FILE"]
      }
    }' || return 1
  rm -f "$hints.counts"
}

# The hint lines of a rule: `why` (the reason, one line) and `instead` (what to write, with the
# doc anchor). Each finding of the lint is followed by both (`with_hints`).
hint_for() {  # rule, finding line
  local rule="$1" line="$2"
  case "$rule" in
    let-core)
      HINT_WHY="a TurnActor's core is fixed for its life; a var or a missing let lets another core take its turns."
      HINT_INSTEAD="declare \`let core\` as a member of the actor's declaration (Notes/plans/2026-11-18-swift-state-turns-core.md §7)." ;;
    domain)
      HINT_WHY="a member's executor is its domain's, taken once at construction; a var, a computed domain or an executor of its own lets it run on another executor than the actors it shares isolation with (#1533)."
      HINT_INSTEAD="declare \`let domain\` as a member of the actor's declaration and take \`unownedExecutor\` from the conformance (Notes/plans/2026-12-14-turn-execution-domain.md)." ;;
    let-mailbox)
      HINT_WHY="the mailbox is the core's own queue; any other value lets mail skip the core (#725)."
      HINT_INSTEAD="declare \`nonisolated let mailbox\` with no initial value and assign it \`core.mailbox\` in init (plan §7)." ;;
    machine-file)
      HINT_WHY="a machine's steps start no work and share nothing; a task outlives its turn and changes keeper state outside one (CLAUDE.md, Reentrancy)."
      HINT_INSTEAD="file a request whose result returns as a turn input and handle it in a step, or move the work out of the machine's file (Notes/plans/2026-11-05-reentrancy-helpers.md)." ;;
    isolated)
      HINT_WHY="assumeIsolated enters another actor's isolation outside a turn; what it read may be stale after the next await (CLAUDE.md, Reentrancy)."
      HINT_INSTEAD="post the work as a turn input, or move the read before validate (Notes/design/handler-principles.md § 2); list a boundary file only with a reason." ;;
    allow)
      HINT_WHY="a lint-allow marker is a counted exception for a test that shows a rule at run time."
      HINT_INSTEAD="remove the marker, or write \`// lint-allow: turns-<rule>: <reason, 10+ characters>\` under Tests/ and list the file in ALLOW_MARKERS (header of scripts/lint-turns.sh)." ;;
    facade)
      HINT_WHY="the keeper's facade only forwards to \`live\`; work done in it runs outside the turn core (#700)."
      HINT_INSTEAD="move the work into the live keeper's turn and forward with \`live.…\` (Sources/SwiftStateTree/Runtime/KeeperOwner.swift)." ;;
    unchecked-state)
      HINT_WHY="a hot stored var without @exclusivity(unchecked) pays the runtime exclusivity check on every use in release builds."
      HINT_INSTEAD="put \`@exclusivity(unchecked)\` on its own line under \`#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED\` (Notes/solutions/2026-11-19-inlined-class-state-pays-dynamic-exclusivity-checks.md)." ;;
    entry-pairing)
      HINT_WHY="an entry that isn't ended leaves its owed commands unhanded: the next entry traps (0a C2), or they wait for an unrelated one."
      HINT_INSTEAD="start the function with \`defer { endEntryIfOpen() }\` (Notes/plans/2026-12-17-owed-commands-runowed.md, H1)." ;;
    table-key)
      HINT_WHY="one key type per GenerationTable, so a ticket of one table is a compile error at another's (#1198)."
      HINT_INSTEAD="give each table its own key type (Notes/plans/2026-11-05-reentrancy-helpers.md)." ;;
    task)
      HINT_WHY="a new unstructured Task in the library is where \"await, then mutate\" slips in outside the turn core (CLAUDE.md, Reentrancy)."
      HINT_INSTEAD="file a request whose result returns as a turn input; or check a GenerationTable ticket with ifCurrent; or use SingleFlight (create/destroy once) or Lifecycle (start/stop), all in Sources/SwiftStateTree/Support (Notes/plans/2026-11-05-reentrancy-helpers.md)." ;;
    *) return 1 ;;
  esac
  case "$line" in
    *": lower "*|*"lower the list"*)
      HINT_INSTEAD="lower the listed count in scripts/lint-turns.sh in this change: a list only shrinks with the code it guards." ;;
  esac
}

# Reads the lint's output and prints it with a why: and an instead: line after each finding
# (`path: [rule] text`); every other line passes through.
with_hints() {
  local line rule re='^[^ ]+: \[([a-z-]+)\] '
  while IFS= read -r line; do
    printf '%s\n' "$line"
    if [[ "$line" =~ $re ]]; then
      rule="${BASH_REMATCH[1]}"
      if hint_for "$rule" "$line"; then
        printf '  why: %s\n  instead: %s\n' "$HINT_WHY" "$HINT_INSTEAD"
      fi
    fi
  done
}

# table-key, over the corpus of Sources/ and Examples/: pass 1 collects the generic parameter
# and associated type names of every file, pass 2 the key of each binding that builds a table. A
# line that ends in `=` or `:` is read together with the next.
table_key() {  # corpus
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk table-key awk -F'\t' '
    function rest(n,   t, i) { t = $0; for (i = 1; i < n; i++) sub(/^[^\t]*\t/, "", t); return t }
    function trim(t) { sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t); return t }
    # The key of a table spelled at the start of `t` (`GenerationTable<K>`, qualified or not),
    # with `after` set to what follows it; "" when `t` does not start with one.
    function tableAt(t,   k) {
      if (!match(t, /^([A-Za-z_][A-Za-z0-9_]*[ \t]*\.[ \t]*)?GenerationTable[ \t]*<[ \t]*[A-Za-z_][A-Za-z0-9_.?]*[ \t]*>/)) return ""
      k = substr(t, 1, RLENGTH); after = substr(t, RLENGTH + 1)
      sub(/^[^<]*<[ \t]*/, "", k); sub(/[ \t]*>$/, "", k)
      return k
    }
    # The key a binding text (after its name) builds a table of, or "".
    function built(b,   k, v, k2) {
      b = trim(b)
      if (b ~ /^:/) {
        k = tableAt(trim(substr(b, 2)))
        if (k == "") return ""
        v = trim(after)
        if (v == "" || v ~ /^,/) return k
        if (v ~ /^\{/) return (v ~ /^\{[ \t]*(didSet|willSet)/) ? k : ""
        if (v !~ /^=/) return ""
        v = trim(substr(v, 2))
        if (v ~ /^\.init[ \t]*\(/) return k
        k2 = tableAt(v)
        return (k2 == k && after ~ /^[ \t]*(\.init)?[ \t]*\(/) ? k : ""
      }
      if (b !~ /^=/) return ""
      k = tableAt(trim(substr(b, 2)))
      return (k != "" && after ~ /^[ \t]*(\.init)?[ \t]*\(/) ? k : ""
    }
    FNR == 1 { pass++ }
    $1 !~ /^(Sources|Examples)\// { next }
    pass == 1 {
      code = rest(4)
      while (match(code, /(struct|class|enum|actor|func|typealias)[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*<[^>]*>|(init|subscript)[ \t]*<[^>]*>/)) {
        clause = substr(code, RSTART, RLENGTH); code = substr(code, RSTART + RLENGTH)
        sub(/^[^<]*</, "", clause); sub(/>$/, "", clause)
        k = split(clause, params, ",")
        for (i = 1; i <= k; i++) {
          name = params[i]; sub(/^[ \t]+/, "", name); sub(/[^A-Za-z0-9_].*/, "", name)
          if (name != "") generic[name] = 1
        }
      }
      code = rest(4)
      while (match(code, /associatedtype[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
        name = substr(code, RSTART, RLENGTH); code = substr(code, RSTART + RLENGTH)
        sub(/^associatedtype[ \t]+/, "", name); generic[name] = 1
      }
      next
    }
    {
      code = rest(4)
      if ($1 != heldPath) held = ""
      if (held != "") { code = held " " code; line = heldLine; held = "" } else line = $2
      if (code ~ /(^|[^A-Za-z0-9_])(var|let)[ \t]/ && trim(code) ~ /[=:]$/) { held = code; heldPath = $1; heldLine = line; next }
      n = split(code, segments, ";")
      for (s = 1; s <= n; s++) {
        seg = segments[s]
        if (!match(seg, /(^|[^A-Za-z0-9_])(var|let)[ \t]+/)) continue
        seg = substr(seg, RSTART + RLENGTH)
        # Each binding: a name, then its text up to the next `, name:` or `, name =`.
        while (match(seg, /^[A-Za-z_][A-Za-z0-9_]*/)) {
          seg = substr(seg, RLENGTH + 1)
          if (match(seg, /,[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*[:=]/)) { b = substr(seg, 1, RSTART - 1); seg = trim(substr(seg, RSTART + 1)) }
          else { b = seg; seg = "" }
          key = built(b)
          if (key != "" && !(key in generic)) { count[key]++; at[key, count[key]] = $1 ":" line }
        }
      }
    }
    END {
      for (key in count) if (count[key] > 1)
        for (i = 1; i <= count[key]; i++)
          print at[key, i] ": [table-key] the key type " key " keys " count[key] " GenerationTable declarations: give each table its own key type, so one table'"'"'s ticket can'"'"'t be checked against another (#1198)"
    }' "$1" "$1"
}

# One class and its defining file per line, shared with the SwiftSyntax reader.
unchecked_classes="$(cat "$(dirname "$0")/turns-unchecked-state.txt")"
entry_pairing() {
  local file=Sources/SwiftStateTurns/TurnActor.swift
  [ -f "$file" ] || return 0
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk entry-pairing awk -v path="$file" '
    /^[[:space:]]*\/\// { next }
    /func [A-Za-z_]+/ { fn = $0; sub(/^[[:space:]]+/, "", fn); paired = 0 }
    /defer \{ (if began \{ )?endEntryIfOpen\(/ { paired = 1 }
    /beginEntry\(/ && !/func beginEntry/ && !paired {
      print path ":" NR ": [entry-pairing] beginEntry( with no defer { endEntryIfOpen() } before it in: " substr(fn, 1, 80)
    }
  ' "$file"
}

unchecked_state() {
  local name file extra
  if [ -z "$unchecked_classes" ]; then
    echo "turns-unchecked-state.txt: [unchecked-state] empty class list"
    return
  fi
  while read -r name file extra; do
    if [ -z "$name" ] || [ -z "$file" ] || [ -n "$extra" ]; then
      echo "turns-unchecked-state.txt: [unchecked-state] expected class and path"
      continue
    fi
    if [ ! -f "$file" ]; then
      echo "$file: [unchecked-state] not found: the rule checks $name's stored vars there"
      continue
    fi
    unchecked_class "$name" "$file" || return 1
  done <<<"$unchecked_classes"
}

unchecked_class() {
  local name="$1" file="$2"
  # shellcheck disable=SC2016 # awk program, not shell
  run_awk unchecked-state awk -v path="$file" -v name="$name" '
    function isVar(l) { return l ~ /^    (@?[A-Za-z_]+(\([^)]*\))? )*var [A-Za-z_]+/ }
    function unguarded(n) {
      print path ":" n ": [unchecked-state] a stored var of " name " without #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED / @exclusivity(unchecked) / #endif on the lines above it"
    }
    $0 ~ ("^([[:alnum:]_]+[[:space:]]+)*class[[:space:]]+" name "([<:{[:space:]]|$)") {
      found = inClass = 1; prev = prev2 = pending = ""; guarded = 0; next
    }
    inClass && /^}/ {
      if (pending == "bare") { stored++; if (!pendingGuarded) unguarded(pendingLine) }
      inClass = 0
    }
    !inClass { next }
    {
      line = $0
      # A var decided by its next line. "observers": its line opened a brace, so it is stored
      # only if observers follow. "bare": no brace and no initial value, so it is stored unless
      # the next line opens the brace of a getter.
      if (pending == "observers") {
        if (line ~ /^[[:space:]]*(didSet|willSet)/) { stored++; if (!pendingGuarded) unguarded(pendingLine) }
      } else if (pending == "bare") {
        if (line !~ /^[[:space:]]*[{]/ || line ~ /^[[:space:]]*[{][[:space:]]*(didSet|willSet)/ || line ~ /^[[:space:]]*(didSet|willSet)/) {
          stored++; if (!pendingGuarded) unguarded(pendingLine)
        }
      }
      pending = ""
      if (index(line, "@exclusivity(unchecked)") > 0 && line !~ /^    @exclusivity\(unchecked\)[[:space:]]*$/) {
        print path ":" NR ": [unchecked-state] @exclusivity(unchecked) on a line of its own only, under #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: inline it is unchecked in debug builds too"
        if (isVar(line)) stored++
        guarded = 0
      } else if (line ~ /^    @exclusivity\(unchecked\)[[:space:]]*$/) {
        if (prev != "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED") print path ":" NR ": [unchecked-state] @exclusivity(unchecked) outside #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: debug builds and that flag keep the checks"
      } else if (line ~ /^    #endif[[:space:]]*$/) {
        guarded = (prev == "    @exclusivity(unchecked)" && prev2 == "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED")
      } else if (isVar(line)) {
        # Stored now: a brace that holds observers, or an initial value before any brace
        # (`lazy var x = { ... }()` included). Otherwise the next line decides.
        if (line ~ /[{][[:space:]]*(didSet|willSet)/ || line ~ /^[^{]*=/) {
          stored++
          if (!guarded) unguarded(NR)
        } else {
          pending = (line ~ /[{]/) ? "observers" : "bare"; pendingLine = NR; pendingGuarded = guarded
        }
        guarded = 0
      } else if (line ~ /^    #if DEBUG[[:space:]]*$/) {
        # The first member under `#if DEBUG` exists in debug builds only, which keep the checks.
        guarded = 2
      } else if (guarded == 2 && (line ~ /^[[:space:]]*\/\// || line ~ /^[[:space:]]*$/)) {
        # A comment or a blank line before that member: its trivia, as TurnRulesLint reads it.
      } else if (guarded == 2 && line == "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED") {
        # A nested clause: its member is not the first member of the DEBUG clause.
        guarded = 0
      } else if (line != "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED") {
        guarded = 0
      }
      prev2 = prev; prev = line
    }
    END {
      if (!found) print path ": [unchecked-state] " name " not found"
      else if (stored == 0) print path ": [unchecked-state] no stored var of " name " found: the rule matches nothing"
    }' "$file"
}

# facade, over the file that declares `enum KeeperOwner` (K2 plan §3): the facade is
# `LandKeeper`'s declaration and extensions there (KeeperOwner.swift since K2-2).
facade_rule() {  # heads corpus
  # shellcheck disable=SC2016 # awk program, not shell
  LINT_FACADE="$FACADE_EXCEPTIONS" run_awk facade awk -F'\t' '
    function rest(n,   t, i) { t = $0; for (i = 1; i < n; i++) sub(/^[^\t]*\t/, "", t); return t }
    function last(n) { sub(/.*\./, "", n); return n }
    function trim(t) { sub(/^[ \t\n]+/, "", t); sub(/[ \t\n]+$/, "", t); return t }
    function braces(code,   i, c, d) {
      d = 0
      for (i = 1; i <= length(code); i++) { c = substr(code, i, 1); if (c == "{") d++; else if (c == "}") d-- }
      return d
    }
    # The index of the bracket that closes the one at `open` (any of ( [ {), or 0.
    function closing(t, open,   i, c, d) {
      d = 0
      for (i = open; i <= length(t); i++) {
        c = substr(t, i, 1)
        if (c == "(" || c == "[" || c == "{") d++
        else if (c == ")" || c == "]" || c == "}") { d--; if (d == 0) return i }
      }
      return 0
    }
    # The index of the first `{` outside parentheses and brackets, or 0.
    function firstBrace(t,   i, c, d) {
      d = 0
      for (i = 1; i <= length(t); i++) {
        c = substr(t, i, 1)
        if (c == "(" || c == "[") d++
        else if (c == ")" || c == "]") d--
        else if (c == "{" && d == 0) return i
      }
      return 0
    }
    # One statement: no `;` and no new line at depth 0 that starts another. A line that starts
    # with `.` or a closing bracket, or follows one that ends in an operator, continues it.
    function single(t,   i, c, d, r, f, b) {
      d = 0
      for (i = 1; i <= length(t); i++) {
        c = substr(t, i, 1)
        if (c == "(" || c == "[" || c == "{") d++
        else if (c == ")" || c == "]" || c == "}") d--
        else if (d == 0 && (c == ";" || c == "\n")) {
          r = trim(substr(t, i + 1)); if (r == "") return 1
          if (c == ";") return 0
          f = substr(r, 1, 1); b = trim(substr(t, 1, i - 1)); b = substr(b, length(b), 1)
          if (index(".)]}", f) == 0 && (b == "" || index("(,.=+*/&|?:[-", b) == 0)) return 0
        }
      }
      return 1
    }
    function forwardsTo(t, names,   p) {
      p = "^((return|try[?!]?|await)[ \t\n]+)*(" names ")[ \t\n]*\\."
      return single(t) && t ~ p
    }
    # Each arm of `switch owner` is one forwarding expression to a name its pattern binds.
    function armsForward(t,   n, L, i, d, line, arms, a, k, txt, colon, j, c, pd, pat, stmt, names, m) {
      n = split(t, L, "\n"); d = 0; arms = 0
      for (i = 1; i <= n; i++) {
        line = trim(L[i])
        if (d == 0 && line ~ /^(case[ \t]|default[ \t]*:|@unknown[ \t]+default)/) { arms++; arm[arms] = line }
        else if (line != "") { if (arms == 0) return 0; arm[arms] = arm[arms] "\n" line }
        d += braces(L[i])
      }
      if (arms == 0) return 0
      for (a = 1; a <= arms; a++) {
        txt = arm[a]; colon = 0; pd = 0
        for (j = 1; j <= length(txt); j++) {
          c = substr(txt, j, 1)
          if (c == "(") pd++; else if (c == ")") pd--; else if (c == ":" && pd == 0) { colon = j; break }
        }
        if (colon == 0) return 0
        pat = substr(txt, 1, colon - 1); stmt = trim(substr(txt, colon + 1)); names = ""
        if (pat ~ /^case[ \t]+let[ \t]/) {
          m = pat; sub(/^[^(]*\(/, "", m); sub(/\).*/, "", m); gsub(/[ \t]/, "", m); gsub(/,/, "|", m); names = m
        } else {
          m = pat
          while (match(m, /(let|var)[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
            k = substr(m, RSTART, RLENGTH); sub(/^(let|var)[ \t]+/, "", k)
            names = names (names == "" ? "" : "|") k; m = substr(m, RSTART + RLENGTH)
          }
        }
        if (names == "" || !forwardsTo(stmt, names)) return 0
      }
      return 1
    }
    function forwards(t,   b, o, e) {
      b = trim(t)
      if (b ~ /^get([ \t\n]+(async|throws))*[ \t\n]*\{/) {
        o = index(b, "{"); e = closing(b, o)
        if (e == 0 || trim(substr(b, e + 1)) != "") return 0
        return forwards(substr(b, o + 1, e - o - 1))
      }
      if (b ~ /^switch[ \t]+(self\.)?owner[ \t\n]*\{/) {
        o = index(b, "{"); e = closing(b, o)
        if (e == 0 || trim(substr(b, e + 1)) != "") return 0
        return armsForward(substr(b, o + 1, e - o - 1))
      }
      return forwardsTo(b, "(self\\.)?live")
    }
    function finish(   o, e) {
      o = firstBrace(entText); e = o ? closing(entText, o) : 0
      if (!o || !e || !forwards(substr(entText, o + 1, e - o - 1))) {
        k = ++unforwarded[path]; unforwardedAt[path, k] = entLine
      }
      ent = 0
    }
    FNR == 1 { pass++ }
    pass == 1 {
      if ($4 == "enum" && last($5) == "KeeperOwner") facadeFile[$1] = 1
      next
    }
    {
      path = $1; n = $2; code = rest(4)
      if (path != lastPath) { depth = 0; fbody = 0; pendingF = 0; ent = 0; varPending = 0; lastPath = path }
      if (!(path in facadeFile)) next
      # Clause 2: every assumeIsolated in the file is live.assumeIsolated.
      t = code
      while (match(t, /[A-Za-z0-9_.]*assumeIsolated([^A-Za-z0-9_]|$)/)) {
        recv = substr(t, RSTART, RLENGTH); sub(/\.?assumeIsolated.*/, "", recv)
        if (recv !~ /(^|\.)live$/) { print path ":" n ": [facade] assumeIsolated in the facade file is live.assumeIsolated only"; break }
        t = substr(t, RSTART + RLENGTH)
      }
      before = depth
      if (varPending) {
        if (code !~ /^[ \t]*\{/ || code ~ /^[ \t]*\{[ \t]*(didSet|willSet)/)
          print path ":" varLine ": [facade] the facade has no stored var besides owner"
        varPending = 0
      }
      if (ent) {
        entText = entText "\n" code
      } else if (fbody > 0 && depth == fbody) {
        member = code; sub(/\{.*/, "", member)
        after = code; if (index(code, "{")) sub(/^[^{]*\{/, "", after); else after = ""
        stored = 0
        if (member ~ /nonisolated\(unsafe\)/) {
          print path ":" n ": [facade] no nonisolated(unsafe) member on the facade"
        } else if (match(member, /(^|[^A-Za-z0-9_])var[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
          name = substr(member, RSTART, RLENGTH); sub(/.*var[ \t]+/, "", name)
          if (index(code, "{")) stored = (member ~ /=/ || after ~ /^[ \t]*(didSet|willSet)/)
          else if (member ~ /=/) stored = 1
          else if (name != "owner") { varPending = 1; varLine = n }
          if (stored && name != "owner") print path ":" n ": [facade] the facade has no stored var besides owner"
        }
        if (!stored && !varPending && member ~ /(^|[ \t])(public|package)([ \t(]|$)/ &&
            member ~ /(^|[^A-Za-z0-9_])(func|var|subscript)([ \t(]|$)/) {
          ent = 1; entText = code; entLine = n; entDepth = depth
        }
      }
      if (fbody == 0 && match(code, /(^|[^A-Za-z0-9_@.])(actor|extension)[ \t]+LandKeeper([^A-Za-z0-9_.]|$)/)) pendingF = 1
      depth += braces(code)
      if (pendingF && index(code, "{") > 0) { fbody = before + 1; pendingF = 0; if (depth < fbody) fbody = 0 }
      else if (fbody > 0 && depth < fbody) fbody = 0
      # The entry ends where its body closes: back at the depth it started at.
      if (ent && index(entText, "{") > 0 && depth <= entDepth) finish()
      next
    }
    END {
      nl = split(ENVIRON["LINT_FACADE"], rows, "\n")
      for (i = 1; i <= nl; i++) { split(rows[i], f, " "); if (f[1] != "") listed[f[1]] = f[2] }
      for (p in unforwarded) {
        a = (p in listed) ? listed[p] : 0
        if (unforwarded[p] + 0 > a + 0)
          for (k = 1; k <= unforwarded[p]; k++)
            print p ":" unforwardedAt[p, k] ": [facade] a public or package entry of the facade is one forwarding expression (live.…, or a switch owner whose arms forward); list an exception in FACADE_EXCEPTIONS only with a reason"
      }
      for (p in listed) {
        c = (p in unforwarded) ? unforwarded[p] : 0
        if (c + 0 < listed[p] + 0) print p ": [facade] " c " entr(ies) that do not forward, listed " listed[p] ": lower FACADE_EXCEPTIONS"
      }
    }' "$1" "$2"
}

# The fixture files of a directory (names ending in `.fixture`) copied under `dir` as the paths they
# stand for, and removed again.
copy_fixtures() {  # source dir, target dir
  local src="$1" dst="$2" f rel
  [ -d "$src" ] || { echo "self-test: no fixtures at $src" >&2; return 1; }
  while IFS= read -r f; do
    rel="${f#"$src"/}"; rel="${rel%.fixture}"
    mkdir -p "$dst/$(dirname "$rel")"
    cp "$f" "$dst/$rel"
  done < <(find "$src" -name '*.fixture' | sort)
}
remove_fixtures() {  # source dir, target dir
  local src="$1" dst="$2" f rel
  while IFS= read -r f; do
    rel="${f#"$src"/}"; rel="${rel%.fixture}"
    rm -f "$dst/$rel"
  done < <(find "$src" -name '*.fixture' | sort)
}
# The findings the shared domain fixtures want, as `path:line: [domain] <start of the message>`.
domain_wants() {  # expected.txt
  local loc kind rest start n=0
  while read -r loc kind rest; do
    case "$loc" in ''|'#'*) continue ;; esac
    # A finding only the SwiftSyntax reader makes: the shell must not make it (the count check
    # fails if it does), so a fixed limit shows up here instead of passing silently.
    [ "$rest" = "swift-only" ] && continue
    case "$kind" in
      declares) start="[domain] a DomainMember declares" ;;
      stored) start="[domain] a DomainMember's domain is a stored let" ;;
      executor) start="[domain] a DomainMember takes its executor" ;;
      retroactive) start="[domain] a DomainMember conformance is on" ;;
      *) echo "self-test: unknown kind '$kind' in $1" >&2; return 1 ;;
    esac
    echo "$loc: $start"; n=$((n + 1))
  done < "$1"
  [ "$n" -gt 20 ] || { echo "self-test: only $n findings in $1" >&2; return 1; }
}

domain_state_fixture() {
  cat > "$1/Sources/SwiftStateTurns/TurnDomain.swift" <<'EOF'
final class DomainDelivery: @unchecked Sendable {
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    var scheduled = false
    #if DEBUG
    var probe = 0
    #endif
}
final class DomainBinding {
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    var previous: ObjectIdentifier?
}
EOF
}

self_test() {
  local dir out
  # The other fixtures' tasks (a machine file's, say) are not the ratchet's business.
  local LINT_TASK_COUNTS=off
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the path is local
  trap "rm -rf '$dir'" RETURN
  mkdir -p "$dir/Sources/App" "$dir/Sources/SwiftStateTurns" "$dir/Tests/SwiftStateTurnsTests/Support" "$dir/Examples"
  # The facade fixtures: one listed exception, and the facade's two forwarding calls listed as
  # a boundary file, as K2-2 lists the facade's file.
  local FACADE_EXCEPTIONS='
Sources/App/Facade.swift 1 a nonisolated read that needs no hop
'
  local ISOLATED_BOUNDARIES="$ISOLATED_BOUNDARIES
Sources/App/Facade.swift 2 the facade forwards on its core's executor
"
  local path n _reason
  while read -r path n _reason; do
    [ -n "$path" ] || continue
    mkdir -p "$dir/$(dirname "$path")"
    for _ in $(seq "$n"); do echo 'x.assumeIsolated { _ in }'; done > "$dir/$path"
  done <<<"$ISOLATED_BOUNDARIES"
  # Passing fixture. The marked file carries as many markers as ALLOW_MARKERS lists.
  domain_state_fixture "$dir"
  cat > "$dir/Sources/SwiftStateTurns/TurnCore.swift" <<'EOF'
public final class TurnCore<M: TurnMachine> {
    /// A doc line above the condition.
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var machine: M
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline package var onDiagnostic: ((TurnDiagnostic) -> Void)?
    @usableFromInline let clock: any TurnClock
    public var stats: TurnStats {
        var stats = counters
        return stats
    }
}
EOF
  # The rule's stated limit, not wanted behaviour: a file that only declares a machine's stored
  # data (no conformance clause, no turn) isn't read as a machine's file, so the task and the
  # shared class in it go unreported.
  cat > "$dir/Sources/App/Declared.swift" <<'EOF'
@PlainData
@TurnMachine
struct Declared { var n: Int }
final class Sentinel: @unchecked Sendable {}
func worker() { Task { } }
func reads(_ turn: Turn<Declared>, _ value: inout Int) {}
EOF
  cat > "$dir/Sources/App/Good.swift" <<'EOF'
// struct Fake: PlainData {} in a comment, and "extension X: PlainData" in a string.
let text = "struct S: PlainData {}"
@PlainData
struct Model: TurnMachine { var n: Int }
struct Box<T: PlainData>: Sendable where T: PlainData {}
func use<T>(_ value: T) where T: PlainData {}
protocol Constrained where Self: Sendable {}
typealias Pair = PlainPair<Int, Int>
// A protocol may refine PlainData: its conformers still need the requirement.
protocol Bridge: Sendable, PlainData {}
protocol WhereBridge where Self: PlainData {}
protocol WhereSplit
    where Self: Sendable & PlainData
{
}
actor Owner:
    TurnActor
{
    let core = makeCore()
    func local() { let core = self.core; _ = core }
}
actor Split {
    let core = makeCore()
}
enum Left {
    actor Pane {
        let core = makeCore()
    }
}
extension Left.Pane: TurnActor {}
enum Right {
    struct Pane {
        var core = 0
    }
}
extension Right.Pane {
    var core: Int { 0 }
}
EOF
  cat > "$dir/Sources/App/SplitConformance.swift" <<'EOF'
extension Split: TurnActor {}
actor Mailboxd: TurnActor {
    let core: TurnCore<M>
    nonisolated let mailbox: TurnMailbox<R>?
    init() {
        let core = makeCore()
        self.core = core
        self.mailbox = core.mailbox
        if let mailbox = self.mailbox { _ = mailbox }
    }
}
EOF
  # The domain rule's fixtures are files shared with TurnRulesLintDomainTests: the good ones here.
  local domain_fixtures="${LINT_TURNS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/Tests/Fixtures/DomainRule"
  copy_fixtures "$domain_fixtures/good" "$dir" || return 1
  # The fixture's marked file is a row named here, not whichever row comes first: the order of
  # ALLOW_MARKERS carries no meaning (#1289). Its row needs the fixture's 4 markers or more.
  local markers fixture_row='Tests/SwiftStateTurnsTests/Support/DemoActor.swift'
  markers="$(awk -v p="$fixture_row" '$1 == p { print $1, $2; exit }' <<<"$ALLOW_MARKERS")"
  if [ -z "$markers" ] || [ "${markers##* }" -lt 4 ]; then
    echo "self-test: ALLOW_MARKERS needs a row for $fixture_row listing 4 markers or more" >&2
    return 1
  fi
  {
    echo 'actor Replacing: TurnActor {'
    echo '    var core = makeCore() // lint-allow: turns-let-core: shows a replaced core is ignored'
    echo '    func reenter() { self.assumeIsolated { _ in } } // lint-allow: turns-isolated: shows the reentry stop'
    echo '    let unused = 0'
    echo '}'
    echo 'final class ClassMachine: TurnMachine, PlainData {} // lint-allow: turns-plain-data: the class-machine stop'
    echo 'extension ClassMachine { static func _plainDataCheck() {} } // lint-allow: turns-plain-data: its requirement'
    local extra
    extra=$(( ${markers##* } - 4 ))
    for _ in $(seq "$extra"); do echo 'let a = 0 // lint-allow: turns-isolated: fills the listed marker count'; done
  } > "$dir/${markers%% *}"
  # Every other listed file carries exactly its listed count.
  local listed count
  while read -r listed count _reason; do
    [ -n "$listed" ] && [ "$listed" != "${markers%% *}" ] || continue
    mkdir -p "$dir/$(dirname "$listed")"
    for _ in $(seq "$count"); do echo 'let a = 0 // lint-allow: turns-plain-data: fills the listed marker count'; done > "$dir/$listed"
  done <<<"$ALLOW_MARKERS"
  cat > "$dir/Sources/SwiftStateTurns/Core.swift" <<'EOF'
extension Int: PlainData {}
public final class WithdrawToken: @unchecked Sendable {}
public protocol TurnActor: Actor { var core: TurnCore<M> { get } }
public protocol TurnMachine: Sendable {}
EOF
  cat > "$dir/Sources/App/Facade.swift" <<'EOF'
enum KeeperOwner {
    case live(LiveTurns)
    case replay(ReplayOwner)
}
actor LiveTurns {
    nonisolated(unsafe) weak var facade: AnyObject?
    var count = 0
    func work() -> Int { count += 1; return count }
}
public actor LandKeeper<State> {
    let owner: KeeperOwner
    let live: LiveTurns
    nonisolated public var unownedExecutor: UnownedSerialExecutor { live.unownedExecutor }
    public init(live: LiveTurns) {
        self.live = live
        self.owner = .live(live)
    }
    public func count() -> Int { live.assumeIsolated { $0.work() } }
    @discardableResult
    public func join(
        playerID: String,
        clientID: String
    ) async throws -> Int {
        try await live.join(
            playerID: playerID,
            clientID: clientID
        )
    }
    package func closure() -> Int {
        live.assumeIsolated { turns in
            let a = turns.work()
            return a + 1
        }
    }
    public var state: Int {
        get async { await live.state }
    }
    public func located() async -> Int {
        switch owner {
        case .live(let live):
            return await live.located()
        case let .replay(replay):
            return replay.located()
        }
    }
    public func chained() async -> Int {
        await live
            .chained()
    }
    public nonisolated var exceptionCount: Int { 0 }
    private var computed: Int { 0 }
    private func helper() -> Int { if true { return 1 }; return 2 }
    package struct Outcome {
        var a: Int
        public func f() -> Int { a }
    }
}
extension LandKeeper {
    public func fromExtension() async -> Int { await live.fromExtension() }
}
EOF
  # Not the facade's file (no KeeperOwner): the rule is inert there.
  cat > "$dir/Sources/App/NotFacade.swift" <<'EOF'
actor LandKeeper {
    var x = 0
    public func f() -> Int { if true { return 1 }; return x }
}
EOF
  # table-key: each table its own key; a type spelled twice in one declaration counts once; a
  # key that is a generic parameter is skipped; a table named as a parameter's type is no
  # declaration; under Tests/ the rule doesn't read.
  cat > "$dir/Sources/App/Tables.swift" <<'EOF'
struct Owner {
    private var spelled: GenerationTable<SpelledKey> = GenerationTable<SpelledKey>()
    private var other = GenerationTable<OtherKey>()
    func read(_ table: GenerationTable<OtherKey>) {}
}
struct First<Key: Hashable & Sendable> { var table = GenerationTable<Key>() }
struct Second<Key: Hashable & Sendable> { var table = GenerationTable<Key>() }
struct Mentions {
    var view: GenerationTable<OtherKey> { table }
    let copy: GenerationTable<OtherKey> = Owner.saved
    let read: (GenerationTable<OtherKey>) -> Void = { _ in }
    let archive: [Int: GenerationTable<OtherKey>] = [:]
    var maybe: GenerationTable<OtherKey>? = nil
}
protocol Requires { associatedtype Assoc: Hashable; var table: GenerationTable<Assoc> { get } }
extension Requires { func rebuilt() { let table = GenerationTable<Assoc>(); _ = table } }
EOF
  cat > "$dir/Tests/SharedInTests.swift" <<'EOF'
var a = GenerationTable<Int>()
var b = GenerationTable<Int>()
EOF
  if ! out="$(lint "$dir" 2>&1)"; then
    echo "self-test: the passing fixture failed:"; echo "$out"; return 1
  fi
  # A check whose awk fails fails the lint instead of passing it (#1120). A shell function stands
  # in for awk and breaks the unchecked-state program only. It is defined outside the `$( )` and
  # its case patterns are parenthesized: bash 3.2 (macOS /bin/bash) ends a command substitution at
  # the `)` of a bare case pattern.
  # shellcheck disable=SC2329 # the lint's awk calls reach it
  awk() { case "$*" in (*'[unchecked-state]'*) command awk 'BEGIN {' ;; (*) command awk "$@" ;; esac; }
  local broken=0
  out="$(lint "$dir" 2>&1)" || broken=$?
  unset -f awk
  [ "$broken" -ne 0 ] || { echo "self-test: a broken awk passed the lint"; echo "$out"; return 1; }
  grep -q -F "lint-turns: awk failed in unchecked-state" <<<"$out" || { echo "self-test: no 'awk failed in unchecked-state' in:"; echo "$out"; return 1; }
  # Failing fixture: one hit per case.
  cat > "$dir/Sources/App/SharedKey.swift" <<'EOF'
struct Twice {
    var one = GenerationTable<SharedKey>()
    var two: GenerationTable<SharedKey> = .init()
}
EOF
  mkdir -p "$dir/Examples/Demo"
  echo 'let three = GenerationTable<SharedKey>()' > "$dir/Examples/Demo/Third.swift"
  cat > "$dir/Sources/App/SameLine.swift" <<'EOF'
var a = GenerationTable<LineKey>(), b: GenerationTable<LineKey> = .init(); var c: GenerationTable<LineKey> { didSet {} }
EOF
  cat > "$dir/Sources/App/SplitTable.swift" <<'EOF'
var first =
    GenerationTable<SplitKey>()
var second: GenerationTable<SplitKey>
    = GenerationTable<SplitKey>()
EOF
  cat > "$dir/Sources/App/Bad.swift" <<'EOF'
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
actor VarOwner: TurnActor {
    var core = makeCore()
}
// (the refining protocols are in the passing fixture)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
// (plain-data: PlainDataLintTests)
actor LocalOnly: TurnActor {
    func f() { let core = makeCore(); _ = core }
}
actor Elsewhere {
    var core = makeCore()
}
let x = 0 // lint-allow: turns-isolated: a marker outside Tests
//
//
//
//
//
enum A {
    actor Owner: TurnActor {
        let core = makeCore()
    }
}
enum B {
    actor Owner: TurnActor {
    }
}
extension B.Owner {
    var core: TurnCore<M> { fatalError() }
}
actor MailboxVar: TurnActor {
    let core = makeCore()
    var mailbox: TurnMailbox<R>? = nil
}
actor MailboxIsolated: TurnActor {
    let core = makeCore()
    let mailbox: TurnMailbox<R>?
    init() {
        mailbox = makeMailbox()
    }
}
actor MailboxValue: TurnActor {
    let core = makeCore()
    nonisolated let mailbox = makeMailbox()
}
extension MailboxValue {
    nonisolated var mailbox2: Int { 0 }
}
actor TabOwner: TurnActor {
	var core = makeCore()
}
EOF
  cat > "$dir/Sources/App/BadConformance.swift" <<'EOF'
extension Elsewhere: TurnActor {}
EOF
  # The bad ones: every finding of expected.txt (read with the good ones) is wanted, in the line's own words.
  copy_fixtures "$domain_fixtures/bad" "$dir" || return 1
  cat > "$dir/Sources/App/BadFacade.swift" <<'EOF'
enum KeeperOwner { case live(LiveTurns), replay(ReplayOwner) }
actor LandKeeper {
    let owner: KeeperOwner
    private var pendingFold: Int = 0
    nonisolated(unsafe) let leak = Box()
    var bare: Int
    public func guarded() async -> Int {
        if isDraining { return 0 }
        return await live.guarded()
    }
    package func crossed() {
        transport.assumeIsolated { _ in }
    }
    public func twice() async {
        await live.twice(); count += 1
    }
    public func arms() async -> Int {
        switch owner {
        case .live(let live):
            return await live.arms()
        case .replay:
            return 0
        }
    }
    var observed: Int = 0 { didSet { } }
    public func bareSelf() { assumeIsolated { _ in } }
}
EOF
  cat > "$dir/Sources/App/BadMachine.swift" <<'EOF'
struct Machine: TurnMachine {
    mutating func handle() { Task { } }
}
nonisolated(unsafe) var shared = 0
final class Box: @unchecked Sendable {}
func later() { Task(priority: .high) { } }
func typed() { _ = Task<Void, Never> { } }
func split() {
    Task
        .detached(priority: .high) { }
}
func spelled() { Task.init { }; Task.detached { } }
EOF
  # A machine declared with the attribute alone: its file is a machine's by its step.
  cat > "$dir/Sources/App/AttributeMachine.swift" <<'EOF'
@PlainData
@TurnMachine
struct Attributed {
    mutating func handle(_ input: Int, _ turn: inout Turn<Attributed>) { Task { } }
}
EOF
  # A machine's steps in another file than its declaration (the keeper's shape): a mail step.
  cat > "$dir/Sources/App/StepFile.swift" <<'EOF'
extension Declared {
    mutating func handleMail(_ mail: Int, _ turn: inout MailTurn<Declared>) {}
}
final class Shared: @unchecked Sendable {}
EOF
  # The qualified turn type alone in its file, so it is what makes the file a machine's.
  cat > "$dir/Sources/App/QualifiedStep.swift" <<'EOF'
extension Declared {
    mutating func handle(_ input: Int, _ turn: inout SwiftStateTurns.Turn<Declared>) {}
}
final class Shared: @unchecked Sendable {}
EOF
  # A machine in a package under Benchmarks/ (the adopter probe's shape) is read too.
  mkdir -p "$dir/Benchmarks/Probe/Sources/Lib"
  cat > "$dir/Benchmarks/Probe/Sources/Lib/ProbeSteps.swift" <<'EOF'
struct Probe: TurnMachine {}
final class Gate: @unchecked Sendable {}
EOF
  # The turn parameter on a line of its own (the keeper's long signatures).
  cat > "$dir/Sources/App/SplitSignature.swift" <<'EOF'
extension Declared {
    mutating func step(
        _ input: Int,
        _ turn: inout Turn<Declared>
    ) {}
}
func later() { Task { } }
EOF
  # A turn in a closure type.
  cat > "$dir/Sources/App/TurnClosure.swift" <<'EOF'
typealias MailStep = (inout MailTurn<Declared>) -> Void
final class Kept: @unchecked Sendable {}
EOF
  cat > "$dir/Tests/Marked.swift" <<'EOF'
let y = 0 // lint-allow: turns-isolated:
let z = 0 // lint-allow: turns-isolated: unlisted file, but a reason
let w = 0 // lint-allow: turns-isolated: the first reason // lint-allow: turns-plain-data: a hidden second
EOF
  echo 'y.assumeIsolated { _ in }' > "$dir/Sources/App/Calls.swift"
  # A missing guard and a new stored member in the second class must both be reported.
  local domain_file="$dir/Sources/SwiftStateTurns/TurnDomain.swift"
  awk '/@exclusivity/ && !removed { removed = 1; next } { print } /var previous:/ { print "    var added = 0" }' \
    "$domain_file" > "$dir/mutant"
  mv "$dir/mutant" "$domain_file"
  cp "$dir/Sources/SwiftStateTurns/TurnCore.swift" "$dir/GoodTurnCore.swift"
  cat > "$dir/Sources/SwiftStateTurns/TurnCore.swift" <<'EOF'
public final class TurnCore<M: TurnMachine> {
    @usableFromInline var bare = 0
    @exclusivity(unchecked)
    @usableFromInline var always = 0
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    /// A line between the condition and the var.
    @usableFromInline var separated = 0
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    private var hidden = false
    #if !DEBUG
    @exclusivity(unchecked)
    #endif
    @usableFromInline var oldCondition = 0
    @exclusivity(unchecked) @usableFromInline var inline = 0
    lazy var lazyOne = 0
    private(set) var privateSet = 0
    final var finalOne = 0
    @usableFromInline var observed = 0 {
        didSet { }
    }
    var observedInline = 0 { didSet { } }
    lazy var closureInit: [Int] = { [] }()
    var computed: Int {
        0
    }
    var computedNextLine: Int
    {
        0
    }
    var uninitialized: Int
    var observedNextBrace: Int
    { didSet { } }
    #if DEBUG
    @usableFromInline var debugOnly: Int?
    var debugSecond = 0
    #endif
    #if DEBUG
    /// A doc line between the condition and the first member.
    var debugDocumented = 0
    var debugDocumentedSecond = 0
    #endif
    #if DEBUG

    var debugAfterBlank = 0
    #endif
    #if DEBUG
    #else
    var releaseOnly = 0
    #endif
    #if DEBUG
    #if X
    var nested = 0
    #endif
    #endif
    #if DEBUG
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    var underBoth = 0
    #endif
    #endif
}
EOF
  out="$(lint "$dir" 2>&1)" && { echo "self-test: the failing fixture passed"; return 1; }
  local want wants domain_want_lines
  domain_want_lines="$(domain_wants "$domain_fixtures/bad/expected.txt")" || return 1
  wants='Bad.swift:3: [let-core] a TurnActor declares
Bad.swift:4: [let-core] a TurnActor'"'"'s core is a stored let
Bad.swift:15: [let-core] a TurnActor declares
Bad.swift:18: [let-core] a TurnActor declares
Bad.swift:19: [let-core] a TurnActor'"'"'s core is a stored let
Bad.swift:21: [allow] lint-allow markers are accepted only under Tests/
Bad.swift:33: [let-core] a TurnActor declares
Bad.swift:37: [let-core] a TurnActor'"'"'s core is a stored let
Bad.swift:41: [let-mailbox] a TurnActor'"'"'s mailbox is a stored nonisolated let, not a var
Bad.swift:45: [let-mailbox] a TurnActor'"'"'s mailbox is a nonisolated let
Bad.swift:47: [let-mailbox] a TurnActor'"'"'s mailbox is assigned from core.mailbox only
Bad.swift:52: [let-mailbox] a TurnActor'"'"'s mailbox is a nonisolated let
Bad.swift:57: [let-core] a TurnActor declares
Bad.swift:58: [let-core] a TurnActor'"'"'s core is a stored let
BadMachine.swift:2: [machine-file]
BadMachine.swift:4: [machine-file]
BadMachine.swift:5: [machine-file]
BadMachine.swift:6: [machine-file]
BadMachine.swift:7: [machine-file]
BadMachine.swift:9: [machine-file]
BadMachine.swift:12: [machine-file]
AttributeMachine.swift:4: [machine-file]
StepFile.swift:4: [machine-file]
QualifiedStep.swift:4: [machine-file]
ProbeSteps.swift:2: [machine-file]
SplitSignature.swift:7: [machine-file]
TurnClosure.swift:2: [machine-file]
Marked.swift:1: [allow] a lint-allow marker names a rule
Marked.swift:3: [allow] one lint-allow marker per line
Tests/Marked.swift: [allow] 1 marker(s), 0 listed
Calls.swift: [isolated]
BadFacade.swift: [isolated]
BadFacade.swift:4: [facade] the facade has no stored var besides owner
BadFacade.swift:5: [facade] no nonisolated(unsafe) member on the facade
BadFacade.swift:6: [facade] the facade has no stored var besides owner
BadFacade.swift:7: [facade] a public or package entry of the facade is one forwarding expression
BadFacade.swift:11: [facade] a public or package entry of the facade is one forwarding expression
BadFacade.swift:12: [facade] assumeIsolated in the facade file is live.assumeIsolated only
BadFacade.swift:14: [facade] a public or package entry of the facade is one forwarding expression
BadFacade.swift:17: [facade] a public or package entry of the facade is one forwarding expression
BadFacade.swift:25: [facade] the facade has no stored var besides owner
BadFacade.swift:26: [facade] a public or package entry of the facade is one forwarding expression
BadFacade.swift:26: [facade] assumeIsolated in the facade file is live.assumeIsolated only
TurnDomain.swift:4: [unchecked-state] a stored var of DomainDelivery
TurnDomain.swift:14: [unchecked-state] a stored var of DomainBinding
TurnCore.swift:2: [unchecked-state] a stored var
TurnCore.swift:3: [unchecked-state] @exclusivity(unchecked) outside
TurnCore.swift:4: [unchecked-state] a stored var
TurnCore.swift:9: [unchecked-state] a stored var
TurnCore.swift:15: [unchecked-state] @exclusivity(unchecked) outside
TurnCore.swift:17: [unchecked-state] a stored var
TurnCore.swift:18: [unchecked-state] @exclusivity(unchecked) on a line of its own only
TurnCore.swift:19: [unchecked-state] a stored var
TurnCore.swift:20: [unchecked-state] a stored var
TurnCore.swift:21: [unchecked-state] a stored var
TurnCore.swift:22: [unchecked-state] a stored var
TurnCore.swift:25: [unchecked-state] a stored var
TurnCore.swift:26: [unchecked-state] a stored var
TurnCore.swift:34: [unchecked-state] a stored var
TurnCore.swift:35: [unchecked-state] a stored var
TurnCore.swift:39: [unchecked-state] a stored var
TurnCore.swift:44: [unchecked-state] a stored var
TurnCore.swift:52: [unchecked-state] a stored var
TurnCore.swift:56: [unchecked-state] a stored var
TurnCore.swift:61: [unchecked-state] a stored var
SharedKey.swift:2: [table-key] the key type SharedKey keys 3 GenerationTable declarations
SharedKey.swift:3: [table-key] the key type SharedKey keys 3 GenerationTable declarations
Third.swift:1: [table-key] the key type SharedKey keys 3 GenerationTable declarations
SameLine.swift:1: [table-key] the key type LineKey keys 3 GenerationTable declarations
SameLine.swift:1: [table-key] the key type LineKey keys 3 GenerationTable declarations
SameLine.swift:1: [table-key] the key type LineKey keys 3 GenerationTable declarations
SplitTable.swift:1: [table-key] the key type SplitKey keys 2 GenerationTable declarations
SplitTable.swift:3: [table-key] the key type SplitKey keys 2 GenerationTable declarations'
  wants="$wants"$'\n'"$domain_want_lines"
  while IFS= read -r want; do
    if ! grep -q -F -- "$want" <<<"$out"; then
      echo "self-test: missing '$want' in:"; echo "$out"; return 1
    fi
  done <<<"$wants"
  local expected
  expected="$(grep -c . <<<"$wants")"
  if [ "$(grep -c . <<<"$out")" -ne "$expected" ]; then
    echo "self-test: expected $expected findings, got:"; echo "$out"; return 1
  fi
  # Every finding is followed by a `why:` and an `instead:` line, and the findings' own lines come
  # through unchanged (a grep of the first line keeps working).
  local hinted
  hinted="$(with_hints <<<"$out")"
  if [ "$(grep -v -E '^  (why|instead): ' <<<"$hinted")" != "$out" ]; then
    echo "self-test: the hints changed a finding's first line:"; echo "$hinted"; return 1
  fi
  if ! awk -v re='^[^ ]+: \\[[a-z-]+\\] ' '
      $0 ~ re { if (open) bad = 1; open = 1; w = 0; i = 0; next }
      /^  why: [^ ]/ { w++; next }
      /^  instead: [^ ]/ { i++; if (!open || w != 1 || i != 1) bad = 1; open = 0; next }
      END { if (open || bad) exit 1 }' <<<"$hinted"; then
    echo "self-test: a finding lacks its one why: and one instead: line:"; echo "$hinted"; return 1
  fi
  # A listed count that went down must be lowered.
  rm "$dir/Sources/App/Bad.swift" "$dir/Sources/App/BadConformance.swift" "$dir/Sources/App/BadMachine.swift" \
     "$dir/Sources/App/AttributeMachine.swift" "$dir/Sources/App/StepFile.swift" "$dir/Sources/App/QualifiedStep.swift" \
     "$dir/Benchmarks/Probe/Sources/Lib/ProbeSteps.swift" \
     "$dir/Sources/App/SplitSignature.swift" "$dir/Sources/App/TurnClosure.swift" \
     "$dir/Sources/App/BadFacade.swift" \
     "$dir/Sources/App/Calls.swift" "$dir/Tests/Marked.swift"
  remove_fixtures "$domain_fixtures/bad" "$dir"
  mv "$dir/GoodTurnCore.swift" "$dir/Sources/SwiftStateTurns/TurnCore.swift"
  domain_state_fixture "$dir"
  sed -i.bak 's/class DomainBinding/class Renamed/' "$dir/Sources/SwiftStateTurns/TurnDomain.swift"
  out="$(lint "$dir" 2>&1)" && { echo "self-test: missing DomainBinding passed"; return 1; }
  grep -q -F '[unchecked-state] DomainBinding not found' <<<"$out" || { echo "$out"; return 1; }
  domain_state_fixture "$dir"
  local first
  first="$(awk 'NF { print $1; exit }' <<<"$ISOLATED_BOUNDARIES")"
  sed -i.bak '1d' "$dir/$first" && rm -f "$dir/$first.bak"
  out="$(lint "$dir" 2>&1)" && { echo "self-test: a lowered count passed"; return 1; }
  grep -q -F "lower the list" <<<"$out" || { echo "self-test: no 'lower the list' in:"; echo "$out"; return 1; }
  # A facade exception that went away must be lowered too.
  sed -i.bak '/exceptionCount/d' "$dir/Sources/App/Facade.swift" && rm -f "$dir/Sources/App/Facade.swift.bak"
  out="$(lint "$dir" 2>&1)" && { echo "self-test: a lowered facade count passed"; return 1; }
  grep -q -F "lower FACADE_EXCEPTIONS" <<<"$out" || { echo "self-test: no 'lower FACADE_EXCEPTIONS' in:"; echo "$out"; return 1; }
  task_ratchet_test || return 1
  task_spellings_test || return 1
  # The verdict doesn't depend on the order of ALLOW_MARKERS' rows (#1289): the whole self-test
  # again, with the rows reversed. Skipped inside that rerun.
  if [ -z "${LINT_ORDER_RERUN:-}" ]; then
    local reversed
    reversed="$(awk 'NF { row[++n] = $0 } END { for (i = n; i >= 1; i--) print row[i] }' <<<"$ALLOW_MARKERS")"
    [ "$reversed" != "$(sed '/^$/d' <<<"$ALLOW_MARKERS")" ] || { echo "self-test: the reversed ALLOW_MARKERS equals the original"; return 1; }
    out="$(LINT_ORDER_RERUN=1 ALLOW_MARKERS="$reversed" self_test 2>&1)" \
      || { echo "self-test: the verdict depends on the order of ALLOW_MARKERS:"; echo "$out"; return 1; }
  fi
  echo "lint-turns: self-test passed"
}

# Each spelling of a task start counts as one site in an unlisted file, and the names and calls
# that only look like one count for nothing. Every miss is listed before the test fails.
task_spellings_test() {
  local dir out LINT_TASK_COUNTS='' name text missed=''
  local ALLOW_MARKERS='' ISOLATED_BOUNDARIES='' FACADE_EXCEPTIONS=''
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the path is local
  trap "rm -rf '$dir'" RETURN
  mkdir -p "$dir/Sources/App" "$dir/Sources/SwiftStateTurns"
  domain_state_fixture "$dir"
  cat > "$dir/Sources/SwiftStateTurns/TurnCore.swift" <<'EOF'
public final class TurnCore<M: TurnMachine> {
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var machine: M
    @usableFromInline let clock: any TurnClock
}
EOF
  local counted=(
    'plain|func f() { Task { await work() } }'
    'trailing closure with a capture list|func f() { Task { [weak self] in await work() } }'
    'arguments|func f() { Task(priority: .high) { await work() } }'
    'generics|func f() { Task<Void, Never> { await work() } }'
    'generics before arguments|func f() { Task<Void, Never>(priority: .low) { await work() } }'
    'nested parentheses in the arguments|func f() { Task(priority: p(x)) { await work() } }'
    'detached|func f() { Task.detached(priority: .low) { await work() } }'
    'operation: as the argument|func f() { Task(operation: { await work() }) }'
    'priority and operation:|func f() { Task(priority: .low, operation: { await work() }) }'
    'immediate|func f() { Task.immediate { await work() } }'
    'module-qualified|func f() { Swift.Task { await work() } }'
    'arguments over several lines|func f() {\n    Task(\n        priority: .low\n    ) {\n        await work()\n    }\n}'
    'brace on a later line|func f() {\n    Task(priority: .low)\n    {\n        await work()\n    }\n}'
  )
  local entry
  for entry in "${counted[@]}"; do
    name="${entry%%|*}"; text="${entry#*|}"
    printf '%b\n' "$text" > "$dir/Sources/App/S.swift"
    out="$(lint "$dir" 2>&1)" || true
    grep -q -F "S.swift: [task] 1 Task" <<<"$out" || missed="$missed
  not counted: $name"
  done
  # Names and calls that start no task.
  printf '%s\n' \
    'func f(_ g: inout TaskGroup<Void>) { g.addTask { } }' \
    'final class FooTask { func run() { FooTask { } } }' \
    'func g() async { try? await Task.sleep(nanoseconds: 1); _ = Task.isCancelled }' \
    'func h() { withTaskGroup(of: Int.self) { _ in } }' \
    'var stored: Task<Void, Never>? = nil' \
    '// Task { in a comment }' \
    'let text = "Task(priority: .low) { in a string }"' > "$dir/Sources/App/S.swift"
  out="$(lint "$dir" 2>&1)" || true
  if grep -q -F "[task]" <<<"$out"; then
    missed="$missed
  counted by mistake: names and calls that start no task"
  fi
  if [ -n "$missed" ]; then
    echo "self-test: the task ratchet misses these spellings:$missed"; return 1
  fi
}

# The Task ratchet: a file under Sources/ whose count of `Task {` and `Task.detached {` rises
# fails with its hints, a file whose count falls only prints a hint, and a file under Tests/, a
# comment or a string literal counts for nothing.
task_ratchet_test() {
  local dir out LINT_TASK_COUNTS
  # The real lists name files this fixture doesn't have.
  local ALLOW_MARKERS='' ISOLATED_BOUNDARIES='' FACADE_EXCEPTIONS=''
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the path is local
  trap "rm -rf '$dir'" RETURN
  mkdir -p "$dir/Sources/App" "$dir/Sources/SwiftStateTurns" "$dir/Tests"
  domain_state_fixture "$dir"
  cat > "$dir/Sources/SwiftStateTurns/TurnCore.swift" <<'EOF'
public final class TurnCore<M: TurnMachine> {
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var machine: M
    @usableFromInline let clock: any TurnClock
}
EOF
  LINT_TASK_COUNTS='
Sources/App/A.swift 2 the two timers
Sources/App/B.swift 1 the shutdown watcher
'
  cat > "$dir/Sources/App/A.swift" <<'EOF'
func a() {
    Task { await work() }
    Task<Void, Never> { await work() }
    // Task { in a comment }
    let text = "Task { in a string }"
    let group = TaskGroup()
}
EOF
  cat > "$dir/Sources/App/B.swift" <<'EOF'
func b() { Task.detached(priority: .low) { await work() } }
EOF
  printf 'func t() { Task { await work() } }\n' > "$dir/Tests/T.swift"
  if ! out="$(lint "$dir" 2>&1)"; then
    echo "self-test: the task ratchet fixture failed:"; echo "$out"; return 1
  fi
  [ -z "$out" ] || { echo "self-test: the task ratchet fixture printed:"; echo "$out"; return 1; }
  # A new Task in a listed file, and one in a new file, fail with the alternatives named.
  printf 'func a2() { Task { await work() } }\n' >> "$dir/Sources/App/A.swift"
  printf 'func c() { Task.detached { await work() } }\n' > "$dir/Sources/App/C.swift"
  out="$(lint "$dir" 2>&1)" && { echo "self-test: a new Task passed the ratchet"; return 1; }
  grep -q -F "A.swift: [task] 3 Task" <<<"$out" || { echo "self-test: no A.swift [task] finding in:"; echo "$out"; return 1; }
  grep -q -F "C.swift: [task] 1 Task" <<<"$out" || { echo "self-test: no C.swift [task] finding in:"; echo "$out"; return 1; }
  out="$(with_hints <<<"$out")"
  grep -q -F "  why: " <<<"$out" || { echo "self-test: the task finding has no why: in:"; echo "$out"; return 1; }
  grep -q -F "  instead: " <<<"$out" || { echo "self-test: the task finding has no instead: in:"; echo "$out"; return 1; }
  local want
  for want in "GenerationTable" "ifCurrent" "SingleFlight" "Lifecycle" "turn input"; do
    grep -q -F "$want" <<<"$out" || { echo "self-test: the task hint doesn't name '$want':"; echo "$out"; return 1; }
  done
  # A fall is no failure, only a hint to lower the stored count.
  : > "$dir/Sources/App/C.swift"
  sed -i.bak '$d' "$dir/Sources/App/A.swift" && rm -f "$dir/Sources/App/A.swift.bak"
  : > "$dir/Sources/App/B.swift"
  out="$(lint "$dir" 2>&1)" || { echo "self-test: a fall in the Task count failed:"; echo "$out"; return 1; }
  grep -q -F "hint: Sources/App/B.swift has 0 Task" <<<"$out" || { echo "self-test: no lowering hint in:"; echo "$out"; return 1; }
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
if out="$(lint "$root" 2>&1)"; then
  [ -z "$out" ] || printf '%s\n' "$out"
  echo "lint-turns: passed"
else
  with_hints <<<"$out"
  echo "lint-turns: FAILED"
  exit 1
fi
