// Tests/SwiftStateTurnsMacrosTests/TurnRulesLintTests.swift
//
// The turn core's source rules that scripts/lint-turns.sh used to hold alone, on SwiftSyntax's
// tree (#777), the way PlainDataLintTests reads plain-data. One shared reader parses each file
// once and keeps facts; one report applies the rules to them. A comment, a string, a raw string,
// a nested block comment or a tab can't hide code from it, and code inside an interpolation is
// still code.
//
//   domain           a type that conforms to DomainMember (on its own declaration, or through a
//                    protocol that refines it, to any depth) declares `let domain` as a stored
//                    member outside any `#if`, no other `domain` (a var or a computed property, in
//                    the type, in any extension of it, or in an extension of DomainMember or of a
//                    refining protocol), and no `unownedExecutor`: the conformance supplies it, so
//                    a member can't take another executor than its domain's (#1533). A conformance
//                    written in an extension is a finding: a retroactive one can give an actor
//                    declared elsewhere (another module, which no lint reads) a domain nothing here
//                    checked. `static` members don't count; escaped identifiers are their names.
//                    The core targets are exempt (they declare the protocol and its default). No
//                    lint-allow marker covers it. This reader is the gate (CI); scripts/lint-turns.sh
//                    is a best-effort pre-push check, and what it misses is marked `swift-only` in
//                    Tests/Fixtures/DomainRule/bad/expected.txt. Limits of both: a refinement
//                    through a `where Self: DomainMember` clause, a conformance through a typealias
//                    and one in another module aren't seen; an actor of another module can also
//                    return the right stored `domain` and declare its own executor, which only the
//                    run-time check of PR 4's handles catches.
//   let-core         a type that conforms to TurnActor (in its declaration or in an extension,
//                    in any file) declares `let core` as a member of its declaration, and no
//                    `var core` member anywhere.
//   let-mailbox      a TurnActor's `mailbox` member is a stored `nonisolated let` with no
//                    initial value, and every assignment to it reads `core.mailbox` (#725).
//                    No allow marker covers it.
//   machine-file     no task, `nonisolated(unsafe)` or `@unchecked Sendable` in a machine's
//                    file, outside Sources/SwiftStateTurns. A file is a machine's when it
//                    spells a `TurnMachine` conformance in a clause, or names a turn as an
//                    `inout` type anywhere (`inout Turn<…>`, `inout MailTurn<…>`, qualified
//                    or not: a step's parameter, on its own line or not, a closure type, a
//                    typealias): only a step is handed one. The attribute `@TurnMachine` is
//                    never read, so no spelling of it hides a machine, and a machine whose
//                    steps are in another file than its declaration is covered where its
//                    steps are. The limits: a file that only declares a machine's stored
//                    data, with its steps elsewhere, is not a machine's file; a step that takes
//                    its turn through a typealias (`typealias StepTurn = Turn<M>`, then
//                    `inout StepTurn`) isn't seen, here or in the script. This reader takes any
//                    tokens after `inout` (`SwiftStateTurns::Turn` too), where the script reads
//                    one `.` qualifier; the tests decide, so don't tune one to match the other.
//                    Files read: Sources/, Tests/, Examples/ and Benchmarks/.
//   flow-act         no `nonisolated(unsafe)` or `@unchecked Sendable` in a flow worker's body
//                    (D64): the closures of a call to `act` (its trailing closures and closure
//                    arguments, `act(before:)`'s hold included), a closure passed as a `run:`
//                    argument, and the closure that initializes a binding typed `FlowRun<…>`,
//                    nested closures and local types included. The worker's access is
//                    non-Sendable and the compiler's region checks keep it in the body
//                    (scripts/must-not-compile/flows/); only those two spellings would carry it
//                    out. The limit: a box declared outside the body (a file-scope
//                    `@unchecked Sendable` class the body writes into) isn't read; review catches
//                    it. A `run` passed by name is read where its closure is written only when
//                    that binding is typed `FlowRun<…>`. Everywhere, core included; no allow
//                    marker covers it; no copy in the script.
//                    Other shapes it doesn't read: a worker written as a named function
//                    (`run: work`), a helper the body calls, and a closure stored unannotated and
//                    passed later.
//   flow-access      every flow access type (D64) carries `@available(*, unavailable)
//                    extension T: Sendable {}` in some file: a struct that holds only an actor
//                    is `Sendable` without it, and the compiler's region checks then let the
//                    access out of the body. An access type is the right side of a `typealias
//                    FlowAccess =` or `typealias Access =`, or the `borrowing` parameter type of
//                    a `withAccess` outside a protocol; `Never` (no access) is skipped. Names
//                    are compared as spelled, by last component. No allow marker covers it.
//   isolated         no `assumeIsolated` outside the boundary files listed below, and no more
//                    calls in a listed file than its count.
//   unchecked-state  every stored var in a listed class carries `@exclusivity(unchecked)` under
//                    exactly `#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED` (#621), unless it is
//                    the first member of an `#if DEBUG` clause (debug builds keep the checks).
//   table-key        one key type per `GenerationTable` (#1198): under Sources/ and Examples/,
//                    no key type `X` keys two tables, so a ticket or a reservation of one table
//                    is a compile error at another's. A table is a binding (a stored property
//                    or a local; each binding of `var a = …, b = …` is one) that builds one:
//                    storage of type `GenerationTable<X>`, annotated with no initial value or
//                    one that constructs it, or initialized by `GenerationTable<X>(…)`. A copy,
//                    a getter, a parameter, a return, an alias, or a type that only contains a
//                    table (an optional, a collection, a closure) is no table. A key that is a
//                    generic parameter of an enclosing declaration is skipped. Keys are compared
//                    as spelled, with no type resolution (`K` and `Module.K` are two). No allow
//                    marker covers it.
//
// Together with plain-data (PlainDataLintTests) these tests are the authoritative check.
// scripts/lint-turns.sh keeps the same rules on a line-oriented reader as a fast pre-filter for
// scripts/pre-push-checks.sh (no build): it can miss what a line reader can't see. The `facade`
// rule (over the file that declares `KeeperOwner`, KeeperOwner.swift) stays in the script alone. The allow markers and the boundary list are
// listed here; the script holds a copy for its pre-filter, and `scriptListsMatch` keeps the two
// equal (rows split on any white space; a row that doesn't parse or repeats a path fails).
//
// A file the parser had to recover (unexpected nodes at their line, any other recovery at line 1)
// is a finding: a member it lost has no facts. The file set is `swiftFiles`' (PlainDataLintTests.swift): it follows
// directory symlinks and skips `.build` and `node_modules` only beside a manifest, where the
// script's `find` follows none and skips `.build` anywhere; it reads the superset, and a
// directory it can't read fails the scan with its path.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

enum TurnRulesLint {
    /// A file with its listed count and the reason it is listed.
    struct Listed: Equatable, Sendable {
        let path: String
        let count: Int
        let reason: String
    }

