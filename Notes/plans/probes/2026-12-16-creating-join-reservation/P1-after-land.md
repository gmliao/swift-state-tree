# P1 — Creating join held after lookup

Append this throwaway test to `Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift` at the revision in the output and select `creatingWindow1638`. The existing LifecycleLogStuckResolver from LandLifecycleLogTests.swift gates initialization until after the router is held. The keeper then has the real 1 ms delay. Wait for the lifecycle event before opening the router gate. Run in isolation because the resolver gate is shared. The output preserves the test's printed lines.

```swift
@Test("Creating join window")
private func creatingWindow1638() async throws {
    let definition = Land("join-attempt", using: JoinAttemptState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, _ in LifecycleLogStuckResolver() } apply: { _, _, _ in }
            DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
        }
    }
    let transport = WebSocketTransport()
    let registry = try LandTypeRegistry(landFactory: { _, _ in definition },
        initialStateFactory: { _, _ in JoinAttemptState() })
    let manager = LandManager<JoinAttemptState>(landFactory: { _ in definition },
        initialStateFactory: { _ in JoinAttemptState() }, transport: transport, syncLagPolicy: nil)
    let drained = TestGate()
    drained.open()
    await manager.installLifecycleLog(LandLifecycleLog(write: { line in
        if line.contains("emptyTimeout") { Task { await drained.arrive() } }
    }))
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
    try #require(await gate.waitForArrivals(1))
    let id = LandID(landType: "join-attempt", instanceId: "one")
    let container = try #require(await manager.liveLand(landID: id))
    let holds = await container.keeper.testPort.joinHolds()
    print("P1 afterLand reservations=\(holds.reservations) attempts=\(holds.attempts)")
    LifecycleLogStuckResolver.gate.open()
    try #require(await drained.waitForArrivals(1))
    print("P1 emptyTimeout draining=\(container.keeper.isDraining)")
    gate.open()
    await join.value
    let denied = await c.waitForErrorCodes(["JOIN_DENIED"])
    print("P1 JOIN_DENIED=\(denied) gone=\(await manager.liveLand(landID: id) == nil)")
    #expect(denied)
}
```
