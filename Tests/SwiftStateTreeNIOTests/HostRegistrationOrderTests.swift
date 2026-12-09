// Tests/SwiftStateTreeNIOTests/HostRegistrationOrderTests.swift
//
// A host's registrations against its start and its shutdown, and the reevaluation monitor's
// registration by two overlapping calls (#1215, R26 and R27). Each race is forced with a gate
// held at the registration's start.

import Foundation
import Logging
import Testing
import SwiftStateTree
import SwiftStateTreeTransport
import SwiftStateTreeReevaluationMonitor
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeNIO

@StateNodeBuilder
private struct RegistrationOrderState: StateNodeProtocol, StateFromSnapshotDecodable {
    @Sync(.broadcast)
    var value: Int = 0
    init() {}
}

private func orderLand(_ landType: String) -> LandDefinition<RegistrationOrderState> {
    Land(landType, using: RegistrationOrderState.self) { Rules {} }
}

private func makeHost() -> NIOLandHost {
    NIOLandHost(configuration: NIOLandHostConfiguration(
        host: "127.0.0.1",
        port: 0,
        logger: Logger(label: "registration-order-test"),
        eventLoopThreads: 1,
        adminAPIKey: "test-admin-key"
    ))
}

private func register(_ host: NIOLandHost, _ landType: String) async throws {
    try await host.register(
        landType: landType,
        land: orderLand(landType),
        initialState: RegistrationOrderState(),
        webSocketPath: "/game/\(landType)",
        configuration: NIOLandServerConfiguration(transportEncoding: .json)
    )
}

private func registerWithReplay(_ host: NIOLandHost, _ landType: String, monitorLandType: String = "reevaluation-monitor") async throws {
    try await host.registerWithGenericReplay(
        landType: landType,
        liveLand: orderLand(landType),
        liveInitialState: RegistrationOrderState(),
        liveWebSocketPath: "/game/\(landType)",
        configuration: NIOLandServerConfiguration(transportEncoding: .json),
        reevaluation: ReevaluationFeatureConfiguration(
            enabled: true,
            monitorLandType: monitorLandType,
            runnerServiceFactory: { ReevaluationRunnerService(factory: OrderTargetFactory()) }
        )
    )
}

/// A runner factory whose runner replays nothing: the tests register, and never run a replay.
private struct OrderTargetFactory: ReevaluationTargetFactory {
    func createRunner(landType _: String, recordFilePath _: String) async throws -> any ReevaluationRunnerProtocol {
        OrderRunner()
    }
}

private actor OrderRunner: ReevaluationRunnerProtocol {
    func initializeVerification() async -> ReevaluationEngine.InitializeVerification { .notRecorded }
    let maxTickId: Int64 = -1
    func prepare() async throws {}
    func step() async throws -> ReevaluationStepResult? { nil }
}

/// Whether `error` is `NIOLandHostError.registeredAfterStart` for `landType`.
private func isRegisteredAfterStart(_ error: any Error, _ landType: String) -> Bool {
    if case .registeredAfterStart(let refused)? = error as? NIOLandHostError { return refused == landType }
    return false
}

/// A hold for the first registration of `landType`; every other registration passes.
private final class FirstRegistrationHold: Sendable {
    let gate = TestGate()
    private let arrivals = EventLog()
    let landType: String

    /// How many registrations of `landType` started.
    var count: Int { arrivals.events.count }

    init(_ landType: String) { self.landType = landType }

    var hook: @Sendable (String) async -> Void {
        { [self] registered in
            guard registered == landType else { return }
            arrivals.append(registered)
            if arrivals.events.count == 1 { await gate.arrive() }
        }
    }
}

