// Tests/SwiftStateTurnsMacrosTests/TurnRulesLintFixtureTests.swift
//
// The fixtures of scripts/lint-turns.sh's `--self-test` for let-core, let-mailbox, machine-file,
// isolated, unchecked-state and table-key, on the SwiftSyntax reader of TurnRulesLintTests.swift; and the
// cases a line reader gets wrong (#777): an unclosed block comment holding triple quotes, nested
// block comments, code after a closing triple quote on its line, a raw string `#"\"#`, and code
// inside an interpolation. The facade fixtures stay with the script's `facade` rule.

import Foundation
import Testing

private let marker = TurnRulesLint.markerStart

/// A TurnCore whose every stored var is guarded.
private let goodTurnCore = """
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

"""

private let domainPath = "Sources/SwiftStateTurns/TurnDomain.swift"
private let goodDomain = """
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
"""

private func guardedFiles(_ core: String = goodTurnCore) -> [String: String] {
    [domainPath: goodDomain, "Sources/SwiftStateTurns/TurnCore.swift": core]
}

private let goodSource = """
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

"""

private let goodConformance = """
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

"""

private let coreSource = """
extension Int: PlainData {}
public final class WithdrawToken: @unchecked Sendable {}
public protocol TurnActor: Actor { var core: TurnCore<M> { get } }
public protocol TurnMachine: Sendable {}

"""

private let badSource = """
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
let x = 0 // \(marker)isolated: a marker outside Tests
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
\tvar core = makeCore()
}

"""

private let badMachine = """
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

"""

private let badTurnCore = """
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

"""

/// The file a boundary row lists: as many `assumeIsolated` calls as its count.
private func boundaryFile(_ count: Int) -> String {
    String(repeating: "x.assumeIsolated { _ in }\n", count: count)
}

@Suite("Turn rules (the script's self-test fixtures)")
struct TurnRulesFixtureTests {
    /// The passing fixture: every listed boundary file with its count, every listed marker file
    /// with its count, and the shapes the rules allow.
    private func passing() throws -> [String: String] {
        var files: [String: String] = [:]
        let boundaries = TurnRulesLint.isolatedBoundaries
        for row in boundaries { files[row.path] = boundaryFile(row.count) }
        files[domainPath] = goodDomain
        files["Sources/SwiftStateTurns/TurnCore.swift"] = goodTurnCore
        files["Sources/App/Good.swift"] = goodSource
        // The rule's stated limit, not wanted behaviour: a file that only declares a machine's
        // stored data (no conformance clause, no turn) isn't read as a machine's file, so the
        // task and the shared class in it go unreported.
        files["Sources/App/Declared.swift"] = """
        @PlainData
        @TurnMachine
        struct Declared { var n: Int }
        final class Sentinel: @unchecked Sendable {}
        func worker() { Task { } }
        func reads(_ turn: Turn<Declared>, _ value: inout Int) {}

        """
        files["Sources/App/SplitConformance.swift"] = goodConformance
        files["Sources/SwiftStateTurns/Core.swift"] = coreSource
        // The first marked file carries the shapes the markers allow; every other listed file
        // carries exactly its listed count.
        let first = try #require(TurnRulesLint.allowMarkers.first)
        try #require(first.count >= 4, "the first listed marker file carries the four shapes below")
        var lines = [
            "actor Replacing: TurnActor {",
            "    var core = makeCore() // \(marker)let-core: shows a replaced core is ignored",
            "    func reenter() { self.assumeIsolated { _ in } } // \(marker)isolated: shows the reentry stop",
            "    let unused = 0",
            "}",
            "final class ClassMachine: TurnMachine, PlainData {} // \(marker)plain-data: the class-machine stop",
            "extension ClassMachine { static func _plainDataCheck() {} } // \(marker)plain-data: its requirement",
        ]
        for _ in 0..<(first.count - 4) { lines.append("let a = 0 // \(marker)isolated: fills the listed marker count") }
        files[first.path] = lines.joined(separator: "\n") + "\n"
        for row in TurnRulesLint.allowMarkers.dropFirst() {
            files[row.path] = String(repeating: "let a = 0 // \(marker)plain-data: fills the listed marker count\n", count: row.count)
        }
        return files
    }

