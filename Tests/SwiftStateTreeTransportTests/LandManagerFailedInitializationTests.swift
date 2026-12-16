// Tests/SwiftStateTreeTransportTests/LandManagerFailedInitializationTests.swift
//
// A land whose initialization fails (#104) tears itself down, possibly before the manager
// publishes it. The manager must not store an instance already being torn down: its
// `onLandDestroyed` may have run before it was stored, or never reached the manager.

import Foundation
import Logging
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FailedInitTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct FailedInitOutput: ResolverOutput {
    let value: Int
}

/// Never returns, and ignores cancellation, until the test's gate is released.
@PlainData
struct FailedInitStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = FailedInitOutput
    static let gate = TestGate()
    func resolve(_ deps: NoServices) async throws -> FailedInitOutput {
        await Self.gate.arrive()
        return FailedInitOutput(value: 0)
    }
}

private func stuckInitLand(_ landID: LandID) -> LandDefinition<FailedInitTestState> {
    Land(landID.landType, using: FailedInitTestState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, _ in FailedInitStuckResolver() } apply: { _, _, _ in }
        }
    }
}

private struct PublicationLog: LogHandler {
    let warnings: EventLog
    var logLevel: Logger.Level = .warning
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        guard level == .warning, message.description.contains("before it was published") else { return }
        warnings.append("\(metadata?["landID"]?.description ?? "missing"): \(message)")
    }
}

@PlainData
private struct PublicationInitResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = FailedInitOutput
    static let gate = TestGate()

    func resolve(_ deps: NoServices) async throws -> FailedInitOutput {
        await Self.gate.arrive()
        return FailedInitOutput(value: 0)
    }
}

@Suite("LandManager and a failed initialization", .timeLimit(.minutes(2)))
struct LandManagerFailedInitializationTests {
    @Test("A land torn down before its publication is not stored: the creation fails with landShuttingDown")
    func tornDownBeforePublication() async throws {
        let warnings = EventLog()
        let manager = LandManager<FailedInitTestState>(
            landFactory: { stuckInitLand($0) },
            initialStateFactory: { _ in FailedInitTestState() },
            logger: Logger(label: "publication") { _ in PublicationLog(warnings: warnings) }
        )
        // Held before publication until the instance's failed initialization started its drain.
        await manager.installHolds(HoldRegistry.at(.publish) {
            guard let keeper = await manager.lastBuiltKeeperForTesting else {
                Issue.record("no keeper built before the publication")
                return
            }
            // The failure path sets the drain flag and installs the drain task in one segment.
            if await !withinHangBound({ await keeper.waitUntilDrainStartedForTesting() }) {
                Issue.record("the failed initialization's drain never started")
            }
        })
        defer { FailedInitStuckResolver.gate.open() }
        let landID = LandID(landType: "failed-init", instanceId: "room-1")

        // The creation's task: the keeper's eager initialization inherits the 20 ms deadline.
        let error: (any Error)? = await ResolverDeadline.$initOverrideForTesting.withValue(.milliseconds(20)) {
            do {
                _ = try await manager.getOrCreateLand(
                    landID: landID,
                    definition: stuckInitLand(landID),
                    initialState: FailedInitTestState(),
                    metadata: [:]
                )
                return nil
            } catch {
                return error
            }
        }
        guard case .landShuttingDown? = error as? JoinError else {
            Issue.record("Expected landShuttingDown, got \(String(describing: error))")
            return
        }
        #expect(await manager.getLand(landID: landID) == nil, "not stored")
        #expect(warnings.events == [
            "\(landID.stringValue): Created land was torn down before it was published (initializationFailed)"
        ])
    }

    @Test("A timed-out creation reports emptyTimeout before publication")
    func emptyBeforePublication() async throws {
        let warnings = EventLog()
        let definition = Land("timed", using: FailedInitTestState.self) {
            Rules {}
            Lifetime {
                OnInitialize().prepare { _, _ in PublicationInitResolver() } apply: { _, _, _ in }
                DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
            }
        }
        let manager = LandManager<FailedInitTestState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in FailedInitTestState() },
            logger: Logger(label: "publication") { _ in PublicationLog(warnings: warnings) }
        )
        defer { PublicationInitResolver.gate.open() }
        await manager.installHolds(HoldRegistry.at(.publish) {
            guard let keeper = await manager.lastBuiltKeeperForTesting else {
                Issue.record("Missing keeper before publication")
                return
            }
            PublicationInitResolver.gate.open()
            guard await withinHangBound({ await keeper.waitUntilDrainStartedForTesting() }) else {
                Issue.record("The empty timer never started a drain")
                return
            }
            #expect(keeper.destructionCause == .emptyTimeout)
        })
        let id = LandID(landType: "timed", instanceId: "room-2")
        do {
            _ = try await manager.getOrCreateLand(
                landID: id, definition: definition, initialState: FailedInitTestState(), metadata: [:]
            )
            Issue.record("Published a draining land")
        } catch JoinError.landShuttingDown {}
        #expect(await manager.getLand(landID: id) == nil)
        #expect(warnings.events == [
            "\(id.stringValue): Created land was torn down before it was published (emptyTimeout)"
        ])
    }

    @Test("A successful publication emits no teardown warning")
    func publishedWithoutWarning() async throws {
        let warnings = EventLog()
        let definition = Land("untimed", using: FailedInitTestState.self) { Rules {} }
        let manager = LandManager<FailedInitTestState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in FailedInitTestState() },
            logger: Logger(label: "publication") { _ in PublicationLog(warnings: warnings) }
        )
        let id = LandID(landType: "untimed", instanceId: "room-3")
        let container = try await manager.getOrCreateLand(
            landID: id, definition: definition, initialState: FailedInitTestState(), metadata: [:]
        )
        #expect(await manager.getLand(landID: id)?.keeper === container.keeper)
        #expect(warnings.events.isEmpty)
        await manager.shutdownAllLands()
    }
}