    /// Test files that carry allow markers, with their counts. A list grows only in a change
    /// that adds the rule or runtime path its markers witness, with each marker mapped to the
    /// code it guards; a marker goes when that code goes. A count below its listed value fails
    /// until the list is lowered in the same change.
    static let allowMarkers: [Listed] = [
        Listed(path: "Tests/SwiftStateTurnsTests/Support/DemoActor.swift", count: 6, reason: "the runtime stops (reentry, a replaced core, a class machine and its checks)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift", count: 2, reason: "a join admission re-enters its keeper, which the sentinel refuses, for the refused drain and the finalizer case of the join flow (#954 5b-2b-1, cases 2 and 5), and refuses a nested query in a keeper step (#1335 F5-0)"),
        Listed(path: "Tests/SwiftStateTreeTests/PrologueR3RowsTests.swift", count: 1, reason: "the empty-room re-arm re-enters its keeper during its flush, which the sentinel refuses, so its late re-entry backstop fails the land in the re-arm step (#1425, Codex r3 on #1430)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperReentryTrapTests.swift", count: 1, reason: "a handler that re-enters its keeper, to show the exclusivity trap of the model access (LandKeeper.withHandlerStep)"),
        Listed(path: "Tests/SwiftStateTreeTests/DecimalRegistrationTests.swift", count: 1, reason: "a Decimal in state for the registration walk (#597), which keeps guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperTurnSkeletonTests.swift", count: 5, reason: "the keeper refuses a synchronous re-entry from a transport or a staged effect during a turn body, its backstop applies one (and refuses the intake whose input it dropped), and an attach from the callback is refused (#700)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift", count: 3, reason: "one reverse admission during an adapter step (#1625 S2), and twice an action handler calls the facade during a tickless input step, which refuses it and ends the land before the output step (#1089 r2, S-A) or, with no port, in the turn (#1090)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/TransportAdapterJoinFlipTests.swift", count: 3, reason: "a tick handler (#1089 r1, MF-1), a sync plan (#1095) or the hash of a map key in the table writes of the commit (#1101, #1105) call the facade during the step, which refuses it and ends the land"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/TransportAdapterSyncLagTests.swift", count: 1, reason: "a log handler run by the sync commit calls the facade, which refuses it after the commit (#1105)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/TransportAdapterJoinHeldEventsTests.swift", count: 1, reason: "a log handler run by the sync commit (the joining-event drop line, the error line of the lifecycle log) calls the facade, which refuses it after the commit (#1105)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/FlipTimeoutCommitTests.swift", count: 1, reason: "the synchronous timeout log handler reads the adapter handoff flag on its executor without entering the core"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/JoinStartCommitTests.swift", count: 1, reason: "the synchronous join log handler reads the adapter handoff flag on its executor without entering the core"),
        Listed(path: "Tests/SwiftStateTreeTests/InTurnSyncFoldReportTests.swift", count: 5, reason: "a fold-recording transport calls back into its keeper from a tick turn port call, which the sentinel refuses (#700), and from the phase query of initialization (#901)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift", count: 24, reason: "the core differential ordered trace and its backstop case: a tracing port and a tick handler re-enter the keeper (or the source keeper of the core twin) mid-step, which the sentinel refuses (#700 K2-1); a sync draft factory and an OnJoin handler re-enter the same way, for the in-body re-entry and the failure of a frozen land, and the settle witness re-enters for its callOut case (#700 K2-2a); the OnInitialize body re-enters, for the T11 late re-entry twin (#966); and a join report re-enters, for the refused report in a shutdown batch, and OnInitialize re-enters again, for a stop parked during the initialization, and the OnInitialize validate re-enters before it throws (#969); and a join admission re-enters, for its callOut case (#700 K2-2 commit 3b); and the fold read and the joins read re-enter, for the turn end of the refused calls (Review r1 on #990); and the draft factory of the clear an admission makes re-enters, for the in-step admission (#700 K2-2 commit 4); and a settle witness calls back into the facade, for the refusal during a step (#700 K2-2 commit 4d-1); and a sync query witness and the sync handler call back into the facade, for the refusal outside a frame (Review r1 on #997); and a payload encoder, the end probe of the empty drain and an unbound witness call back into the facade, for the encode site, the step backstop and the tickless record (Review r2 on #997); and the sync handler re-armed after its unarmed fold control (Review r3 on #997); and a probe reads the facade debug state inside a step, for the in-step debug reads (Review r4 on #1004); and a probe reads entrySession inside a step, for its refusal that fails the land (#1074); and the tick handler re-armed on a failed land, for the second half of the backstop case (#1090)"),
        Listed(path: "Tests/SwiftStateTreeTests/TransportAttachOnceTests.swift", count: 4, reason: "the keeperAttached call of a port re-enters its keeper inside the attach step (R11), and the sync phase of an attached port re-enters it and refuses the nested query of an unattached adapter (R10, R10b) or one presenting another keeper attachment (Codex M1), which the keeper refuses (#1522)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperCorePathTests.swift", count: 2, reason: "the witness of the init transport re-enters its keeper during the .attachTransport step of the owned core, which the step guard refuses (Review MF1 on #1037); a twin witness reads stateSnapshot() there (Review S2 on #1221)"),
        Listed(path: "Tests/SwiftStateTreeTests/ShutdownTurnTests.swift", count: 2, reason: "the post-step hook, which runs on the core inside its step, posts a land failure as the next input, for a leave whose OnLeave the failure drops before its drain (droppedLeaveArmsNoDestroyTimer, #700 K2-3), or the empty-room timer firing at the end of the stop step (#1090)"),
        Listed(path: "Tests/SwiftStateTreeTests/TickLandFailureBeforeFirstTickTests.swift", count: 1, reason: "a sync handler calls the facade outside any frame, for the backstop site outside a tick (#1090)"),
        Listed(path: "Tests/SwiftStateTreeTests/InitAndDrainSegmentTests.swift", count: 1, reason: "OnInitialize re-enters its keeper outside any call out, which the late backstop applies after the body (T11, #700 K2-1b)"),
        Listed(path: "Tests/SwiftStateTreeTests/NestedNodePolicyTests.swift", count: 1, reason: "a class in state for the runtime walk (#464), which keeps guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncRegistrationTests.swift", count: 3, reason: "a class, open types and an Any in state for the runtime walks (#464, #535), which keep guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncTableDiffTests.swift", count: 2, reason: "classes in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncTableFallbackFieldsTests.swift", count: 1, reason: "a class in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncWrapperInPlaceTests.swift", count: 1, reason: "a shared box that tells a copy of a synced value from an in-place change (the probe is a class holder on purpose)"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncValueSemanticsTests.swift", count: 9, reason: "classes in state for the runtime walk (#464), which keeps guarding hand-written witnesses"),
    ]

    /// Boundary files that enter another actor's isolation synchronously, with their call counts
    /// and the reason each may.
    static let isolatedBoundaries: [Listed] = [
        Listed(path: "Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift", count: 8, reason: "the keeper calls the adapter inside its turn (the settle phase and the in-step admission and the in-step retirement of a turn core included, and the keeperAttached call of the attach step, #1522), on their shared executor"),
        Listed(path: "Sources/SwiftStateTreeTransport/TransportAdapter.swift", count: 5, reason: "the adapter submits sync streams into its keeper, a flow worker act (B2-1) asks its keeper for a sync ticket and a sync turn, and a nested entry into its core is refused through its keeper, on their shared executor"),
        Listed(path: "Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift", count: 3, reason: "the adapter flow access (D64, B2-1) has two sync acts, B3-1b added disconnect detach and clear, and B3-2b added one join start act. #546 B3-3d 1c-2c removed the seven join end acts and B3-1c PR 2 removed the flip timeout act added in B3-2c. B3-1c PR 3 removed the join start act, and PR 4 the disconnect detach and clear. The debug nested-entry probe accounts for the third access"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/AdapterDomainTests.swift", count: 1, reason: "the real adapter, the keeper, its core and a member of the keeper domain share one executor, so the test crosses between every two of them synchronously (#1533 PR 3)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/AdapterRecoveryTests.swift", count: 3, reason: "the recovery reporter samples the adapter and keeper cores synchronously on the shared executor the tests verify (#1625 P9)"),
        Listed(path: "Tests/SwiftStateTreeTransportTests/NestedEntryRetirementTests.swift", count: 2, reason: "the borrow trace samples the adapter core synchronously in its own hooks, on the shared executor (#1625 PR C)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperDomainTests.swift", count: 1, reason: "the keeper's domain members, its core and a forwarder share one executor, so the test crosses between every two of them synchronously (#1533 PR 3)"),
        Listed(path: "Tests/SwiftStateTurnsTests/DomainMemberTests.swift", count: 3, reason: "the members of one domain share its executor, so the test crosses between them synchronously in both directions, with a TurnActor too (#1533 PR 2)"),
        Listed(path: "Tests/SwiftStateTurnsTests/NestedEntryTests.swift", count: 1, reason: "the nested entry tests synchronously enter a sibling on the same domain executor from a held step (#1625)"),
        Listed(path: "Tests/SwiftStateTurnsTests/Support/OwedMember.swift", count: 3, reason: "the owed-command rows enter a sibling member synchronously from a step, and a command crosses into another member, one whose machine owes nothing included, to show that the C5 trap of 0a stops it (#546 B3-1c 0a)"),
        Listed(path: "Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift", count: 1, reason: "a sibling on the same domain injects a current-incarnation completion after detach and before cancellation (#1625 A3)"),
        Listed(path: "Tests/SwiftStateTurnsTests/Support/FlowProbeActor.swift", count: 1, reason: "the probe flow access (D64) reads the actor model inside a worker act, which runs on the actor"),
        Listed(path: "Sources/SwiftStateTree/Runtime/KeeperOwner.swift", count: 1, reason: "the synchronous keeper entries forward to its core on the executor they share (4d-5)"),
    ]

    /// Both readers use the same class-to-file list. An unreadable or malformed list fails closed.
    static let uncheckedClasses: [String: String] = {
        let url = turnRulesRoot.appendingPathComponent("scripts/turns-unchecked-state.txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var paths: [String: String] = [:]
        for row in text.split(whereSeparator: \.isNewline) {
            let fields = row.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count == 2, paths[fields[0]] == nil else { return [:] }
            paths[fields[0]] = fields[1]
        }
        return paths
    }()

    /// The rules an allow marker may name.
    static let markerRules: Set<String> = ["plain-data", "let-core", "machine-file", "isolated"]

    /// The allow marker's start, built in two parts so this file holds no marker itself (the
    /// script's marker count reads raw lines).
    static let markerStart = "// lint-" + "allow: turns-"
    static let markerBare = "// lint-" + "allow:"

    /// The core targets declare the requirements the rules enforce.
    static func isCore(_ path: String) -> Bool {
        path.hasPrefix("Sources/SwiftStateTurns/") || path.hasPrefix("Sources/SwiftStateTurnsMacros/")
    }

    // MARK: - Facts of one file

    enum Marker: Equatable, Sendable {
        case valid(String)
        case malformed
        case two
    }

    enum TypeKind: Sendable { case actor, extensionOf, other, protocolType }

    /// A type, extension or protocol and what its inheritance clause names.
    struct TypeFact: Sendable {
        let name: String
        let kind: TypeKind
        let turnActor: Bool
        let turnMachine: Bool
        /// Every identifier its inheritance clause names (the domain rule follows refinements).
        let inherits: Set<String>
        let line: Int
    }

    /// An actor or an extension: what the let-core and let-mailbox rules read, decided once the
    /// TurnActor names of every file are known.
    struct Candidate: Sendable {
        let name: String
        let isExtension: Bool
        let line: Int
        let hasLetCore: Bool
        let varCoreLines: [Int]
        let mailbox: [Located]
        /// A stored `let domain`, the lines of any other `domain` member, and of `unownedExecutor`.
        let hasLetDomain: Bool
        let otherDomainLines: [Int]
        let executorLines: [Int]
    }

    struct Located: Sendable {
        let line: Int
        let message: String
    }

    struct Facts: Sendable {
        var markers: [Int: Marker] = [:]
        var assumeIsolatedLines: [Int] = []
        var rawCrossings: [Int] = []
        var taskLines: [Int] = []
        var unsafeLines: [Int] = []
        /// `nonisolated(unsafe)` and `@unchecked Sendable` inside a flow worker's body (flow-act).
        var workerUnsafeLines: [Int] = []
        /// The flow access types the file names (flow-access), with their lines.
        var accessTypes: [(name: String, line: Int)] = []
        /// The types the file marks `@available(*, unavailable) extension T: Sendable`.
        var unavailableSendable: Set<String> = []
        /// Whether the file names a turn as an `inout` type (`inout Turn<…>`, `inout MailTurn<…>`).
        var takesTurn = false
        var types: [TypeFact] = []
        var candidates: [Candidate] = []
        /// One entry per listed class declaration: its findings and its count of stored vars.
        var checkedClasses: [(name: String, findings: [Located], stored: Int)] = []
        /// The first line of unexpected nodes, or line 1 when only `hasError` knows of the recovery, or nil.
        var parseErrorLine: Int?
        /// The `GenerationTable`s the file's bindings build: each one's key type and its
        /// declaration's line, one entry per binding.
        var tableKeys: [(key: String, line: Int, extended: String?)] = []
        /// Each type's generic parameters and a protocol's associated types, by bare name: an
        /// extension's table keyed by one of them (in any file) isn't a concrete key.
        var typeParameters: [String: Set<String>] = [:]

        func allows(_ line: Int, _ rule: String) -> Bool {
            if case .valid(let r)? = markers[line] { return r == rule }
            return false
        }
    }

    static func facts(in source: String) -> Facts {
        let tree = Parser.parse(source: source)
        let visitor = FactsVisitor(converter: SourceLocationConverter(fileName: "", tree: tree))
        visitor.walk(tree)
        var facts = visitor.facts
        // Whatever recovery left no node or token to point at is still an error: line 1.
        if tree.hasError, facts.parseErrorLine == nil { facts.parseErrorLine = 1 }
        return facts
    }

    /// The marker a `//` comment holds, wherever in the comment it starts (a line reader sees
    /// it there, so a marker is counted there too), or nil.
    static func marker(in comment: String) -> Marker? {
        var from = comment.startIndex
        // The first occurrence a line reader would match: a rule name starts right after it. One
        // that doesn't (`turns-0`) is skipped, so it can't hide a well-formed marker after it.
        while let start = comment.range(of: markerStart, range: from..<comment.endIndex) {
            let rest = comment[start.upperBound...]
            guard let first = rest.first, first == "-" || ("a"..."z").contains(first) else {
                from = start.upperBound
                continue
            }
            if rest.contains(markerBare) { return .two }
            let rule: Substring
            let reason: String
            if let colon = rest.firstIndex(of: ":") {
                rule = rest[..<colon]
                reason = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            } else {
                rule = rest
                reason = ""
            }
            return markerRules.contains(String(rule)) && reason.count >= 10 ? .valid(String(rule)) : .malformed
        }
        return nil
    }

    static func lastComponent(_ name: String) -> String {
        name.split(separator: ".").last.map(String.init) ?? name
    }

    // MARK: - The report

    static let domainDeclares = "[domain] a DomainMember declares 'let domain' as a stored member, outside any #if"
    static let domainRetroactive = "[domain] a DomainMember conformance is on the actor's own declaration, not in an extension: a retroactive one can give an actor declared elsewhere a domain this lint never read"
    static let domainStored = "[domain] a DomainMember's domain is a stored let, not a var or a computed property"
    static let domainExecutor = "[domain] a DomainMember takes its executor from the conformance: it declares no unownedExecutor"

    static func tableKeyMessage(_ key: String, _ count: Int) -> String {
        "[table-key] the key type \(key) keys \(count) GenerationTable declarations: give each table its own key type, so one table's ticket can't be checked against another (#1198)"
    }
    static let flowActMessage = "[flow-act] no nonisolated(unsafe) or @unchecked Sendable in a flow worker's body (an act's closure, a run): they would carry the host's access out (D64)"
    static func flowAccessMessage(_ name: String) -> String {
        "[flow-access] the flow access type \(name) has no `@available(*, unavailable) extension \(name): Sendable {}`: a struct that holds only an actor is Sendable without it, and the access leaves the act's body (D64)"
    }
    static let parseMessage = "[parse] the file doesn't parse cleanly: the rules read a recovered tree, and a member the parser lost has no facts"
    static let markerMessage = "[allow] a lint-allow marker names a rule (plain-data|let-core|machine-file|isolated) and a reason of at least ten characters"

    /// The findings over `files` (path to source), as `path:line: [rule] message` or
    /// `path: [rule] message`, sorted.
    static func report(
        _ files: [String: Facts],
        allowMarkers: [Listed] = TurnRulesLint.allowMarkers,
        isolatedBoundaries: [Listed] = TurnRulesLint.isolatedBoundaries
    ) -> [String] {
        var out: [String] = []

        // The names that conform to TurnActor, outside the core.
        var actors: Set<String> = []
        var qualified: Set<String> = []
        var declared: Set<String> = []
        for (path, facts) in files where !isCore(path) {
            for type in facts.types where type.turnActor {
                actors.insert(lastComponent(type.name))
                if type.kind == .extensionOf { qualified.insert(type.name) } else { declared.insert(lastComponent(type.name)) }
            }
        }

        // The names that conform to DomainMember outside the core: directly, or through a
        // protocol that refines it, to any depth (a refinement may be declared in the core).
        var domainProtocols: Set<String> = ["DomainMember"]
        var grew = true
        while grew {
            grew = false
            for facts in files.values {
                for type in facts.types where type.kind == .protocolType
                    && !domainProtocols.contains(lastComponent(type.name))
                    && !type.inherits.isDisjoint(with: domainProtocols) {
                    domainProtocols.insert(lastComponent(type.name))
                    grew = true
                }
            }
        }
        var members: Set<String> = []
        var membersQualified: Set<String> = []
        var membersDeclared: Set<String> = []
        for (path, facts) in files where !isCore(path) {
            for type in facts.types where type.kind != .protocolType && !type.inherits.isDisjoint(with: domainProtocols) {
                members.insert(lastComponent(type.name))
                if type.kind == .extensionOf { membersQualified.insert(type.name) } else { membersDeclared.insert(lastComponent(type.name)) }
            }
        }

        // The types some file marks not Sendable, for flow-access.
        let markedNotSendable = Set(files.values.flatMap { $0.unavailableSendable.map(lastComponent) })

        var markerCounts: [String: Int] = [:]
        var isolatedCounts: [String: Int] = [:]
        for (path, facts) in files {
            if let line = facts.parseErrorLine { out.append("\(path):\(line): \(parseMessage)") }
            // Allow markers: well-formed, one per line, and only under Tests/.
            for (line, marker) in facts.markers {
                switch marker {
                case .malformed: out.append("\(path):\(line): \(markerMessage)")
                case .two: out.append("\(path):\(line): [allow] one lint-allow marker per line")
                case .valid:
                    if path.hasPrefix("Tests/") { markerCounts[path, default: 0] += 1 }
                    else { out.append("\(path):\(line): [allow] lint-allow markers are accepted only under Tests/") }
                }
            }

            // A synchronous boundary must use the checked package wrapper.
            // This checks direct calls in the closure, not indirect helper bodies.
            if path.hasPrefix("Sources/") {
                for line in facts.rawCrossings {
                    out.append("\(path):\(line): [raw-crossing] use the checked turn entry inside assumeIsolated")
                }
            }
            // isolated: unmarked calls per file, against the list.
            let calls = facts.assumeIsolatedLines.filter { !facts.allows($0, "isolated") }.count
            if calls > 0 { isolatedCounts[path] = calls }

            // flow-access, everywhere.
            for access in facts.accessTypes where !markedNotSendable.contains(lastComponent(access.name)) {
                out.append("\(path):\(access.line): \(flowAccessMessage(access.name))")
            }

            // flow-act, everywhere.
            for line in Set(facts.workerUnsafeLines).sorted() {
                out.append("\(path):\(line): \(flowActMessage)")
            }

            if isCore(path) { continue }

            // machine-file
            if facts.takesTurn || facts.types.contains(where: { $0.turnMachine && $0.kind != .protocolType }) {
                let lines = Set((facts.taskLines + facts.unsafeLines).filter { !facts.allows($0, "machine-file") })
                for line in lines.sorted() {
                    out.append("\(path):\(line): [machine-file] no task, nonisolated(unsafe) or @unchecked Sendable in a machine's file")
                }
            }

            // let-core and let-mailbox, on the types that conform to TurnActor by name.
            for candidate in facts.candidates {
                let bare = lastComponent(candidate.name)
                guard actors.contains(bare) else { continue }
                if candidate.isExtension, candidate.name.contains("."),
                   !qualified.contains(candidate.name), !declared.contains(bare) { continue }
                var marked = false
                for line in candidate.varCoreLines {
                    if facts.allows(line, "let-core") { marked = true }
                    else { out.append("\(path):\(line): [let-core] a TurnActor's core is a stored let, not a var") }
                }
                if !candidate.isExtension, !candidate.hasLetCore, !marked {
                    out.append("\(path):\(candidate.line): [let-core] a TurnActor declares 'let core' as a member")
                }
                for item in candidate.mailbox { out.append("\(path):\(item.line): \(item.message)") }
            }

            // domain, on the types that conform to DomainMember by name, and on the extensions
            // of DomainMember and of the protocols that refine it.
            for candidate in facts.candidates {
                let bare = lastComponent(candidate.name)
                if !(candidate.isExtension && domainProtocols.contains(bare)) {
                    guard members.contains(bare) else { continue }
                    if candidate.isExtension, candidate.name.contains("."),
                       !membersQualified.contains(candidate.name), !membersDeclared.contains(bare) { continue }
                }
                if !candidate.isExtension, !candidate.hasLetDomain {
                    out.append("\(path):\(candidate.line): \(domainDeclares)")
                }
                for line in candidate.otherDomainLines { out.append("\(path):\(line): \(domainStored)") }
                for line in candidate.executorLines { out.append("\(path):\(line): \(domainExecutor)") }
            }
            for type in facts.types where type.kind == .extensionOf && !type.inherits.isDisjoint(with: domainProtocols) {
                out.append("\(path):\(type.line): \(domainRetroactive)")
            }
        }

        // Allow markers against their list.
        let listedMarkers = Dictionary(allowMarkers.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
        for (path, count) in markerCounts where count > listedMarkers[path, default: 0] {
            out.append("\(path): [allow] \(count) marker(s), \(listedMarkers[path, default: 0]) listed in ALLOW_MARKERS")
        }
        for (path, listed) in listedMarkers where markerCounts[path, default: 0] < listed {
            out.append("\(path): [allow] \(markerCounts[path, default: 0]) marker(s), listed \(listed): lower ALLOW_MARKERS")
        }

        // assumeIsolated calls against the boundary list.
        let listedBoundaries = Dictionary(isolatedBoundaries.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
        for (path, count) in isolatedCounts where count > listedBoundaries[path, default: 0] {
            out.append("\(path): [isolated] \(count) assumeIsolated call(s), \(listedBoundaries[path, default: 0]) allowed: a step doesn't call out; list a boundary file only with a reason")
        }
        for (path, listed) in listedBoundaries where isolatedCounts[path, default: 0] < listed {
            out.append("\(path): [isolated] \(isolatedCounts[path, default: 0]) assumeIsolated call(s), listed \(listed): lower the list in TurnRulesLintTests.swift")
        }

        // table-key, over Sources/ and Examples/.
        var typeParameters: [String: Set<String>] = [:]
        for facts in files.values {
            typeParameters.merge(facts.typeParameters) { $0.union($1) }
        }
        var tables: [String: [(path: String, line: Int)]] = [:]
        for (path, facts) in files where path.hasPrefix("Sources/") || path.hasPrefix("Examples/") {
            for table in facts.tableKeys {
                if let extended = table.extended, typeParameters[extended]?.contains(table.key) == true { continue }
                tables[table.key, default: []].append((path, table.line))
            }
        }
        for (key, declarations) in tables where declarations.count > 1 {
            for declaration in declarations {
                out.append("\(declaration.path):\(declaration.line): \(tableKeyMessage(key, declarations.count))")
            }
        }

        if uncheckedClasses.isEmpty {
            out.append("scripts/turns-unchecked-state.txt: [unchecked-state] missing, empty or malformed class list")
        }
        for (name, path) in uncheckedClasses {
            guard let file = files[path] else {
                out.append("\(path): [unchecked-state] not found: the rule checks \(name)'s stored vars there")
                continue
            }
            let runs = file.checkedClasses.filter { $0.name == name }
            if runs.isEmpty {
                out.append("\(path): [unchecked-state] \(name) not found")
            } else if runs.allSatisfy({ $0.stored == 0 }) {
                out.append("\(path): [unchecked-state] no stored var of \(name) found: the rule matches nothing")
            }
            for run in runs {
                for item in run.findings { out.append("\(path):\(item.line): \(item.message)") }
            }
        }
        return out.sorted()
    }

    /// The report over sources held in memory.
    static func check(
        _ sources: [String: String],
        allowMarkers: [Listed] = TurnRulesLint.allowMarkers,
        isolatedBoundaries: [Listed] = TurnRulesLint.isolatedBoundaries
    ) -> [String] {
        report(sources.mapValues { facts(in: $0) }, allowMarkers: allowMarkers, isolatedBoundaries: isolatedBoundaries)
    }

    static let uncheckedOutside = "[unchecked-state] @exclusivity(unchecked) outside #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: debug builds and that flag keep the checks"
    static let uncheckedInline = "[unchecked-state] @exclusivity(unchecked) on a line of its own only, under #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: inline it is unchecked in debug builds too"
    static func uncheckedMissing(_ name: String) -> String {
        "[unchecked-state] a stored var of \(name) without #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED / @exclusivity(unchecked) / #endif on the lines above it"
    }
}

private final class FactsVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var facts = TurnRulesLint.Facts()

    init(converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    private func line(_ node: some SyntaxProtocol) -> Int {
        node.startLocation(converter: converter).line
    }

    private func identifier(_ token: TokenSyntax) -> String? {
        guard case .identifier(let text) = token.tokenKind else { return nil }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
    }

    /// Whether `token`'s own name is `name` (an identifier or a keyword spelled as one).
    private func isName(_ token: TokenSyntax, _ name: String) -> Bool {
        identifier(token) == name || token.text == name
    }

    // MARK: Tokens: markers and assumeIsolated

    private func markers(in trivia: Trivia, from start: AbsolutePosition) {
        var position = start
        for piece in trivia {
            switch piece {
            case .lineComment(let text), .docLineComment(let text):
                if let marker = TurnRulesLint.marker(in: text) {
                    let at = converter.location(for: position).line
                    // Two markers on a line are one finding.
                    facts.markers[at] = facts.markers[at] == nil ? marker : .two
                }
            default: break
            }
            position += piece.sourceLength
        }
    }

    /// The parser recovers from what it can't read; a member it puts into unexpected nodes or
    /// patches a token in loses its facts, so the first such line is a finding. The walk is source
    /// accurate and never visits a token the parser made up, so a file whose only defect is a
    /// missing token has no line here; the tree's own `hasError` reports it at line 1, in `facts(in:)`.
    private func noteParseError(_ node: some SyntaxProtocol) {
        let at = line(node)
        facts.parseErrorLine = min(facts.parseErrorLine ?? at, at)
    }

    override func visit(_ node: UnexpectedNodesSyntax) -> SyntaxVisitorContinueKind {
        noteParseError(node)
        return .visitChildren
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        markers(in: token.leadingTrivia, from: token.position)
        markers(in: token.trailingTrivia, from: token.endPositionBeforeTrailingTrivia)
        if identifier(token) == "assumeIsolated" { facts.assumeIsolatedLines.append(line(token)) }
        return .visitChildren
    }

    // MARK: machine-file: tasks, nonisolated(unsafe), @unchecked Sendable

    private func isTask(_ expression: ExprSyntax) -> Bool {
        expression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Task"
    }

    private func unwrapped(_ expression: ExprSyntax) -> ExprSyntax {
        var result = expression
        while let tuple = result.as(TupleExprSyntax.self), tuple.elements.count == 1,
              let item = tuple.elements.first, item.label == nil, item.trailingComma == nil {
            result = item.expression
        }
        return result
    }

    /// Match the receiver against the isolated parameter, not every method
    /// with the same spelling called by the boundary.
    private func crossesBoundary(_ node: FunctionCallExprSyntax) -> Bool {
        guard let member = unwrapped(node.calledExpression).as(MemberAccessExprSyntax.self),
              ["query", "send", "submit"].contains(member.declName.baseName.text),
              let base = member.base,
              let receiver = unwrapped(base).as(DeclReferenceExprSyntax.self)?.baseName.text else { return false }
        var parent = node.parent
        while let current = parent {
            parent = current.parent
            guard let closure = current.as(ClosureExprSyntax.self) else { continue }
            let name: String
            switch closure.signature?.parameterClause {
            case .simpleInput(let names):
                name = names.first?.name.text ?? "_"
            case .parameterClause(let clause):
                guard let first = clause.parameters.first else { continue }
                name = (first.secondName ?? first.firstName).text
            case nil:
                name = "$0"
            }
            guard name == receiver else { continue }
            // A trailing closure is a direct child. A parenthesized argument
            // sits under its labeled expression and the argument list.
            let owner = current.parent?.is(LabeledExprSyntax.self) == true
                ? current.parent?.parent?.parent : current.parent
            guard let call = owner?.as(FunctionCallExprSyntax.self),
                  let method = unwrapped(call.calledExpression).as(MemberAccessExprSyntax.self) else { return false }
            return method.declName.baseName.text == "assumeIsolated"
        }
        return false
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if isTask(node.calledExpression) { facts.taskLines.append(line(node.calledExpression)) }
        if crossesBoundary(node) { facts.rawCrossings.append(line(node)) }
        return .visitChildren
    }

    override func visit(_ node: GenericSpecializationExprSyntax) -> SyntaxVisitorContinueKind {
        if isTask(node.expression) { facts.taskLines.append(line(node.expression)) }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if let base = node.base, isTask(base), ["init", "detached"].contains(node.declName.baseName.text) {
            facts.taskLines.append(line(base))
        }
        return .visitChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "Task", node.genericArgumentClause != nil { facts.taskLines.append(line(node)) }
        return .visitChildren
    }

    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "nonisolated", node.detail?.detail.text == "unsafe" {
            facts.unsafeLines.append(line(node))
            if workerDepth > 0 { facts.workerUnsafeLines.append(line(node)) }
        }
        return .visitChildren
    }

    // MARK: flow-access: access types and their unavailable Sendable

    /// Whether `node` is inside a protocol's declaration (a requirement, not a witness).
    private func inProtocol(_ node: some SyntaxProtocol) -> Bool {
        var parent = node.parent
        while let current = parent {
            if current.is(ProtocolDeclSyntax.self) { return true }
            parent = current.parent
        }
        return false
    }

    private func noteAccess(_ name: String, at node: some SyntaxProtocol) {
        guard !name.isEmpty, name != "Never", name != "Swift.Never" else { return }
        facts.accessTypes.append((name, line(node)))
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        if ["FlowAccess", "Access"].contains(node.name.text), !inProtocol(node) {
            noteAccess(node.initializer.value.trimmedDescription, at: node)
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "withAccess", !inProtocol(node), let parameter = node.signature.parameterClause.parameters.first {
            // The body's parameter: the tokens after `borrowing`, up to the closing parenthesis.
            let tokens = parameter.type.tokens(viewMode: .sourceAccurate).map(\.text)
            if let start = tokens.firstIndex(of: "borrowing") {
                let rest = tokens[(start + 1)...].prefix { $0 != ")" && $0 != "," }
                noteAccess(rest.joined(), at: node)
            }
        }
        return .visitChildren
    }

    /// flow-access: an extension that marks its type not `Sendable`.
    private func noteUnavailableSendable(_ node: ExtensionDeclSyntax) {
        let unavailable = node.attributes.contains { element in
            guard let attribute = element.as(AttributeSyntax.self), attribute.attributeName.trimmedDescription == "available" else { return false }
            return attribute.arguments?.trimmedDescription.contains("unavailable") == true
        }
        let sendable = node.inheritanceClause?.inheritedTypes.contains { $0.type.trimmedDescription == "Sendable" } == true
        if unavailable, sendable { facts.unavailableSendable.insert(node.extendedType.trimmedDescription) }
    }

    // MARK: flow-act: a flow worker's body

    /// How many worker bodies enclose the node being visited, and, per closure entered, whether
    /// it opened one.
    private var workerDepth = 0
    private var workerClosures: [Bool] = []

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        let opens = isWorkerBody(node)
        workerClosures.append(opens)
        if opens { workerDepth += 1 }
        return .visitChildren
    }

    override func visitPost(_ node: ClosureExprSyntax) {
        if workerClosures.popLast() == true { workerDepth -= 1 }
    }

    /// A call to `act`, as a member (`worker.interimAct`) or by name.
    private func isActCall(_ call: FunctionCallExprSyntax?) -> Bool {
        guard let call else { return false }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text == "interimAct" }
        return call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "interimAct"
    }

    /// Whether `closure` is a worker's body: an act's closure, a `run:` argument, or the closure
    /// of a binding typed `FlowRun<…>`.
    private func isWorkerBody(_ closure: ClosureExprSyntax) -> Bool {
        let parent = closure.parent
        if let argument = parent?.as(LabeledExprSyntax.self) {
            if argument.label?.text == "run" { return true }
            return isActCall(argument.parent?.parent?.as(FunctionCallExprSyntax.self))
        }
        if let call = parent?.as(FunctionCallExprSyntax.self) { return isActCall(call) }
        if let element = parent?.as(MultipleTrailingClosureElementSyntax.self) {
            if element.label.text == "run" { return true }
            return isActCall(element.parent?.parent?.as(FunctionCallExprSyntax.self))
        }
        if let initializer = parent?.as(InitializerClauseSyntax.self),
           let annotation = initializer.parent?.as(PatternBindingSyntax.self)?.typeAnnotation {
            return annotation.type.tokens(viewMode: .sourceAccurate).contains { identifier($0) == "FlowRun" }
        }
        return false
    }

    override func visit(_ node: AttributedTypeSyntax) -> SyntaxVisitorContinueKind {
        // `inout Turn<…>` or `inout MailTurn<…>`, qualified or not: the code is a step's.
        let tokens = node.tokens(viewMode: .sourceAccurate).map(\.text)
        if let start = tokens.firstIndex(of: "inout") {
            for index in tokens.indices where index > start && index + 1 < tokens.count {
                if (tokens[index] == "Turn" || tokens[index] == "MailTurn"), tokens[index + 1] == "<" { facts.takesTurn = true }
            }
        }
        let unchecked = node.attributes.contains { element in
            element.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "unchecked"
        }
        if unchecked, node.baseType.tokens(viewMode: .sourceAccurate).contains(where: { identifier($0) == "Sendable" }) {
            facts.unsafeLines.append(line(node))
            if workerDepth > 0 { facts.workerUnsafeLines.append(line(node)) }
        }
        return .visitChildren
    }

    // MARK: table-key: the key of each GenerationTable a variable declaration builds

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            guard let key = builtTableKey(binding), !isGenericParameter(key, around: node) else { continue }
            facts.tableKeys.append((key, line(node.bindingSpecifier), extendedType(around: node)))
        }
        return .visitChildren
    }

    /// The key `K` when `binding` builds a table: storage (no getter) of type
    /// `GenerationTable<K>`, annotated with no initial value (built in an init) or with one that
    /// constructs it (`GenerationTable<K>(…)`, `.init(…)`, `GenerationTable<K>.init(…)`), or not
    /// annotated and initialized by a construction. A copy (`= table`), a getter, a type that only
    /// contains a table (an optional, a collection, a closure) builds none.
    private func builtTableKey(_ binding: PatternBindingSyntax) -> String? {
        if let accessors = binding.accessorBlock {
            // Observers keep the storage; a getter or a body has none.
            guard case .accessors(let list) = accessors.accessors,
                  list.allSatisfy({ ["willSet", "didSet"].contains($0.accessorSpecifier.text) })
            else { return nil }
        }
        let constructed = binding.initializer.map { constructedKey($0.value) }
        if let type = binding.typeAnnotation?.type {
            guard let key = tableKey(ofType: type) else { return nil }
            switch constructed {
            case nil: return key
            case .some(.some(let built)): return built == key || built.isEmpty ? key : nil
            case .some(.none): return nil
            }
        }
        if case .some(.some(let built)) = constructed, !built.isEmpty { return built }
        return nil
    }

    /// `K` when `type` is `GenerationTable<K>` (qualified or not).
    private func tableKey(ofType type: TypeSyntax) -> String? {
        let name: String
        let arguments: GenericArgumentClauseSyntax?
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            (name, arguments) = (identifier.name.text, identifier.genericArgumentClause)
        } else if let member = type.as(MemberTypeSyntax.self) {
            (name, arguments) = (member.name.text, member.genericArgumentClause)
        } else {
            return nil
        }
        guard name == "GenerationTable", let arguments, arguments.arguments.count == 1,
              let argument = arguments.arguments.first else { return nil }
        return argument.argument.trimmedDescription
    }

    /// A construction's key: `K` for `GenerationTable<K>(…)` or `GenerationTable<K>.init(…)`,
    /// "" for `.init(…)` (the annotation names the key), nil for any other value.
    private func constructedKey(_ value: ExprSyntax) -> String? {
        guard let call = value.as(FunctionCallExprSyntax.self) else { return nil }
        var called = call.calledExpression
        if let member = called.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init" {
            guard let base = member.base else { return "" }
            called = base
        }
        guard let specialized = called.as(GenericSpecializationExprSyntax.self),
              specialized.expression.as(DeclReferenceExprSyntax.self)?.baseName.text == "GenerationTable",
              specialized.genericArgumentClause.arguments.count == 1,
              let argument = specialized.genericArgumentClause.arguments.first
        else { return nil }
        return argument.argument.trimmedDescription
    }

    /// The bare name of the type an extension around `node` extends, or nil.
    private func extendedType(around node: some SyntaxProtocol) -> String? {
        var parent = node.parent
        while let current = parent {
            if let extensionDecl = current.as(ExtensionDeclSyntax.self) {
                return TurnRulesLint.lastComponent(typeName(extensionDecl.extendedType.trimmedDescription))
            }
            parent = current.parent
        }
        return nil
    }

    /// Records a type's generic parameters, or a protocol's associated types, for the
    /// extensions of `table-key`.
    private func noteTypeParameters(_ name: String, _ node: some SyntaxProtocol) {
        guard let parameters = genericParameters(of: Syntax(node)), !parameters.isEmpty else { return }
        facts.typeParameters[name, default: []].formUnion(parameters)
    }

    /// Whether `key` names a generic parameter of a declaration around `node`.
    private func isGenericParameter(_ key: String, around node: some SyntaxProtocol) -> Bool {
        var parent = node.parent
        while let current = parent {
            if let generic = genericParameters(of: current), generic.contains(key) { return true }
            parent = current.parent
        }
        return false
    }

    /// The names of a declaration's generic parameters, or nil for a node that has none.
    private func genericParameters(of node: Syntax) -> Set<String>? {
        let clause: GenericParameterClauseSyntax?
        if let decl = node.as(StructDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(ClassDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(EnumDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(ActorDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(FunctionDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(InitializerDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(SubscriptDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(TypeAliasDeclSyntax.self) { clause = decl.genericParameterClause }
        else if let decl = node.as(ProtocolDeclSyntax.self) {
            return Set(decl.memberBlock.members.compactMap { $0.decl.as(AssociatedTypeDeclSyntax.self)?.name.text })
        }
        else { return nil }
        guard let clause else { return nil }
        return Set(clause.parameters.map(\.name.text))
    }

    // MARK: Types: conformances, and the actors and extensions the core and mailbox rules read

    private func names(_ clause: InheritanceClauseSyntax?, _ name: String) -> Bool {
        clause?.inheritedTypes.contains { $0.type.tokens(viewMode: .sourceAccurate).contains { identifier($0) == name } } ?? false
    }

    /// A type's name as a line reader sees it: letters, digits, `_` and `.`, up to the first
    /// other character.
    private func typeName(_ text: String) -> String {
        String(unescaped(text).prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
    }

    /// The extended type's dotted name from its tokens, so white space or a comment around a `.`
    /// (`Box . A`, `Box /* c */ .A`) doesn't cut it to `Box`. The line reader can't, a listed limit.
    private func qualifiedName(_ type: TypeSyntax) -> String {
        var parts: [String] = []
        for token in type.tokens(viewMode: .sourceAccurate) {
            if let name = identifier(token) { parts.append(name) } else if token.tokenKind == .period { continue } else { break }
        }
        return parts.joined(separator: ".")
    }

    /// A name without the backticks of an escaped identifier: `unownedExecutor` is the same name.
    private func unescaped(_ text: String) -> String {
        text.filter { $0 != "`" }
    }

    private func record(_ rawName: String, _ kind: TurnRulesLint.TypeKind, _ clause: InheritanceClauseSyntax?, at token: TokenSyntax) {
        let name = unescaped(rawName)
        let inherited = Set((clause?.inheritedTypes ?? []).flatMap { $0.type.tokens(viewMode: .sourceAccurate).compactMap { identifier($0) } })
        facts.types.append(.init(
            name: name, kind: kind, turnActor: names(clause, "TurnActor"), turnMachine: names(clause, "TurnMachine"),
            inherits: inherited, line: line(token)
        ))
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        noteTypeParameters(node.name.text, node)
        record(node.name.text, .other, node.inheritanceClause, at: node.name)
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        noteTypeParameters(node.name.text, node)
        record(node.name.text, .other, node.inheritanceClause, at: node.name)
        if TurnRulesLint.uncheckedClasses[node.name.text] != nil { checkUncheckedState(node) }
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        noteTypeParameters(node.name.text, node)
        record(node.name.text, .other, node.inheritanceClause, at: node.name)
        return .visitChildren
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        noteTypeParameters(node.name.text, node)
        record(node.name.text, .protocolType, node.inheritanceClause, at: node.name)
        return .visitChildren
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        noteTypeParameters(node.name.text, node)
        record(node.name.text, .actor, node.inheritanceClause, at: node.name)
        candidate(name: node.name.text, isExtension: false, keyword: node.actorKeyword, members: node.memberBlock)
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let name = qualifiedName(node.extendedType)
        record(name, .extensionOf, node.inheritanceClause, at: node.extensionKeyword)
        candidate(name: name, isExtension: true, keyword: node.extensionKeyword, members: node.memberBlock)
        noteUnavailableSendable(node)
        return .visitChildren
    }

    /// The variable declarations among `members`, `#if` clauses opened.
    private func variables(_ members: MemberBlockItemListSyntax) -> [VariableDeclSyntax] {
        var found: [VariableDeclSyntax] = []
        for member in members {
            if let variable = member.decl.as(VariableDeclSyntax.self) {
                found.append(variable)
            } else if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                for clause in conditional.clauses {
                    if case .decls(let inner)? = clause.elements { found += variables(inner) }
                }
            }
        }
        return found
    }

    private func candidate(name rawName: String, isExtension: Bool, keyword: TokenSyntax, members: MemberBlockSyntax) {
        let name = unescaped(rawName)
        // A `let domain` under `#if` holds in one configuration only: the binding must be unconditional.
        let unconditional = Set(members.members.compactMap { $0.decl.as(VariableDeclSyntax.self)?.id })
        var hasLetCore = false
        var varCore: [Int] = []
        var mailbox: [TurnRulesLint.Located] = []
        var hasLetDomain = false
        var otherDomain: [Int] = []
        var executorLines: [Int] = []
        for variable in variables(members.members) {
            let isLet = variable.bindingSpecifier.tokenKind == .keyword(.let)
            let isStatic = variable.modifiers.contains { $0.name.text == "static" || $0.name.text == "class" }
            let nonisolated = variable.modifiers.contains { $0.name.text == "nonisolated" && $0.detail == nil }
            for binding in variable.bindings {
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                let at = line(pattern)
                switch unescaped(pattern.identifier.text) {
                case "core":
                    if isLet { hasLetCore = true } else { varCore.append(at) }
                case "domain" where !isStatic:
                    // A stored let has no accessor block; a let with a getter does not exist.
                    if isLet, binding.accessorBlock == nil {
                        if unconditional.contains(variable.id) { hasLetDomain = true }
                    } else { otherDomain.append(at) }
                case "unownedExecutor" where !isStatic:
                    executorLines.append(at)
                case "mailbox":
                    if !isLet {
                        mailbox.append(.init(line: at, message: "[let-mailbox] a TurnActor's mailbox is a stored nonisolated let, not a var"))
                    } else if !nonisolated || binding.initializer != nil {
                        mailbox.append(.init(line: at, message: "[let-mailbox] a TurnActor's mailbox is a nonisolated let, with no initial value"))
                    }
                default: break
                }
            }
        }
        let assignments = MailboxAssignments(viewMode: .sourceAccurate)
        assignments.walk(members)
        for assignment in assignments.found {
            mailbox.append(.init(line: line(assignment), message: "[let-mailbox] a TurnActor's mailbox is assigned from core.mailbox only"))
        }
        facts.candidates.append(.init(
            name: name, isExtension: isExtension, line: line(keyword),
            hasLetCore: hasLetCore, varCoreLines: varCore, mailbox: mailbox,
            hasLetDomain: hasLetDomain, otherDomainLines: otherDomain, executorLines: executorLines
        ))
    }

    // MARK: unchecked-state

    private static let guardCondition = "!DEBUG&&!TURNS_EXCLUSIVITY_CHECKED"

    private func isUnchecked(_ attribute: AttributeSyntax) -> Bool {
        attribute.attributeName.trimmedDescription == "exclusivity"
            && attribute.arguments?.trimmedDescription == "unchecked"
    }

    /// Whether `conditional` is exactly `#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED`,
    /// `@exclusivity(unchecked)`, `#endif`, with no else.
    private func isExclusivityGuardShape(_ conditional: IfConfigDeclSyntax) -> Bool {
        guard conditional.clauses.count == 1, let clause = conditional.clauses.first,
              clause.poundKeyword.tokenKind == .poundIf,
              clause.condition?.trimmedDescription.filter({ !$0.isWhitespace }) == Self.guardCondition,
              case .attributes(let attributes)? = clause.elements, attributes.count == 1,
              let attribute = attributes.first?.as(AttributeSyntax.self), isUnchecked(attribute)
        else { return false }
        return true
    }

    /// The guard of `variable`: that shape, with the var's own keyword on the line right after
    /// `#endif`. A blank line, a comment, an attribute line or a modifier line between breaks it,
    /// as in the script (it reads `#if`, the attribute and `#endif` as the three lines above the
    /// var). The looser reading, that any `#if` attribute list of the declaration counts, would be
    /// semantically right but isn't the rule.
    private func isExclusivityGuard(_ conditional: IfConfigDeclSyntax, for variable: VariableDeclSyntax) -> Bool {
        guard isExclusivityGuardShape(conditional),
              line(variable.bindingSpecifier) == conditional.poundEndif.endLocation(converter: converter, afterTrailingTrivia: false).line + 1
        else { return false }
        var trivia = Array(conditional.poundEndif.trailingTrivia)
        if let next = conditional.poundEndif.nextToken(viewMode: .sourceAccurate) { trivia += Array(next.leadingTrivia) }
        return !trivia.contains { $0.isComment }
    }

    /// Whether another token shares a line with the attribute.
    private func sharesLine(_ attribute: AttributeSyntax) -> Bool {
        let first = line(attribute)
        let last = attribute.endLocation(converter: converter, afterTrailingTrivia: false).line
        if let before = attribute.firstToken(viewMode: .sourceAccurate)?.previousToken(viewMode: .sourceAccurate),
           before.endLocation(converter: converter, afterTrailingTrivia: false).line == first { return true }
        if let after = attribute.lastToken(viewMode: .sourceAccurate)?.nextToken(viewMode: .sourceAccurate),
           after.startLocation(converter: converter).line == last { return true }
        return false
    }

    private func checkUncheckedState(_ node: ClassDeclSyntax) {
        var findings: [TurnRulesLint.Located] = []
        var stored = 0

        // Every @exclusivity(unchecked) in the class: on a line of its own, under the guard.
        let attributes = UncheckedAttributes(viewMode: .sourceAccurate)
        attributes.walk(node.memberBlock)
        var misplaced: Set<Int> = []
        for attribute in attributes.found where isUnchecked(attribute) {
            if sharesLine(attribute) {
                findings.append(.init(line: line(attribute), message: TurnRulesLint.uncheckedInline))
                misplaced.insert(line(attribute))
            } else if let conditional = attribute.parent?.parent?.parent?.parent?.as(IfConfigDeclSyntax.self),
                      isExclusivityGuardShape(conditional) {
                continue
            } else {
                findings.append(.init(line: line(attribute), message: TurnRulesLint.uncheckedOutside))
            }
        }

        for variable in variables(node.memberBlock.members) where variable.bindingSpecifier.tokenKind == .keyword(.var) {
            // The guard is in the declaration's attribute list; an inline attribute is reported above.
            var guarded = false
            var inline = false
            for element in variable.attributes {
                if let conditional = element.as(IfConfigDeclSyntax.self), isExclusivityGuard(conditional, for: variable) { guarded = true }
                if let attribute = element.as(AttributeSyntax.self), isUnchecked(attribute), misplaced.contains(line(attribute)) { inline = true }
            }
            for binding in variable.bindings where isStored(binding) {
                stored += 1
                if !guarded && !inline && !isDebugOnly(variable) {
                    findings.append(.init(line: line(variable.bindingSpecifier), message: TurnRulesLint.uncheckedMissing(node.name.text)))
                }
            }
        }
        facts.checkedClasses.append((node.name.text, findings, stored))
    }

    /// Whether `variable` is the first member of an `#if DEBUG` clause: it exists in debug builds
    /// only, which keep the checks. Its doc comment is trivia, and the script reads comment and
    /// blank lines before it the same way.
    private func isDebugOnly(_ variable: VariableDeclSyntax) -> Bool {
        guard let item = variable.parent?.as(MemberBlockItemSyntax.self),
              let list = item.parent?.as(MemberBlockItemListSyntax.self),
              let clause = list.parent?.as(IfConfigClauseSyntax.self),
              clause.poundKeyword.tokenKind == .poundIf,
              clause.condition?.trimmedDescription == "DEBUG"
        else { return false }
        return list.first?.id == item.id
    }

    /// A binding with an initial value, with observers, or with neither a value nor a getter.
    private func isStored(_ binding: PatternBindingSyntax) -> Bool {
        if binding.initializer != nil { return true }
        guard let block = binding.accessorBlock else { return true }
        guard case .accessors(let accessors) = block.accessors else { return false }
        return accessors.contains { [.keyword(.didSet), .keyword(.willSet)].contains($0.accessorSpecifier.tokenKind) }
    }
}

/// Assignments to `mailbox` or `self.mailbox` whose value isn't `core.mailbox` or
/// `self.core.mailbox`, anywhere in a body.
private final class MailboxAssignments: SyntaxVisitor {
    var found: [SequenceExprSyntax] = []

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        guard elements.count >= 3, elements[1].is(AssignmentExprSyntax.self) else { return .visitChildren }
        let target = elements[0]
        let isMailbox = target.as(DeclReferenceExprSyntax.self)?.baseName.text == "mailbox"
            || (target.as(MemberAccessExprSyntax.self).map {
                $0.declName.baseName.text == "mailbox" && $0.base?.trimmedDescription == "self"
            } ?? false)
        guard isMailbox else { return .visitChildren }
        let value = elements.dropFirst(2).map(\.trimmedDescription).joined().filter { !$0.isWhitespace }
        if elements.count != 3 || !["core.mailbox", "self.core.mailbox"].contains(value) { found.append(node) }
        return .visitChildren
    }
}

private final class UncheckedAttributes: SyntaxVisitor {
    var found: [AttributeSyntax] = []

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        found.append(node)
        return .visitChildren
    }
}

extension TriviaPiece {
    fileprivate var isComment: Bool {
        switch self {
        case .lineComment, .blockComment, .docLineComment, .docBlockComment: return true
        default: return false
        }
    }
}

// MARK: - The repository, and the tests

/// The repository's root, from this file's path.
private let turnRulesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The facts of every file in `paths` under `root`, read and parsed in parallel.
private func factsOf(_ paths: [String], under root: URL) async throws -> [String: TurnRulesLint.Facts] {
    try await withThrowingTaskGroup(of: (String, TurnRulesLint.Facts).self) { group in
        for path in paths {
            group.addTask {
                let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
                return (path, TurnRulesLint.facts(in: text))
            }
        }
        return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}

/// The rows of a `NAME='…'` list in scripts/lint-turns.sh, and what is wrong with the list. A
/// row splits on any white space, as the script's awk splits it: `path count reason`, with a
/// count that is a number. A row that doesn't parse or repeats a path is a problem, never dropped.
func scriptRows(_ name: String, in script: String) -> (rows: [TurnRulesLint.Listed], problems: [String]) {
    guard let start = script.range(of: "\n\(name)='\n"), let end = script.range(of: "\n'\n", range: start.upperBound..<script.endIndex) else {
        return ([], ["\(name): not found in the script"])
    }
    var rows: [TurnRulesLint.Listed] = []
    var problems: [String] = []
    for line in script[start.upperBound..<end.lowerBound].split(separator: "\n") {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if fields.isEmpty { continue }
        guard fields.count >= 2, let count = Int(fields[1]), count >= 0 else {
            problems.append("\(name): row '\(line)' is not `path count reason`")
            continue
        }
        if rows.contains(where: { $0.path == fields[0] }) {
            problems.append("\(name): \(fields[0]) is listed twice")
            continue
        }
        rows.append(TurnRulesLint.Listed(path: fields[0], count: count, reason: fields.dropFirst(2).joined(separator: " ")))
    }
    return (rows, problems)
}

@Suite("Turn rules (lint on SwiftSyntax)")
struct TurnRulesLintTests {
    @Test("S1 direct sibling entries must use checked wrappers even in listed boundaries")
    func rawCrossing() {
        let path = "Sources/Probe.swift"
        let boundary = TurnRulesLint.Listed(path: path, count: 1, reason: "test peer")
        let cases: [(String, Bool)] = [
            ("{ sibling in sibling.query(value) }", true),
            ("{ sibling in (sibling.query)(value) }", true),
            ("{ sibling in (((sibling).submit))(value) }", true),
            ("{ ($0.send)(value) }", true),
            ("({ (peer: isolated Peer) in (peer.send)(value) })", true),
            ("{ sibling in logger.send(value) }", false),
            ("{ sibling in sibling.logger.send(value) }", false),
            ("{ sibling in sibling.checkedQuery(value, in: domain) }", false),
            ("{ $0.receiveAndQuery(value, in: domain) }", false),
            ("{ $0.coreSend(label, value) }", false),
        ]
        for (body, blocked) in cases {
            let source = "peer.assumeIsolated \(body)"
            let messages = TurnRulesLint.report([path: TurnRulesLint.facts(in: source)],
                                               allowMarkers: [], isolatedBoundaries: [boundary])
            #expect(!messages.contains { $0.contains("[isolated]") }, "boundary not counted: \(source)")
            let rejected = messages.contains { $0.contains("[raw-crossing]") }
            #expect(rejected == blocked, "\(source): \(messages)")
        }
    }

    @Test("The repository: no finding under Sources, Tests, Examples and Benchmarks")
    func repository() async throws {
        // The trees scripts/lint-turns.sh and check-turns-generic-machines.py read too.
        let files = try swiftFiles(under: turnRulesRoot, in: ["Sources", "Tests", "Examples", "Benchmarks"])
        // A path change that finds nothing would pass vacuously; these must be read.
        #expect(files.count > 300, "found \(files.count) Swift files under \(turnRulesRoot.path)")
        // The adopter probe's machines pin the Benchmarks/ scope.
        for needed in Array(TurnRulesLint.uncheckedClasses.values) + ["Benchmarks/TurnsAdopterProbe/Sources/ProbeLib/ProbeMachine.swift"] + TurnRulesLint.allowMarkers.map(\.path) + TurnRulesLint.isolatedBoundaries.map(\.path) {
            try #require(files.contains(needed), "\(needed) not found under \(turnRulesRoot.path)")
        }
        let report = TurnRulesLint.report(try await factsOf(files, under: turnRulesRoot))
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("The lists here and the script's copy for its pre-filter are the same")
    func scriptListsMatch() throws {
        let script = try String(contentsOf: turnRulesRoot.appendingPathComponent("scripts/lint-turns.sh"), encoding: .utf8)
        for (name, list) in [("ALLOW_MARKERS", TurnRulesLint.allowMarkers), ("ISOLATED_BOUNDARIES", TurnRulesLint.isolatedBoundaries)] {
            let copy = scriptRows(name, in: script)
            #expect(copy.problems.isEmpty, "\(copy.problems.joined(separator: "\n"))")
            #expect(!copy.rows.isEmpty, "\(name) not found in scripts/lint-turns.sh")
            let here = Dictionary(list.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
            let there = Dictionary(copy.rows.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
            #expect(there == here, "\(name) differs from the script's copy")
        }
    }

    @Test("A script row splits on any white space, and a malformed, repeated or missing one fails")
    func scriptRowParsing() {
        func rows(_ body: String) -> (rows: [TurnRulesLint.Listed], problems: [String]) {
            scriptRows("LIST", in: "x\nLIST='\n\(body)\n'\n")
        }
        let tabbed = rows("a.swift 2 a reason\nb.swift\t3\tanother reason\n  c.swift  \t 4")
        #expect(tabbed.rows.map(\.path) == ["a.swift", "b.swift", "c.swift"])
        #expect(tabbed.rows.map(\.count) == [2, 3, 4])
        #expect(tabbed.problems.isEmpty)
        #expect(rows("a.swift three a reason").problems == ["LIST: row 'a.swift three a reason' is not `path count reason`"])
        #expect(rows("a.swift").problems == ["LIST: row 'a.swift' is not `path count reason`"])
        #expect(rows("a.swift 1 one\na.swift 2 two").problems == ["LIST: a.swift is listed twice"])
        #expect(scriptRows("MISSING", in: "x\nLIST='\na.swift 1 r\n'\n").problems == ["MISSING: not found in the script"])
    }
}