    @Test("The passing fixture has no finding")
    func passingFixture() throws {
        let report = TurnRulesLint.check(try passing())
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("The failing fixture has one finding per case, and no other")
    func failingFixture() throws {
        var files = try passing()
        files["Sources/App/Bad.swift"] = badSource
        files["Sources/App/BadConformance.swift"] = "extension Elsewhere: TurnActor {}\n"
        files["Sources/App/BadMachine.swift"] = badMachine
        // A machine declared with the attribute alone: its file is a machine's by its step.
        files["Sources/App/AttributeMachine.swift"] = """
        @PlainData
        @TurnMachine
        struct Attributed {
            mutating func handle(_ input: Int, _ turn: inout Turn<Attributed>) { Task { } }
        }

        """
        // A machine's steps in another file than its declaration (the keeper's shape): a mail step.
        files["Sources/App/StepFile.swift"] = """
        extension Declared {
            mutating func handleMail(_ mail: Int, _ turn: inout MailTurn<Declared>) {}
        }
        final class Shared: @unchecked Sendable {}

        """
        // The qualified turn type alone in its file, so it is what makes the file a machine's.
        files["Sources/App/QualifiedStep.swift"] = """
        extension Declared {
            mutating func handle(_ input: Int, _ turn: inout SwiftStateTurns.Turn<Declared>) {}
        }
        final class Shared: @unchecked Sendable {}

        """
        // A machine in a package under Benchmarks/ (the adopter probe's shape).
        files["Benchmarks/Probe/Sources/Lib/ProbeSteps.swift"] = """
        struct Probe: TurnMachine {}
        final class Gate: @unchecked Sendable {}

        """
        // The turn parameter on a line of its own (the keeper's long signatures).
        files["Sources/App/SplitSignature.swift"] = """
        extension Declared {
            mutating func step(
                _ input: Int,
                _ turn: inout Turn<Declared>
            ) {}
        }
        func later() { Task { } }

        """
        // A turn in a closure type.
        files["Sources/App/TurnClosure.swift"] = """
        typealias MailStep = (inout MailTurn<Declared>) -> Void
        final class Kept: @unchecked Sendable {}

        """
        files["Sources/App/BadFacade.swift"] = "actor LandKeeper {\n    package func crossed() {\n        transport.assumeIsolated { _ in }\n    }\n    public func bareSelf() { assumeIsolated { _ in } }\n}\n"
        files["Tests/Marked.swift"] = """
        let y = 0 // \(marker)isolated:
        let z = 0 // \(marker)isolated: unlisted file, but a reason
        let w = 0 // \(marker)isolated: the first reason \(TurnRulesLint.markerBare) a hidden second

        """
        files["Sources/App/Calls.swift"] = "y.assumeIsolated { _ in }\n"
        files["Sources/SwiftStateTurns/TurnCore.swift"] = badTurnCore
        let wants = [
            "Sources/App/Bad.swift:3: [let-core] a TurnActor declares",
            "Sources/App/Bad.swift:4: [let-core] a TurnActor's core is a stored let",
            "Sources/App/Bad.swift:15: [let-core] a TurnActor declares",
            "Sources/App/Bad.swift:18: [let-core] a TurnActor declares",
            "Sources/App/Bad.swift:19: [let-core] a TurnActor's core is a stored let",
            "Sources/App/Bad.swift:21: [allow] lint-allow markers are accepted only under Tests/",
            "Sources/App/Bad.swift:33: [let-core] a TurnActor declares",
            "Sources/App/Bad.swift:37: [let-core] a TurnActor's core is a stored let",
            "Sources/App/Bad.swift:41: [let-mailbox] a TurnActor's mailbox is a stored nonisolated let, not a var",
            "Sources/App/Bad.swift:45: [let-mailbox] a TurnActor's mailbox is a nonisolated let",
            "Sources/App/Bad.swift:47: [let-mailbox] a TurnActor's mailbox is assigned from core.mailbox only",
            "Sources/App/Bad.swift:52: [let-mailbox] a TurnActor's mailbox is a nonisolated let",
            "Sources/App/Bad.swift:57: [let-core] a TurnActor declares",
            "Sources/App/Bad.swift:58: [let-core] a TurnActor's core is a stored let",
            "Sources/App/BadMachine.swift:2: [machine-file]",
            "Sources/App/BadMachine.swift:4: [machine-file]",
            "Sources/App/BadMachine.swift:5: [machine-file]",
            "Sources/App/BadMachine.swift:6: [machine-file]",
            "Sources/App/BadMachine.swift:7: [machine-file]",
            "Sources/App/BadMachine.swift:9: [machine-file]",
            "Sources/App/BadMachine.swift:12: [machine-file]",
            "Sources/App/AttributeMachine.swift:4: [machine-file]",
            "Sources/App/StepFile.swift:4: [machine-file]",
            "Sources/App/QualifiedStep.swift:4: [machine-file]",
            "Benchmarks/Probe/Sources/Lib/ProbeSteps.swift:2: [machine-file]",
            "Sources/App/SplitSignature.swift:7: [machine-file]",
            "Sources/App/TurnClosure.swift:2: [machine-file]",
            "Tests/Marked.swift:1: [allow] a lint-allow marker names a rule",
            "Tests/Marked.swift:3: [allow] one lint-allow marker per line",
            "Tests/Marked.swift: [allow] 1 marker(s), 0 listed",
            "Sources/App/Calls.swift: [isolated]",
            "Sources/App/BadFacade.swift: [isolated]",
        ] + [
            (2, "a stored var"), (3, "@exclusivity(unchecked) outside"), (4, "a stored var"), (9, "a stored var"),
            (15, "@exclusivity(unchecked) outside"), (17, "a stored var"),
            (18, "@exclusivity(unchecked) on a line of its own only"), (19, "a stored var"), (20, "a stored var"),
            (21, "a stored var"), (22, "a stored var"), (25, "a stored var"), (26, "a stored var"),
            (34, "a stored var"), (35, "a stored var"), (39, "a stored var"), (44, "a stored var"),
            (52, "a stored var"), (56, "a stored var"), (61, "a stored var"),
        ].map { "Sources/SwiftStateTurns/TurnCore.swift:\($0.0): [unchecked-state] \($0.1)" }
        let report = TurnRulesLint.check(files)
        for want in wants {
            #expect(report.contains { $0.hasPrefix(want) }, "missing '\(want)' in:\n\(report.joined(separator: "\n"))")
        }
        #expect(report.count == wants.count, "expected \(wants.count) findings, got:\n\(report.joined(separator: "\n"))")
    }

    @Test("A listed count that went down must be lowered")
    func loweredCount() throws {
        var files = try passing()
        let first = try #require(TurnRulesLint.isolatedBoundaries.first)
        files[first.path] = boundaryFile(first.count - 1)
        #expect(TurnRulesLint.check(files) == [
            "\(first.path): [isolated] \(first.count - 1) assumeIsolated call(s), listed \(first.count): lower the list in TurnRulesLintTests.swift",
        ])
        let marked = try #require(TurnRulesLint.allowMarkers.dropFirst().first)
        var markerFiles = try passing()
        markerFiles[marked.path] = String(repeating: "let a = 0 // \(marker)plain-data: fills the listed marker count\n", count: marked.count - 1)
        #expect(TurnRulesLint.check(markerFiles) == [
            "\(marked.path): [allow] \(marked.count - 1) marker(s), listed \(marked.count): lower ALLOW_MARKERS",
        ])
    }

    @Test("Both domain classes require guarded state and must exist at the listed path")
    func domainGuards() throws {
        var files = try passing()
        files[domainPath] = goodDomain.replacingOccurrences(of: "    @exclusivity(unchecked)\n    #endif\n    var scheduled",
                                                         with: "    #endif\n    var scheduled")
        #expect(TurnRulesLint.check(files) == ["\(domainPath):4: \(TurnRulesLint.uncheckedMissing("DomainDelivery"))"])
        files[domainPath] = goodDomain.replacingOccurrences(of: "DomainBinding", with: "Renamed")
        #expect(TurnRulesLint.check(files) == ["\(domainPath): [unchecked-state] DomainBinding not found"])
        files[domainPath] = goodDomain.replacingOccurrences(of: "var previous: ObjectIdentifier?",
                                                         with: "var previous: ObjectIdentifier?\n    var added = 0")
        #expect(TurnRulesLint.check(files) == ["\(domainPath):15: \(TurnRulesLint.uncheckedMissing("DomainBinding"))"])
    }

    @Test("TurnCore.swift missing, or without a stored var: the rule says so")
    func uncheckedStateNeedsTarget() throws {
        var files = try passing()
        files["Sources/SwiftStateTurns/TurnCore.swift"] = nil
        #expect(TurnRulesLint.check(files) == ["Sources/SwiftStateTurns/TurnCore.swift: [unchecked-state] not found: the rule checks TurnCore's stored vars there"])
        files["Sources/SwiftStateTurns/TurnCore.swift"] = "public final class TurnCore<M> { let a = 0 }\n"
        #expect(TurnRulesLint.check(files) == ["Sources/SwiftStateTurns/TurnCore.swift: [unchecked-state] no stored var of TurnCore found: the rule matches nothing"])
    }
}