@Suite("NIOLandHost: registrations against the start and the shutdown (#1215)", .timeLimit(.minutes(1)))
struct HostRegistrationOrderTests {
    @Test("a register on a host that has shut down is refused, and nothing is registered")
    func registerAfterShutdownIsRefused() async throws {
        let host = makeHost()
        try await register(host, "order-a")
        try await host.shutdown()
        do {
            try await register(host, "order-late")
            Issue.record("a register after the shutdown was accepted")
        } catch {
            #expect(isRegisteredAfterStart(error, "order-late"), "\(error)")
        }
        #expect(await host.realm.isRegistered(landType: "order-late") == false)
    }

    @Test("a start waits for a registration in flight, then serves it")
    func startWaitsForARegistrationInFlight() async throws {
        let host = makeHost()
        try await register(host, "order-a")
        let hold = FirstRegistrationHold("order-b")
        await host.installRegisterHoldForTesting(hold.hook)
        let registration = Task { try await register(host, "order-b") }
        #expect(await hold.gate.waitForArrivals(1), "the registration is past its phase check and held")

        let parked = TestGate()
        parked.open()
        await host.onRegistrationsWaitParkedForTesting { Task { await parked.arrive() } }
        let start = Task { try await host.start() }
        #expect(await parked.waitForArrivals(1), "the start waits for the registration in flight")

        hold.gate.open()
        try await registration.value
        try await start.value
        #expect(await host.lifecyclePhaseForTesting == .running)
        #expect(await host.realm.isRegistered(landType: "order-b"))
        #expect(await host.shutdownParticipantsForTesting.count == 2, "the shutdown will stop both")
        try await host.shutdown()
    }

    @Test("two overlapping registerWithGenericReplay calls register the monitor once, and neither throws")
    func overlappingReplayRegistrationsShareTheMonitor() async throws {
        let host = makeHost()
        let hold = FirstRegistrationHold("reevaluation-monitor")
        await host.installRegisterHoldForTesting(hold.hook)
        let first = Task { try await registerWithReplay(host, "order-live-a") }
        #expect(await hold.gate.waitForArrivals(1), "the first call's monitor registration is held")

        // The second call joins the first call's monitor flight and waits for it.
        let joined = TestGate()
        joined.open()
        await host.onMonitorFlightJoinedForTesting { Task { await joined.arrive() } }
        let second = Task { try await registerWithReplay(host, "order-live-b") }
        #expect(await joined.waitForArrivals(1), "the second call awaits the first call's monitor flight")
        hold.gate.open()
        try await first.value
        try await second.value
        #expect(hold.count == 1, "the monitor was registered once")

        let realm = await host.realm
        #expect(await realm.isRegistered(landType: "order-live-a-replay"))
        #expect(await realm.isRegistered(landType: "order-live-b-replay"))
        #expect(await realm.isRegistered(landType: "reevaluation-monitor"))
    }

    @Test("a failed monitor registration is every joined caller's error, and a later call tries again")
    func aFailedMonitorFlightFailsItsJoinersAndIsDropped() async throws {
        let host = makeHost()
        // An empty land type: the monitor's registration fails after its hold.
        let hold = FirstRegistrationHold("")
        await host.installRegisterHoldForTesting(hold.hook)
        let first = Task { try await registerWithReplay(host, "order-fail-a", monitorLandType: "") }
        #expect(await hold.gate.waitForArrivals(1), "the first call's monitor registration is held")

        let joined = TestGate()
        joined.open()
        await host.onMonitorFlightJoinedForTesting { Task { await joined.arrive() } }
        let second = Task { try await registerWithReplay(host, "order-fail-b", monitorLandType: "") }
        #expect(await joined.waitForArrivals(1), "the second call awaits the first call's monitor flight")
        hold.gate.open()

        await #expect(throws: (any Error).self, "the leader's registration failed") { try await first.value }
        await #expect(throws: (any Error).self, "the joiner gets the leader's error, not a success") { try await second.value }
        #expect(hold.count == 1, "the joiner registered nothing of its own")

        // The failed flight was dropped: a later call registers again (and fails again).
        await #expect(throws: (any Error).self) { try await registerWithReplay(host, "order-fail-c", monitorLandType: "") }
        #expect(hold.count == 2, "a later call started a new flight")
    }
}
