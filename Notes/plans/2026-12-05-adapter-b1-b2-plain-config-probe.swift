// Probe P11 of Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md (#546, Review r2 MF-D).
//
// Question: do the two configuration types the adapter's machine stores take `@PlainData` as
// they are declared today, so B2 can annotate them in place?
//   - `SyncLagPolicy` (SwiftStateTreeTransport/SyncLag.swift:7): `public var` `Duration`s and an
//     `Int`, a `package private(set) var` `Bool` with a default, a public init with defaults, a
//     `public static let` and a `package static let` built in a closure;
//   - `SyncStreamRecordingDetail` (SwiftStateTree/Runtime/ReevaluationSyncStream.swift:339): an
//     `OptionSet` over `public let rawValue: Int`, with `public static let` options and a static
//     factory.
// The copies below repeat those declarations member for member (the environment readers are
// replaced by plain static functions, because the macro looks at stored properties only), under
// new names, each annotated `@PlainData`. Then a generic `@PlainData` machine over `State`
// stores both, as `AdapterMachine<State>` will, with a setter that replaces the policy and an
// interval snapshot taken at a timer's start (§4.1, §4.5).
//
// Run: copy into Tests/SwiftStateTreeTransportTests/ on a throwaway probe branch, then
//   swift build --build-tests
//   swift test --skip-build --filter AdapterPlainConfigProbe
// Run 1 (job 1083-p11) had `decisionsOff = false` here without the type annotation, which
// @PlainData refuses; run 2 (job 1083-p11b) changed only that line to `decisionsOff: Bool`.
// This is run 2's file. Expected: it compiles unchanged, and the test prints one line:
//   P11 policy=closeGrace:2.0 seconds,resyncAfter:3.0 seconds,decisionsOff:false off=true detail=3 snapshot=0.25 seconds
// If a copy doesn't take the macro, report the compiler's message for it verbatim and which copy;
// do not fix the copies (that answer is the result: B2 then stores a plain representation).
// Fix only unrelated compile errors (access levels, imports), and report each fix.
// Not part of the repository's tests.

import Foundation
import Testing
import SwiftStateTurns
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

/// `SyncLagPolicy`'s declaration, member for member, under `@PlainData`.
@PlainData
public struct P11SyncLagPolicy: Sendable, Equatable {
    public var resyncAfter: Duration
    public var slowConsumerCount: Int
    public var slowConsumerWindow: Duration
    public var ackTimeout: Duration
    public var ackFreshness: Duration
    public var closeGrace: Duration
    package private(set) var decisionsOff: Bool = false

    public init(
        resyncAfter: Duration = .seconds(3),
        slowConsumerCount: Int = 3,
        slowConsumerWindow: Duration = .seconds(60),
        ackTimeout: Duration = .seconds(10),
        ackFreshness: Duration = .seconds(2),
        closeGrace: Duration = .seconds(2)
    ) {
        self.resyncAfter = resyncAfter
        self.slowConsumerCount = slowConsumerCount
        self.slowConsumerWindow = slowConsumerWindow
        self.ackTimeout = ackTimeout
        self.ackFreshness = ackFreshness
        self.closeGrace = closeGrace
    }

    public static let `default` = P11SyncLagPolicy()

    package static let off: P11SyncLagPolicy = {
        var policy = P11SyncLagPolicy()
        policy.decisionsOff = true
        return policy
    }()

    /// Stands in for `fromEnvironment(environment:)`: a static function, not stored.
    public static func fromValues(_ values: [String: Int]) -> P11SyncLagPolicy {
        var policy = P11SyncLagPolicy()
        if let millis = values["resync"] { policy.resyncAfter = .milliseconds(millis) }
        return policy
    }
}

/// `SyncStreamRecordingDetail`'s declaration, member for member, under `@PlainData`.
@PlainData
public struct P11SyncStreamRecordingDetail: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let perPlayerHashes = P11SyncStreamRecordingDetail(rawValue: 1 << 0)
    public static let patches = P11SyncStreamRecordingDetail(rawValue: 1 << 1)

    /// Stands in for `fromEnvironment(_:)`: a static function, not stored.
    public static func fromFlags(details: Bool, patches: Bool) -> P11SyncStreamRecordingDetail {
        var detail: P11SyncStreamRecordingDetail = []
        if details { detail.insert(.perPlayerHashes) }
        if patches { detail.insert(.patches) }
        return detail
    }
}

@StateNodeBuilder
struct PlainConfigProbeState: StateNodeProtocol {
    @Sync(.broadcast) var stamp: Int = 0
    init() {}
}

/// The machine's stored configuration, generic over the land's state as `AdapterMachine<State>`.
@PlainData
package struct P11AdapterConfig<State: StateNodeProtocol> {
    var syncLagPolicy: P11SyncLagPolicy = .default
    var syncStreamDetail: P11SyncStreamRecordingDetail = []
    var syncLagTimerInterval: Duration = .milliseconds(250)
    /// The interval a lag timer's start read (§4.5): re-arms read this, not the setting.
    var lagTimerIntervalAtStart: Duration?
    var lastCommitted: State?

    package init() {}

    /// The `.setLagPolicy` setter query's effect.
    mutating func setLagPolicy(_ policy: P11SyncLagPolicy) { syncLagPolicy = policy }

    /// A lag timer's start: snapshots the interval.
    mutating func startLagTimer() { lagTimerIntervalAtStart = syncLagTimerInterval }
}

@Suite("Probe: the adapter machine's configuration types take @PlainData (#546 P11)")
struct AdapterPlainConfigProbe {
    @Test("Both configuration types, as declared today, are stored by a generic @PlainData machine")
    func plainConfig() {
        var config = P11AdapterConfig<PlainConfigProbeState>()
        config.setLagPolicy(.fromValues([:]))
        config.syncStreamDetail = .fromFlags(details: true, patches: true)
        config.startLagTimer()
        // A change after the start doesn't move the snapshot.
        config.syncLagTimerInterval = .milliseconds(500)
        let policy = config.syncLagPolicy
        let snapshot = config.lagTimerIntervalAtStart.map { "\($0)" } ?? "nil"
        print("P11 policy=closeGrace:\(policy.closeGrace),resyncAfter:\(policy.resyncAfter),decisionsOff:\(policy.decisionsOff) off=\(P11SyncLagPolicy.off.decisionsOff) detail=\(config.syncStreamDetail.rawValue) snapshot=\(snapshot)")
        #expect(policy == .default)
        #expect(P11SyncLagPolicy.off.decisionsOff)
        #expect(config.syncStreamDetail == [.perPlayerHashes, .patches])
        #expect(config.lagTimerIntervalAtStart == .milliseconds(250))
    }
}