// MARK: - What a line reader gets wrong

/// How code is hidden from, or shown to, a reader that works on lines.
private enum Bypass: String, CaseIterable, CustomTestStringConvertible {
    case unclosedBlockComment = "an unclosed block comment holding triple quotes"
    case nestedBlockComments = "nested block comments"
    case afterClosingTripleQuote = "code after a closing triple quote on its line"
    case rawString = "a raw string #\"\\\"#"
    case interpolation = "code inside an interpolation"

    var testDescription: String { rawValue }

    /// `violation` hidden by this bypass (on the last line), or in an interpolation.
    func source(_ violation: String, interpolated: String) -> String {
        switch self {
        case .unclosedBlockComment: return "/* start\n\"\"\"\n*/ \(violation)"
        case .nestedBlockComments: return "/* outer /* inner */ \"\"\" still a comment */\n\(violation)"
        case .afterClosingTripleQuote: return "let s = \"\"\"\n    text\n    \"\"\"; \(violation)"
        case .rawString: return "let r = #\"\\\"#; \(violation)"
        case .interpolation: return "let i = \"\\(\(interpolated))\""
        }
    }

    /// The 1-based line the violation is on.
    func line(of source: String) -> Int { source.split(separator: "\n", omittingEmptySubsequences: false).count }
}

/// Sources that hold `text` where no code is: comments, strings, raw strings.
private func ignored(_ text: String) -> [String] {
    [
        "/* \(text) */",
        "// \(text)",
        "let s = \"\(text)\"",
        "let s = \"\"\"\n    \(text)\n    \"\"\"",
        "let r = #\"\(text)\"#",
        "/* outer /* inner */ \(text) still a comment */",
        "/* start\n\"\"\"\n    \(text)\n*/",
        "let e = \"\\\\(\(text))\"",
    ]
}

@Suite("Turn rules (cases a line reader gets wrong)")
struct TurnRulesBypassTests {
    private static let path = "Sources/App/X.swift"

