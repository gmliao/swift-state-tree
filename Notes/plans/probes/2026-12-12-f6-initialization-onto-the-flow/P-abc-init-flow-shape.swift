
// F6 plan rev 0.2 probes (throwaway): the initialization's shape on the flow engine as it is.
// Appended to Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift (its private helpers).

/// A request link: its worker waits at "<label><value>"; its decision logs "<label> <value>".
private func f6Request(_ label: String, acts: Bool = false) -> FlowLink<FlowProbeMachine> {
    .prepare(label, deadline: nil, runsIn: .completion,
             prepare: { _, value in ProbeRequest(gate: "\(label)\(int(value))", value: int(value), acts: acts) },
             run: probeRun,
             decision: FlowDecision(validate: { _, value in .accept(value) },
                                    apply: { model, value, _ in model.log.append("\(label) \(int(value))"); return value }))
}

/// The commit (OnInitialize's apply) and the end (the waits answered), as plain applies.
private let f6Commit: FlowLink<FlowProbeMachine> = .apply("apply") { model, value in model.committed.append(int(value)); return value }
private let f6End: FlowLink<FlowProbeMachine> = .apply("end") { model, value in model.log.append("end \(int(value))"); return value }

/// The initialization's links: resolvers (request), apply (commit), record (request), loops
/// (request that acts on the host), end. A trigger: no caller, default drain handling.
private func f6InitFlow() -> FlowDefinition<FlowProbeMachine> {
    definition([f6Request("resolvers"), f6Commit, f6Request("record"), f6Request("loops", acts: true), f6End], commitLink: 1)
}

private func f6Report(_ name: String, _ actor: FlowProbeActor) async -> String {
    let committed = await actor.committed
    let log = await actor.log
    let live = await actor.flows.records.count
    let acts = await actor.acts
    #if DEBUG
    let exits = await actor.flows.exitLog
    #else
    let exits = ["(release: no exit log)"]
    #endif
    return "\(name) committed=\(committed) log=\(log) acts=\(acts) liveInstances=\(live) exits=\(exits)"
}

extension FlowEngineRuleTests {
    @Test("F6 Pa: the loops link acts on its host from a trigger flow; on a failed land its act is refused")
    func f6ProbeLoopsAct() async throws {
        for fails in [false, true] {
            let fixture = Fixture()
            let actor = FlowProbeActor([f6InitFlow()], fixture: fixture)
            defer { for g in ["resolvers7", "record7", "loops7"] { fixture.open(g) } }
            await actor.send(.trigger(definition: 0, value: 7))
            for gate in ["resolvers7", "record7"] {
                try #require(await fixture.reach("at " + gate))
                fixture.open(gate)
            }
            try #require(await fixture.reach("at loops7"))
            if fails { actor.board.fail("land failed") }
            fixture.open("loops7")
            #expect(await quiesces(actor))
            print("F6-Pa \(await f6Report(fails ? "failed" : "plain", actor))")
            await actor.send(.end)
        }
    }

    @Test("F6 Pb: a drain ends the trigger flow at its next seam, before or after the commit")
    func f6ProbeDrainEndsTheFlow() async throws {
        for at in ["resolvers7", "record7", "loops7"] {
            let fixture = Fixture()
            let actor = FlowProbeActor([f6InitFlow()], fixture: fixture)
            defer { for g in ["resolvers7", "record7", "loops7"] { fixture.open(g) } }
            await actor.send(.trigger(definition: 0, value: 7))
            for gate in ["resolvers7", "record7", "loops7"] {
                try #require(await fixture.reach("at " + gate))
                if gate == at { await actor.send(.drain) }
                fixture.open(gate)
                if gate == at { break }
            }
            #expect(await quiesces(actor))
            print("F6-Pb drain-at-\(at) \(await f6Report("", actor))")
            await actor.send(.end)
        }
        // A trigger begun on a draining land (#955's "a drain that came first").
        let fixture = Fixture()
        let actor = FlowProbeActor([f6InitFlow()], fixture: fixture)
        await actor.send(.drain)
        await actor.send(.trigger(definition: 0, value: 7))
        #expect(await quiesces(actor))
        print("F6-Pb drain-first \(await f6Report("", actor))")
        await actor.send(.end)
    }

    @Test("F6 Pc: the engine runs two instances of one trigger definition side by side")
    func f6ProbeTwoInstances() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([f6InitFlow()], fixture: fixture)
        defer { for g in ["resolvers7", "resolvers8"] { fixture.open(g) } }
        await actor.send(.hostStep { model, turn in
            let first = model.flowBegin(0, caller: nil, value: 7, &turn).begun
            let second = model.flowBegin(0, caller: nil, value: 8, &turn).begun
            model.log.append("begun \(String(describing: first)) \(String(describing: second)) live \(first.map(model.flowIsLive) ?? false) \(second.map(model.flowIsLive) ?? false)")
        })
        try #require(await fixture.reach("at resolvers7"))
        try #require(await fixture.reach("at resolvers8"))
        print("F6-Pc \(await f6Report("", actor))")
        fixture.open("resolvers7")
        fixture.open("resolvers8")
        await actor.send(.end)
    }
}
