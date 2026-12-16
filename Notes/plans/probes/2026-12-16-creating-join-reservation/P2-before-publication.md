# P2 — Hold publication through initialization

Append the throwaway source below to `Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift` at the output revision and select `publicationWindow1638` in isolation. Each row blocks initialization until the manager reaches `.publish`. Both read the built keeper's cause before releasing publication. The timed row awaits the drain event after initialization. The control omits DestroyWhenEmpty and verifies the same keeper at `.afterLand`. The output preserves the four printed lines.

The earlier ungated observation at d95f6ede6 is retained separately below those lines with log prefixes removed. It did not establish why the keeper ended.

```swift
@PlainData
private struct PublicationResolver1638: Resolver {
    typealias Dependencies = NoServices
    typealias Output = LifecycleLogInitOutput
    static let timerGate = TestGate()
    static let controlGate = TestGate()
    let timed: Bool
    func resolve(_ deps: NoServices) async throws -> LifecycleLogInitOutput {
        await (timed ? Self.timerGate : Self.controlGate).arrive()
        return LifecycleLogInitOutput(value: 0)
    }
}

@Test("Publication before intake")
private func publicationWindow1638() async throws {
    for timed in [true, false] {
        try await publicationRow1638(timed)
    }
}

private func publicationRow1638(_ timed: Bool) async throws {
    let initGate = timed ? PublicationResolver1638.timerGate : PublicationResolver1638.controlGate
    defer { initGate.open() }
    let definition = timed ? Land("join-attempt", using: JoinAttemptState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, _ in PublicationResolver1638(timed: timed) } apply: { _, _, _ in }
            DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
        }
    }
    : Land("join-attempt", using: JoinAttemptState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, _ in PublicationResolver1638(timed: timed) } apply: { _, _, _ in }
        }
    }
    let transport = WebSocketTransport()
    let registry = try LandTypeRegistry(landFactory: { _, _ in definition },
        initialStateFactory: { _, _ in JoinAttemptState() })
    let manager = LandManager<JoinAttemptState>(landFactory: { _ in definition },
        initialStateFactory: { _ in JoinAttemptState() }, transport: transport, syncLagPolicy: nil)
    let publication = TestGate()
    defer { publication.open() }
    await manager.installHolds(HoldRegistry.at(.publish) { await publication.arrive() })
    let router = LandRouter<JoinAttemptState>(landManager: manager, landTypeRegistry: registry,
        transport: transport, allowAutoCreateOnJoin: true)
    await transport.setDelegate(router)
    let gate = TestGate()
    defer { gate.open() }
    await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.afterLand, arrival: 1) { await gate.arrive() }.hook)
    let s = SessionID("creator")
    let c = AttemptConnection()
    await transport.handleConnection(sessionID: s, connection: c, authInfo: nil)
    let frame = try JSONEncoder().encode(TransportMessage.join(requestID: "first", landType: "join-attempt",
        landInstanceId: "one", playerID: "p", deviceID: nil, metadata: nil))
    let join = Task { await router.onMessage(frame, from: s) }
    try #require(await publication.waitForArrivals(1))
    let keeper = try #require(await manager.lastBuiltKeeperForTesting)
    initGate.open()
    await keeper.awaitInitialization()
    if timed {
        try #require(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() })
    }
    let cause = keeper.destructionCause
    print("P2 timed=\(timed) publish held destructionCause=\(cause?.rawValue ?? "nil")")
    #expect(cause == (timed ? .emptyTimeout : nil))
    publication.open()
    let id = LandID(landType: "join-attempt", instanceId: "one")
    if !timed {
        try #require(await gate.waitForArrivals(1))
        let live = await manager.liveLand(landID: id)
        print("P2 control afterLand published=\(live?.keeper === keeper)")
        #expect(live?.keeper === keeper)
        gate.open()
    }
    await join.value
    if timed {
        let absent = await manager.liveLand(landID: id) == nil
        print("P2 timed published=\(!absent)")
        #expect(absent)
    }
    await manager.shutdownAllLands()
}
```