    private func run(_ source: String, extra: [String: String] = [:]) -> [String] {
        var files = guardedFiles()
        files[Self.path] = source
        files.merge(extra) { $1 }
        return TurnRulesLint.check(files, allowMarkers: [], isolatedBoundaries: [])
    }

    // MARK: isolated

    private static let call = "let a = x.assumeIsolated { _ in 1 }"
    private static let isolatedFinding = "\(path): [isolated] 1 assumeIsolated call(s), 0 allowed: a step doesn't call out; list a boundary file only with a reason"

    @Test("isolated: a call is counted wherever the code is", arguments: Bypass.allCases)
    fileprivate func isolatedCaught(_ bypass: Bypass) {
        let source = bypass.source(Self.call, interpolated: "x.assumeIsolated { _ in 1 }")
        #expect(run(source) == [Self.isolatedFinding], "\(source)")
    }

    @Test("isolated: a call in a comment or a string isn't one", arguments: ignored(call))
    func isolatedIgnored(_ source: String) {
        #expect(run(source).isEmpty, "\(source)")
    }

    // MARK: machine-file

    private static let machineViolations: [(String, String, String)] = [
        ("let t = Task { }", "Task { }", "a task"),
        ("nonisolated(unsafe) var s = 0", "{ () -> Int in nonisolated(unsafe) var s = 0; return s }()", "nonisolated(unsafe)"),
        ("final class B: @unchecked Sendable {}", "{ () -> Int in final class B: @unchecked Sendable {}; return 0 }()", "@unchecked Sendable"),
    ]

    @Test("machine-file: a task, nonisolated(unsafe) or @unchecked Sendable is found wherever the code is", arguments: Bypass.allCases)
    fileprivate func machineCaught(_ bypass: Bypass) {
        for (violation, interpolated, name) in Self.machineViolations {
            let source = "struct M: TurnMachine {}\n" + bypass.source(violation, interpolated: interpolated)
            let line = bypass.line(of: source)
            #expect(run(source) == ["\(Self.path):\(line): [machine-file] no task, nonisolated(unsafe) or @unchecked Sendable in a machine's file"], "\(name): \(source)")
        }
    }

    @Test("machine-file: those words in a comment or a string aren't code", arguments: Self.machineViolations.flatMap { ignored($0.0) })
    func machineIgnored(_ text: String) {
        #expect(run("struct M: TurnMachine {}\n" + text).isEmpty, "\(text)")
    }

    // MARK: flow-act

    /// A worker's body holding one of the two words, and the line it is on.
    private static let flowActCaughtCases: [(String, String, Int)] = [
        ("an act's trailing closure", """
        func f(_ w: W) async {
            _ = await w.interimAct { access in
                nonisolated(unsafe) let u = copy access
                return 0
            }
        }
        """, 3),
        ("an act's closure argument", """
        func f(_ w: W) async { _ = await w.interimAct({ access in nonisolated(unsafe) let u = copy access; return 0 }) }
        """, 1),
        ("a held act's body, a local type", """
        func f(_ w: W) async {
            _ = await w.interimAct(before: {}) { access in
                final class Box: @unchecked Sendable { var held: Any? }
                return 0
            }
        }
        """, 3),
        ("a held act's hold", """
        func f(_ w: W) async { _ = await w.interimAct(before: { nonisolated(unsafe) var s = 0; s += 1 }) { _ in 0 } }
        """, 1),
        ("a closure nested in an act's body", """
        func f(_ w: W) async {
            _ = await w.interimAct { access in
                let c = {
                    nonisolated(unsafe) var s = 0
                    s += 1
                }
                c()
                return 0
            }
        }
        """, 4),
        ("a run: argument", """
        let link = FlowLink.prepare("join", prepare: { _, v in v }, run: { ask, worker in
            nonisolated(unsafe) var s = 0
            return s
        })
        """, 2),
        ("a run: trailing closure", """
        let link = FlowLink.prepare("join") { _, v in v } run: { ask, worker in
            final class Box: @unchecked Sendable {}
            return 0
        }
        """, 2),
        ("a binding typed FlowRun", """
        let probe: FlowRun<M> = { ask, worker in
            final class Box: @unchecked Sendable {}
            return 0
        }
        """, 2),
    ]

    @Test("flow-act: nonisolated(unsafe) or @unchecked Sendable in a worker's body is found", arguments: Self.flowActCaughtCases.indices)
    func flowActCaught(_ index: Int) {
        let (name, source, line) = Self.flowActCaughtCases[index]
        #expect(run(source) == ["\(Self.path):\(line): \(TurnRulesLint.flowActMessage)"], "\(name): \(source)")
    }

