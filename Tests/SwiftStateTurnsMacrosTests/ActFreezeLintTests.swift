// Tests/SwiftStateTurnsMacrosTests/ActFreezeLintTests.swift
//
// #1427: a flow worker's fenced act (`worker.interimAct`) is an interim exception to
// rule 6 (`Notes/design/handler-principles.md`), frozen until the adapter's state moves into its
// model (#546 B3) and then removed. New flows decide in a link's apply, leave the effects owed to
// the host's after-commit step, and carry work back as a worker's result. This pins the call
// sites per file, so a new one fails here with the reason, instead of growing the exception.

import Foundation
import Testing

enum ActFreezeLint {
    /// The call sites per file, outside the engine's own definitions (`Flow.swift`). Lower a count
    /// when a site goes; never raise one (#1427).
    static let frozen: [String: Int] = [
        "Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift": 17,
    ]

    /// The engine's file, whose `act` and `actPlain` are the definitions, not call sites.
    static let enginePath = "Sources/SwiftStateTurns/Flow.swift"

    /// A worker's act call on a line that isn't a comment: `.interimAct(` or `.interimAct {`.
    static func callSites(in source: String) -> Int {
        source.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { count, line in
            let code = line.drop { $0 == " " || $0 == "\t" }
            if code.hasPrefix("//") { return count }
            return count + line.matches(of: /\.interimAct\s*[({]/).count
        }
    }
}

@Suite("A flow worker's interimAct is frozen (#1427)")
struct ActFreezeLintTests {
    @Test("The counter finds every spelling of an act call and skips comments")
    func counter() {
        let fixture = """
        let a = await worker.interimAct { access in access.x() }
        let b = await worker.interimAct({ access in access.y() })
        _ = await worker.interimAct { z() }
        // await worker.interimAct { not counted }
        """
        #expect(ActFreezeLint.callSites(in: fixture) == 3)
    }

    @Test("The repository: no new act call site (#1427: new flows use apply, owed effects and worker results)")
    func repository() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String: Int] = [:]
        for path in try swiftFiles(under: root, in: ["Sources"]) where path != ActFreezeLint.enginePath {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let count = ActFreezeLint.callSites(in: source)
            if count > 0 { found[path] = count }
        }
        // A path change that finds nothing would pass vacuously.
        try #require(!found.isEmpty, "no act call site found under Sources: the scan's root moved")
        #expect(found == ActFreezeLint.frozen, """
            interimAct call sites changed: \(found.sorted { $0.key < $1.key }) vs frozen \(ActFreezeLint.frozen.sorted { $0.key < $1.key }). \
            A flow worker's act is frozen (#1427): decide in an apply, leave effects owed to the host's after-commit step, \
            and return work as a worker's result. A site removed: lower its count here.
            """)
    }

    /// F6b: the flow's loops start is made only by the host's after-commit step. Since F6d it is
    /// a model step (`startLoops`), not an owner output; this pins its two calls (that step, and
    /// the tests' restart input), so a start from a link's apply or an act fails here.
    @Test("The repository: the loops start is called only from the host's after-commit step and the tests' restart (F6b, F6d)")
    func loopStartConstructedOnce() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String: Int] = [:]
        for path in try swiftFiles(under: root, in: ["Sources"]) {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let count = source.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { count, line in
                line.drop { $0 == " " || $0 == "\t" }.hasPrefix("//") ? count : count + line.matches(of: /\bstartLoops\(behavior/).count
            }
            if count > 0 { found[path] = count }
        }
        #expect(found == ["Sources/SwiftStateTree/Runtime/KeeperMachine.swift": 2],
                "startLoops calls: \(found.sorted { $0.key < $1.key }). Only the host's after-commit step (initializationFlowAfterEntry) and `.restartLoopsForTesting` start the loops (handler-principles rule 6).")
    }
}
