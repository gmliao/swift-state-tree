// Tests/SwiftStateTreeTests/IntakeAfterLeaveCoreProbeTests.swift
//
// PROBE (#1055, not for merge), on 4d-5 PR C's probe head: the core path's window on a tick
// land. A live keeper on the core forwards `submitAction` and `handleClientEvent` to its facade,
// whose `ensureInitialized` is a `.awaitInitialized` call (`callNoted`, a continuation), even
// after the land initialized. Its reply resumes the caller's continuation, and the caller then
// waits for the executor its core holds.
//
// The probe adds no await. It uses the core's own synchronous test hook at the resume
// (`TurnCore.onResumeForTesting`, called in `drainProducts` right before `waiter.resume`, on the
// core's executor): once armed, it sends a `.leave` for the sender there. That stands for work
// already queued on the executor when the reply lands. The caller then resumes into
// `.admitAction` / `.admitClientEvent` and reaches the intake after the leave.
//
// Each expectation states the fixed behavior, so on this head a failing `total == 0` is the gap.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns

@StateNodeBuilder
struct CoreProbeState: StateNodeProtocol {
    @Sync(.broadcast)
    var total: Int = 0
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@Payload
struct CoreProbeAction: ActionPayload {
    typealias Response = CoreProbeAck
    let amount: Int
}

@Payload
struct CoreProbeAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct CoreProbeEvent: ClientEventPayload {
    let amount: Int
}

private func makeCoreProbeDefinition() -> LandDefinition<CoreProbeState> {
    Land("intake-after-leave-core", using: CoreProbeState.self) {
        ClientEvents {
            Register(CoreProbeEvent.self)
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
        Rules {
            OnJoin { state, _ in state.log.append("join") }
            OnLeave { state, _ in state.log.append("leave") }
            HandleAction(CoreProbeAction.self) { state, action, _ in
                state.total += action.amount
                state.log.append("action")
                return CoreProbeAck(ok: true)
            }
            HandleEvent(CoreProbeEvent.self) { state, event, _ in
                state.total += event.amount
                state.log.append("event")
            }
        }
    }
}

private let c1 = ClientID("c1"), s1 = SessionID("s1")

/// What the armed resume hook saw, read after the call returned.
final class CoreProbeResumeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var fired: [String] = []
    func append(_ line: String) { lock.lock(); fired.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return fired }
}

extension LiveLandTurns {
    /// Arms the core's resume hook once: at the next resumed caller, on the executor and before
    /// the caller runs, it sends `.leave` for `who` and records whether the entry is gone.
    func armLeaveAtNextResumeForProbe(_ who: KeeperCaller, log: CoreProbeResumeLog) {
        var armed = true
        core.onResumeForTesting = { [unowned self] id in
            guard armed else { return }
            armed = false
            self.assumeIsolated { turns in // lint-allow: turns-isolated: probe, the hook runs on the core's executor
                turns.sendNoted(.leave(who))
                let entryGone = turns.core.read { $0.players[who.playerID] == nil }
                log.append("resume \(id): leave sent; entry gone inside the hook (false: queued in the batch): \(entryGone)")
            }
        }
    }

    func disarmResumeHookForProbe() { core.onResumeForTesting = nil }
}

enum CoreProbeInput: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case action
    case clientEvent
    var testDescription: String { rawValue }
}

@Suite("PROBE #1055: the core path's .awaitInitialized window on a tick land")
struct IntakeAfterLeaveCoreProbeTests {
    @Test("PROBE #1055 core: a tick land's input whose sender leaves while the facade's .awaitInitialized reply resumes it isn't applied",
          arguments: CoreProbeInput.allCases, [false, true])
    func coreAwaitInitializedWindow(_ input: CoreProbeInput, leaves: Bool) async throws {
        // A player ID per case: the cases run in parallel, and the intake record is keyed by it.
        let p1 = PlayerID("p1-\(input.rawValue)-\(leaves)")
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<CoreProbeState>(
                definition: makeCoreProbeDefinition(),
                initialState: CoreProbeState(),
                autoStartLoops: false
            )
        }
        let turns = try #require(keeper.liveTurns, "control: the keeper is on the core path")
        await keeper.awaitInitialization()
        // A tick land's join may wait for a tick: step ticks while it runs (bounded by a count).
        let joined = CoreProbeResumeLog()
        let joining = Task {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            joined.append("joined")
        }
        for _ in 0..<50 where joined.lines.isEmpty {
            await keeper.stepTickOnce()
        }
        try await joining.value
        await keeper.stepTickOnce()
        #expect(await keeper.entrySession(for: p1) != nil, "control: the sender is a member when it submits")

        let log = CoreProbeResumeLog()
        if leaves {
            await turns.armLeaveAtNextResumeForProbe(KeeperCaller(playerID: p1, clientID: c1, sessionID: s1), log: log)
        }
        var thrown: String?
        do {
            switch input {
            case .action:
                let envelope = ActionEnvelope(typeIdentifier: String(describing: CoreProbeAction.self),
                                              payload: AnyCodable(CoreProbeAction(amount: 7)))
                _ = try await keeper.submitAction(envelope, playerID: p1, clientID: c1, sessionID: s1)
            case .clientEvent:
                try await keeper.handleClientEvent(AnyClientEvent(CoreProbeEvent(amount: 7)), playerID: p1, clientID: c1, sessionID: s1)
            }
        } catch {
            thrown = "\(error)"
        }
        await turns.disarmResumeHookForProbe()
        let entryAfterCall = await keeper.entrySession(for: p1)
        await keeper.stepTickOnce()
        let state = await keeper.currentState()
        // The discriminator: what the input's intake saw. The join's own check isn't the intake,
        // so the record holds only the input's: "noEntry" means the leave overtook the intake (the
        // #1055 gap); "entry" means the intake admitted a member and the leave came after it.
        let intakeSaw = IntakeProbe1055.seen(p1.rawValue)
        print("#1055 core probe \(input.rawValue) leaves=\(leaves): intakeSaw=\(intakeSaw) total=\(state.total) log=\(state.log)"
              + " thrown=\(thrown ?? "nil") entryAfterCall=\(String(describing: entryAfterCall)) hook=\(log.lines)")
        #expect(intakeSaw.count == 1, "control: one intake check for the input")
        if leaves {
            #expect(log.lines.count == 1, "control: the hook fired once, at the .awaitInitialized resume")
            #expect(entryAfterCall == nil, "control: the leave removed the entry")
            #expect(state.total == 0, "the input was applied after its sender's leave")
        } else {
            #expect(state.total == 7, "control: a member's input is applied")
        }
        await keeper.forceShutdown()
    }
}