    /// The two words outside a worker's body, or not as code inside one.
    private static let flowActIgnoredCases: [(String, String)] = [
        ("another call's closure", """
        let xs = [1].map { x -> Int in nonisolated(unsafe) var s = x; return s }
        """),
        ("a file-scope box the body writes into (the rule's limit)", """
        final class Box: @unchecked Sendable { var held: Any? }
        func f(_ w: W, _ box: Box) async { _ = await w.interimAct { access in box.held = 1; return 0 } }
        """),
        ("a binding of another closure type", """
        let other: @Sendable (Int) -> Int = { x in nonisolated(unsafe) var s = x; return s }
        """),
        ("a comment and a string in an act's body", """
        func f(_ w: W) async {
            _ = await w.interimAct { access in
                // nonisolated(unsafe) let u = access
                let text = "final class Box: @unchecked Sendable {}"
                return text.count
            }
        }
        """),
        ("a function named otherwise", """
        func f(_ w: W) async { _ = await w.perform { nonisolated(unsafe) var s = 0; return s } }
        """),
    ]

    @Test("flow-act: the words outside a worker's body, or not as code, aren't findings", arguments: Self.flowActIgnoredCases.indices)
    func flowActIgnored(_ index: Int) {
        let (name, source) = Self.flowActIgnoredCases[index]
        #expect(run(source).isEmpty, "\(name): \(source)")
    }

    // MARK: flow-access

    private static func accessFinding(_ name: String, _ line: Int) -> String {
        "\(path):\(line): \(TurnRulesLint.flowAccessMessage(name))"
    }

    @Test("flow-access: an access type without its unavailable Sendable is found, by typealias or by withAccess")
    func flowAccessCaught() {
        let byAlias = """
        struct Machine: FlowHost {
            typealias FlowAccess = HostAccess
        }
        struct HostAccess { private unowned let host: Host }
        """
        #expect(run(byAlias) == [Self.accessFinding("HostAccess", 2)])
        let byWitness = """
        actor Host: FlowFenceHost {
            func withAccess<T: Sendable>(_ body: (borrowing HostAccess) -> T) -> T { body(HostAccess(self)) }
        }
        """
        #expect(run(byWitness) == [Self.accessFinding("HostAccess", 2)])
        // An available Sendable extension, or an unavailable conformance to another protocol, is no mark.
        let wrongMark = """
        typealias Access = HostAccess
        extension HostAccess: Sendable {}
        @available(*, unavailable) extension HostAccess: Equatable {}
        """
        #expect(run(wrongMark) == [Self.accessFinding("HostAccess", 1)])
    }

    @Test("flow-access: a marked access type, in this file or another, Never, and a protocol's requirement aren't findings")
    func flowAccessIgnored() {
        let marked = """
        struct Machine: FlowHost { typealias FlowAccess = HostAccess }
        actor Host: FlowFenceHost {
            func withAccess<T: Sendable>(_ body: (borrowing HostAccess) -> T) -> T { body(HostAccess(self)) }
        }
        struct HostAccess { private unowned let host: Host }
        @available(*, unavailable) extension HostAccess: Sendable {}
        """
        #expect(run(marked).isEmpty)
        let elsewhere = "struct Machine: FlowHost { typealias FlowAccess = Module.HostAccess }"
        #expect(run(elsewhere, extra: ["Sources/App/Access.swift": "@available(*, unavailable) extension HostAccess: Sendable {}"]).isEmpty)
        let none = """
        struct Machine: FlowHost { typealias FlowAccess = Never }
        extension FlowFenceHost where Access == Never {
            func withAccess<T: Sendable>(_ body: (borrowing Never) -> T) -> T { fatalError() }
        }
        protocol Fence { associatedtype Access; typealias Access = Int; func withAccess<T>(_ body: (borrowing Access) -> T) -> T }
        """
        #expect(run(none).isEmpty)
    }

    // MARK: let-core

    private static let varCore = "actor A: TurnActor { var core = 0 }"

