
// F5 plan probe P1 (throwaway): a flow declared to run during a drain, with a request link.
extension FlowEngineRuleTests {
    @Test("F5 P1a: a runsDuringDrain flow's request result on a draining land exits with onDrain")
    func f5ProbeDrainExitsAtTheRequestSeam() async throws {
        let e = ProbeExits()
        let teardown = FlowDefinition<FlowProbeMachine>(
            name: "drain", links: [join()], refusesDuringDrain: false, commitLink: 0,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let fixture = Fixture()
        let actor = FlowProbeActor([teardown], fixture: fixture)
        defer { fixture.open("g7") }
        await actor.send(.drain)
        await actor.send(.trigger(definition: 0, value: 7))
        try #require(await fixture.reach("at g7"))
        fixture.open("g7")
        #expect(await quiesces(actor))
        let committed = await actor.committed
        #if DEBUG
        let exits = await actor.flows.exitLog
        print("F5-P1a committed=\(committed) exits=\(exits)")
        #endif
        #expect(committed.isEmpty, "the request link committed on a draining land")
        await actor.send(.end)
    }

    @Test("F5 P1b: a land that fails while a flow's request runs settles the flow at its result")
    func f5ProbeFailedLandSettlesTheFlow() async throws {
        let e = ProbeExits()
        let teardown = FlowDefinition<FlowProbeMachine>(
            name: "drain", links: [join()], refusesDuringDrain: false, commitLink: 0,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let fixture = Fixture()
        let actor = FlowProbeActor([teardown], fixture: fixture)
        defer { fixture.open("g7") }
        await actor.send(.trigger(definition: 0, value: 7))
        try #require(await fixture.reach("at g7"))
        actor.board.fail("land failed")
        fixture.open("g7")
        #expect(await quiesces(actor))
        let committed = await actor.committed
        #if DEBUG
        let exits = await actor.flows.exitLog
        let flows = await actor.flows
        print("F5-P1b committed=\(committed) exits=\(exits) landFailure=\(String(describing: flows.landFailure)) settlements=\(flows.settlements) records=\(flows.records.mapValues { "awaitingEnd=\($0.awaitingEnd) link=\($0.link)" })")
        #endif
        await actor.send(.end)
    }
}