    @Test("let-core: a TurnActor with a var core is found wherever the code is", arguments: Bypass.allCases)
    fileprivate func letCoreCaught(_ bypass: Bypass) {
        let source = bypass.source(Self.varCore, interpolated: "{ () -> Int in actor A: TurnActor { var core = 0 }; return 0 }()")
        let line = bypass.line(of: source)
        #expect(run(source) == [
            "\(Self.path):\(line): [let-core] a TurnActor declares 'let core' as a member",
            "\(Self.path):\(line): [let-core] a TurnActor's core is a stored let, not a var",
        ], "\(source)")
    }

    @Test("let-core: a TurnActor in a comment or a string isn't one", arguments: ignored(varCore))
    func letCoreIgnored(_ source: String) {
        #expect(run(source).isEmpty, "\(source)")
    }

    // MARK: let-mailbox

    private static let varMailbox = "actor A: TurnActor { let core = c; var mailbox: Int = 0 }"
    private static let assignedMailbox = "actor A: TurnActor { let core = c; nonisolated let mailbox: M; init() { mailbox = other } }"

    @Test("let-mailbox: a var mailbox and a foreign assignment are found wherever the code is", arguments: Bypass.allCases)
    fileprivate func letMailboxCaught(_ bypass: Bypass) {
        let cases = [
            (Self.varMailbox, "{ () -> Int in actor A: TurnActor { let core = c; var mailbox: Int = 0 }; return 0 }()",
             "a TurnActor's mailbox is a stored nonisolated let, not a var"),
            (Self.assignedMailbox, "{ () -> Int in actor A: TurnActor { let core = c; nonisolated let mailbox: M; init() { mailbox = other } }; return 0 }()",
             "a TurnActor's mailbox is assigned from core.mailbox only"),
        ]
        for (violation, interpolated, message) in cases {
            let source = bypass.source(violation, interpolated: interpolated)
            #expect(run(source) == ["\(Self.path):\(bypass.line(of: source)): [let-mailbox] \(message)"], "\(source)")
        }
    }

    @Test("let-mailbox: those declarations in a comment or a string aren't code", arguments: ignored(varMailbox) + ignored(assignedMailbox))
    func letMailboxIgnored(_ source: String) {
        #expect(run(source).isEmpty, "\(source)")
    }

    @Test("let-mailbox: the core's own mailbox, assigned from core.mailbox, is the one shape allowed")
    func letMailboxAllowed() {
        let source = "actor A: TurnActor {\n    let core: C\n    nonisolated let mailbox: M\n    init() { let core = make(); self.core = core; self.mailbox = core.mailbox }\n}"
        #expect(run(source).isEmpty)
        let other = source.replacingOccurrences(of: "self.mailbox = core.mailbox", with: "self.mailbox = core.mailbox ?? fallback")
        #expect(run(other) == ["\(Self.path):4: [let-mailbox] a TurnActor's mailbox is assigned from core.mailbox only"])
    }

    // MARK: unchecked-state

    private static let storedVar = "public final class TurnCore<M> {\n    var bare = 0\n}"
    private static let storedVarOneLine = "public final class TurnCore<M> { var bare = 0 }"
    private static let uncheckedFinding = "Sources/SwiftStateTurns/TurnCore.swift:%d: [unchecked-state] a stored var of TurnCore without #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED / @exclusivity(unchecked) / #endif on the lines above it"

    @Test("unchecked-state: an unguarded stored var is found wherever the code is", arguments: Bypass.allCases)
    fileprivate func uncheckedCaught(_ bypass: Bypass) {
        let source = bypass.source(Self.storedVar, interpolated: "{ () -> Int in public final class TurnCore<M> { var bare = 0 }; return 0 }()")
        let report = TurnRulesLint.check(guardedFiles(source), allowMarkers: [], isolatedBoundaries: [])
        // The var is on the line before the last, except in the interpolation's one line.
        let varLine = bypass.line(of: source) - (bypass == .interpolation ? 0 : 1)
        #expect(report == [String(format: Self.uncheckedFinding, varLine)], "\(source)")
    }

    @Test("unchecked-state: a TurnCore in a comment or a string isn't one", arguments: ignored(storedVarOneLine))
    func uncheckedIgnored(_ text: String) {
        // One line, so each ignored form hides the whole class and the source parses cleanly (a parse finding would show here).
        let report = TurnRulesLint.check(guardedFiles(goodTurnCore + text), allowMarkers: [], isolatedBoundaries: [])
        #expect(report.isEmpty, "\(text)")
    }

    // MARK: Allow markers

    @Test("A marker allows its own line: a comment holds it, a string doesn't")
    func markerNeedsAComment() {
        let call = "let a = x.assumeIsolated { _ in 1 }"
        let tests = "Tests/X.swift"
        let list = [TurnRulesLint.Listed(path: tests, count: 1, reason: "a test")]
        func check(_ source: String) -> [String] {
            var files = guardedFiles()
            files[tests] = source
            return TurnRulesLint.check(files, allowMarkers: list, isolatedBoundaries: [])
        }
        #expect(check("\(call) // \(marker)isolated: shows the reentry stop").isEmpty)
        // No marker is read from a block comment or a string: the call counts, and the listed marker is missing.
        let refused = [
            "\(tests): [allow] 0 marker(s), listed 1: lower ALLOW_MARKERS",
            "\(tests): [isolated] 1 assumeIsolated call(s), 0 allowed: a step doesn't call out; list a boundary file only with a reason",
        ]
        #expect(check("\(call) /* \(marker)isolated: shows the reentry stop */") == refused)
        #expect(check("\(call); let s = \"\(marker)isolated: shows the reentry stop\"") == refused)
    }

    // MARK: Guard adjacency, parse errors, machine conditions, markers

    @Test("unchecked-state: the var is the next line after #endif; a blank line, an attribute line, a modifier line or a comment breaks the guard")
    func guardAdjacency() {
        let guardLines = "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED\n    @exclusivity(unchecked)\n    #endif\n"
        let source = "public final class TurnCore<M: TurnMachine> {\n"
            + guardLines + "    @usableFromInline var ok = 0\n"
            + guardLines + "\n    @usableFromInline var blankBetween = 0\n"
            + guardLines + "    @usableFromInline\n    var attributeBetween = 0\n"
            + guardLines + "    private\n    var modifierBetween = 0\n"
            + guardLines + "    // a comment\n    var commentBetween = 0\n}\n"
        let report = TurnRulesLint.check(guardedFiles(source), allowMarkers: [], isolatedBoundaries: [])
        #expect(report == [10, 15, 20, 25].map { String(format: Self.uncheckedFinding, $0) }.sorted(), "\(report.joined(separator: "\n"))")
    }

    @Test("unchecked-state: a comment on the var's line or on #endif's line breaks the guard even when the var is the next line")
    func guardCommentOnAdjacentLines() {
        let guardLines = "    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED\n    @exclusivity(unchecked)\n    #endif"
        // The var's keyword is on the line right after #endif in both; only a comment is between them.
        let source = "public final class TurnCore<M: TurnMachine> {\n"
            + guardLines + "\n    var ok = 0\n"
            + guardLines + "\n    /* a comment */ var leadingComment = 0\n"
            + guardLines + " // a comment\n    var trailingComment = 0\n}\n"
        let report = TurnRulesLint.check(guardedFiles(source), allowMarkers: [], isolatedBoundaries: [])
        #expect(report == [9, 13].map { String(format: Self.uncheckedFinding, $0) }.sorted(), "\(report.joined(separator: "\n"))")
    }

    @Test("A stray token is reported at its own line; a patched-in missing token has none, so the fallback reports line 1")
    func parseErrorLines() {
        // Unexpected nodes carry the line of the stray `}`.
        #expect(run("let a = 0\nlet b = 1\n}\nlet d = 3") == ["\(Self.path):3: \(TurnRulesLint.parseMessage)"])
        // The walk is source accurate, which skips a token the parser made up (the closing brace
        // here), so the tree's own `hasError` is the only signal and it reports line 1.
        #expect(run("let a = 0\nlet b = 1\nactor A: TurnActor { let core = c") == ["\(Self.path):1: \(TurnRulesLint.parseMessage)"])
    }

    @Test("A file the parser had to recover is a finding with its line, not a silent loss of facts")
    func parseErrors() {
        #expect(run("actor A: TurnActor { let core = c") == ["\(Self.path):1: \(TurnRulesLint.parseMessage)"])
        #expect(run("let ok = 0").isEmpty)
    }

    @Test("machine-file: a file with no machine, or whose only TurnMachine is a protocol, may hold those words; with a machine they are findings")
    func machineConditions() {
        let words = "let t = Task { }\nnonisolated(unsafe) var s = 0\nfinal class B: @unchecked Sendable {}"
        #expect(run(words).isEmpty)
        #expect(run("protocol P: TurnMachine {}\n" + words).isEmpty)
        let finding = "[machine-file] no task, nonisolated(unsafe) or @unchecked Sendable in a machine's file"
        #expect(run("struct M: TurnMachine {}\n" + words) == [2, 3, 4].map { "\(Self.path):\($0): \(finding)" })
        #expect(run("extension Other: TurnMachine {}\n" + words) == [2, 3, 4].map { "\(Self.path):\($0): \(finding)" })
    }

    @Test("A malformed first marker doesn't hide a well-formed second one; two well-formed ones are refused")
    func markerOccurrences() {
        #expect(TurnRulesLint.marker(in: "\(marker)0 \(marker)isolated: a long enough reason") == .valid("isolated"))
        #expect(TurnRulesLint.marker(in: "\(marker)isolated: a long enough reason \(marker)plain-data: and another one") == .two)
        #expect(TurnRulesLint.marker(in: "\(marker)isolated: short") == .malformed)
        #expect(TurnRulesLint.marker(in: "\(marker)Isolated: a long enough reason") == nil)
    }
}

@Suite("Turn rules: one key type per GenerationTable (#1198)")
struct TableKeyLintTests {
    private func run(_ files: [String: String]) -> [String] {
        var all = guardedFiles()
        all.merge(files) { $1 }
        return TurnRulesLint.check(all, allowMarkers: [], isolatedBoundaries: [])
    }

    @Test("Each table its own key; a type spelled twice in one declaration, a generic key, a parameter's type and Tests/ are no second table")
    func passing() {
        let tables = """
            struct Owner {
                private var spelled: GenerationTable<SpelledKey> = GenerationTable<SpelledKey>()
                private var other = GenerationTable<OtherKey>()
                func read(_ table: GenerationTable<OtherKey>) -> GenerationTable<OtherKey> { table }
            }
            struct First<Key: Hashable & Sendable> { var table = GenerationTable<Key>() }
            struct Second<Key: Hashable & Sendable> { var table = GenerationTable<Key>() }
            func make<Key: Hashable & Sendable>(_: Key.Type) { let table = GenerationTable<Key>(); _ = table }
            typealias Tables = GenerationTable<OtherKey>
            // var commented = GenerationTable<OtherKey>()
            let text = "var inString = GenerationTable<OtherKey>()"
            """
        let shared = "var a = GenerationTable<Int>()\nvar b = GenerationTable<Int>()"
        let report = run(["Sources/App/Tables.swift": tables, "Tests/App/Shared.swift": shared])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("A key type shared by declarations under Sources/ and Examples/ is reported at each one")
    func shared() {
        let twice = "struct Twice {\n    var one = GenerationTable<SharedKey>()\n    var two: GenerationTable<SharedKey> = .init()\n}"
        let report = run([
            "Sources/App/SharedKey.swift": twice,
            "Examples/Demo/Third.swift": "let three = GenerationTable<SharedKey>()",
        ])
        let message = TurnRulesLint.tableKeyMessage("SharedKey", 3)
        #expect(report == ["Examples/Demo/Third.swift:1: \(message)", "Sources/App/SharedKey.swift:2: \(message)", "Sources/App/SharedKey.swift:3: \(message)"], "\(report.joined(separator: "\n"))")
    }

    @Test("A generic parameter is skipped only inside its own declaration: a concrete type of that name elsewhere counts")
    func genericScope() {
        let source = "struct Box<Key: Hashable & Sendable> { var table = GenerationTable<Key>() }\nvar one = GenerationTable<Key>()\nvar two = GenerationTable<Key>()"
        let message = TurnRulesLint.tableKeyMessage("Key", 2)
        #expect(run(["Sources/App/X.swift": source]) == ["Sources/App/X.swift:2: \(message)", "Sources/App/X.swift:3: \(message)"])
    }
}

extension TableKeyLintTests {
    /// One table keyed by `K` and `use` beside it: `use` must build no second table.
    @Test("A getter, a copy, a closure type, a collection, an optional or a protocol requirement builds no table", arguments: [
        "var view: GenerationTable<K> { table }",
        "var view: GenerationTable<K> { get { table } }",
        "func replay() { let copy: GenerationTable<K> = table; _ = copy }",
        "let snapshot: GenerationTable<K> = Owner.saved",
        "var read: () -> GenerationTable<K> { { table } }",
        "let read: (GenerationTable<K>) -> Void = { _ in }",
        "let archive: [Int: GenerationTable<K>] = [:]",
        "var maybe: GenerationTable<K>? = nil",
        "var inferred = make()",
    ])
    func nonTables(_ use: String) {
        let report = run(["Sources/App/Probe.swift": """
            enum K: Hashable, Sendable { case key }
            protocol Requires { var table: GenerationTable<K> { get } }
            func make() -> GenerationTable<K> { .init() }
            struct Owner {
                static let saved = GenerationTable<K>()
                \(use)
            }
            """])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("Each binding that builds a table counts: two on one line, after a semicolon, with observers, built by .init or in an init", arguments: [
        "var a = GenerationTable<K>(), b = GenerationTable<K>()",
        "var a = GenerationTable<K>(); var b = GenerationTable<K>()",
        "var a: GenerationTable<K> = .init(), b: GenerationTable<K> { didSet {} }",
        "var a = GenerationTable<K>.init()\nlet b: GenerationTable<K>",
        "var a: SwiftStateTurns.GenerationTable<K> = GenerationTable<K>()\nvar b = GenerationTable<K>()",
    ])
    func bindings(_ declarations: String) {
        let report = run(["Sources/App/Probe.swift": declarations])
        #expect(report.filter { $0.contains("[table-key]") }.count == 2, "\(report.joined(separator: "\n"))")
    }

    @Test("A key that is a generic parameter, a protocol's associated type, or one of the extended type's (in any file) is skipped", arguments: [
        """
        protocol Owner<K> {
            associatedtype K: Hashable & Sendable
            var table: GenerationTable<K> { get }
        }
        protocol Other<K> {
            associatedtype K: Hashable & Sendable
            var table: GenerationTable<K> { get }
        }
        """,
        """
        struct Box<K: Hashable & Sendable> { let table: GenerationTable<K> }
        extension Box {
            var view: GenerationTable<K> { table }
            func rebuilt() { let copy = GenerationTable<K>(); _ = copy }
        }
        """,
        """
        protocol Owner { associatedtype K: Hashable & Sendable }
        protocol Other { associatedtype K: Hashable & Sendable }
        extension Owner { func replay() { let table = GenerationTable<K>(); _ = table } }
        extension Other { func replay() { let table = GenerationTable<K>(); _ = table } }
        """,
    ])
    func genericKeys(_ source: String) {
        let report = run(["Sources/App/Probe.swift": source])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("An extension in another file than its type's declaration still skips the type's parameter")
    func extensionInAnotherFile() {
        let report = run([
            "Sources/App/Box.swift": "struct Box<K: Hashable & Sendable> { let table: GenerationTable<K> }",
            "Sources/App/Box+Rebuild.swift": "extension Box {\n    func rebuilt() { let copy = GenerationTable<K>(); _ = copy }\n}",
        ])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("A declaration split over lines is reported at its first line, once")
    func splitDeclaration() {
        let report = run(["Sources/App/SplitTable.swift": """
            var first =
                GenerationTable<SplitKey>()
            var second: GenerationTable<SplitKey>
                = GenerationTable<SplitKey>()
            """])
        let message = TurnRulesLint.tableKeyMessage("SplitKey", 2)
        #expect(report == ["Sources/App/SplitTable.swift:1: \(message)", "Sources/App/SplitTable.swift:3: \(message)"], "\(report.joined(separator: "\n"))")
    }

    @Test("Keys are compared as spelled: K and K? are two keys, and so (a stated limit) are K and Module.K")
    func keysAsSpelled() {
        #expect(run(["Sources/App/Probe.swift": "var a = GenerationTable<K>()\nvar b = GenerationTable<K?>()"]).isEmpty)
        #expect(run(["Sources/App/Probe.swift": "var a = GenerationTable<K>()\nvar b = GenerationTable<App.K>()"]).isEmpty)
    }
}
