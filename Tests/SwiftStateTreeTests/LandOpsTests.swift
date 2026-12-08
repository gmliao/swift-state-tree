// Tests/SwiftStateTreeTests/LandOpsTests.swift
//
// The land's operations table (#1097 step 3): the keeper runs each handler's entry through
// `LandOps`, built once per keeper from the definition. These tests pin what the erased keeper
// (step 4) must keep: an accepted action writes the state in place, validate and apply run in
// order with the outputs read once, and the table takes the definition's entries as they are.

import Foundation
import Logging
import Synchronization
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct LandOpsState: StateNodeProtocol {
    /// Sixteen slots, allocated once: an action writes one in place.
    @Sync(.serverOnly)
    var slots: [Int] = Array(repeating: 0, count: 16)

    /// The slots' buffer address an action saw before its write and after it.
    @Sync(.serverOnly)
    var addressBefore: Int = 0

    @Sync(.serverOnly)
    var addressAfter: Int = 0

    @Sync(.broadcast)
    var total: Int = 0

    public init() {}
}

@Payload
struct LandOpsAck: ResponsePayload {
    let total: Int
}

@Payload
struct LandOpsWriteAction: ActionPayload {
    typealias Response = LandOpsAck
    let index: Int
    let value: Int
}

@Payload
struct LandOpsProbeAction: ActionPayload {
    typealias Response = LandOpsAck
}

struct LandOpsRefused: Error, Equatable {}

@Payload
struct LandOpsPing: ClientEventPayload {
    let value: Int
}

@Payload
struct LandOpsPong: ClientEventPayload {
    let value: Int
}

/// The slots' buffer address.
private func slotsAddress(_ state: LandOpsState) -> Int {
    state.slots.withUnsafeBufferPointer { Int(bitPattern: $0.baseAddress) }
}

/// A class entry, so its identity can be compared (`===`). Never run.
private final class LandOpsProbeEntry: StagedEntry {
    var declaration: ResolverDeclarationInfo? { nil }
    func prepare<T: StateNodeProtocol>(_ state: T, _ input: any Sendable, _ ctx: ValidateContext) -> [any AnyResolverExecutor] { [] }
    func validateApply<T: StateNodeProtocol>(_ state: inout T, _ input: any Sendable, _ ctx: LandContext) -> EntryRun<(any ResponsePayload)?> {
        .refused(LandOpsRefused())
    }
}

/// What the stage-order entry's closures did, in order.
private final class StageLog: Sendable {
    private let calls = Mutex<[String]>([])
    func note(_ call: String) { calls.withLock { $0.append(call) } }
    var entries: [String] { calls.withLock { $0 } }
}

private func landOpsContext() -> LandContext {
    LandContext(
        landID: "land-ops", playerID: PlayerID("p"), clientID: ClientID("c"), sessionID: SessionID("s"),
        services: LandServices(), logger: Logger(label: "test"), deviceID: nil, metadata: [:],
        emitEventHandler: { _, _ in }, requestSyncNowHandler: {}, requestSyncBroadcastOnlyHandler: {})
}

/// An action entry whose outputs, validate and apply log their calls. validate refuses when the
/// action's value is negative and otherwise plans `value * 10`.
private func stageOrderEntry(_ log: StageLog) -> TypedEntry<LandOpsState, LandOpsWriteAction, Int, Int, LandOpsAck> {
    TypedEntry(
        declaration: nil,
        prepare: nil,
        outputs: { _ in log.note("outputs"); return 7 },
        validate: { _, action, output, _ in
            log.note("validate output=\(output)")
            return action.value < 0 ? .refuse(LandOpsRefused()) : .accept(action.value * 10)
        },
        apply: { state, action, output, plan, _ in
            log.note("apply output=\(output) plan=\(plan)")
            state.slots[action.index] = plan
            state.total += plan
            return LandOpsAck(total: state.total)
        },
        respond: { $0 }
    )
}

private let opsPlayer = PlayerID("p1")
private let opsClient = ClientID("c1")
private let opsSession = SessionID("s1")

private func makeLandOpsDefinition(
    extra: AnyActionHandler<LandOpsState>? = nil,
    event: AnyClientEventHandler<LandOpsState>? = nil
) -> LandDefinition<LandOpsState> {
    // `event` is left unregistered: only `entriesBuiltOnce` passes one, and it runs no input.
    Land("land-ops", using: LandOpsState.self) {
        Rules {
            HandleAction(LandOpsWriteAction.self) { state, action, _ in
                state.addressBefore = slotsAddress(state)
                state.slots[action.index] = action.value
                state.addressAfter = slotsAddress(state)
                state.total += action.value
                return LandOpsAck(total: state.total)
            }
            if let extra { extra }
            if let event { event }
        }
    }
}

@Suite("LandOps: the keeper's handler table (#1097)")
struct LandOpsTests {
    @Test("An accepted action writes the state in place: the slots' buffer isn't copied")
    func bufferIdentity() async throws {
        let keeper = LandKeeper<LandOpsState>(definition: makeLandOpsDefinition(), initialState: LandOpsState(), autoStartLoops: false)
        try await keeper.join(playerID: opsPlayer, clientID: opsClient, sessionID: opsSession)
        func write(_ index: Int, _ value: Int) async throws {
            _ = try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: "LandOpsWriteAction", payload: AnyCodable(LandOpsWriteAction(index: index, value: value))),
                playerID: opsPlayer, clientID: opsClient, sessionID: opsSession
            )
        }
        // The first write may copy the buffer: a value of the state the keeper took before it
        // can still share it. Every later write has the buffer to itself.
        try await write(0, 1)
        let first = await keeper.currentState().addressAfter
        try await write(3, 9)
        let state = await keeper.currentState()
        #expect(state.slots[3] == 9)
        // A copy of the state alive during apply would make the write copy the buffer.
        #expect(state.addressBefore == first)
        #expect(state.addressAfter == state.addressBefore)
    }

    @Test("A refusal reads the outputs once, runs no apply and writes nothing")
    func refusalRunsNoApply() throws {
        let log = StageLog()
        let action = LandOps.Action(actionType: LandOpsWriteAction.self, entry: stageOrderEntry(log))
        var state = LandOpsState()
        let before = state
        #expect(throws: LandOpsRefused()) {
            _ = try action.run(&state, LandOpsWriteAction(index: 2, value: -1), landOpsContext())
        }
        #expect(log.entries == ["outputs", "validate output=7"])
        #expect(state.slots == before.slots)
        #expect(state.total == before.total)
    }

    @Test("An accept reads the outputs once and runs apply once, with the plan validate returned")
    func acceptRunsApplyOnceWithThePlan() throws {
        let log = StageLog()
        let action = LandOps.Action(actionType: LandOpsWriteAction.self, entry: stageOrderEntry(log))
        var state = LandOpsState()
        let response = try action.run(&state, LandOpsWriteAction(index: 2, value: 4), landOpsContext())
        #expect(log.entries == ["outputs", "validate output=7", "apply output=7 plan=40"])
        #expect((response as? LandOpsAck)?.total == 40)
        #expect(state.slots[2] == 40)
    }

    @Test("A value of another type runs no stage: the action is refused as an invalid type")
    func wrongTypeRunsNothing() throws {
        let log = StageLog()
        let action = LandOps.Action(actionType: LandOpsWriteAction.self, entry: stageOrderEntry(log))
        var state = LandOpsState()
        do {
            _ = try action.run(&state, LandOpsProbeAction(), landOpsContext())
            Issue.record("a value of another type was run")
        } catch LandError.invalidActionType {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(log.entries.isEmpty)
    }

    @Test("A client event of another type runs no stage: it is skipped, not refused")
    func eventWrongTypeRunsNothing() throws {
        let log = StageLog()
        let event = LandOps.ClientEvent(eventType: LandOpsPing.self, entry: TypedEntry<LandOpsState, LandOpsPing, Void, Void, Void>(
            validate: { _, _, _, _ in log.note("validate"); return .accept },
            apply: { _, _, _, _, _ in log.note("apply") },
            respond: noResponse
        ))
        var state = LandOpsState()
        // Returns false, with no error: the keeper skips the event and logs it.
        #expect(try event.run(&state, LandOpsPong(value: 1), landOpsContext()) == false)
        #expect(log.entries.isEmpty)
        #expect(try event.run(&state, LandOpsPing(value: 1), landOpsContext()) == true)
        #expect(log.entries == ["validate", "apply"])
    }

    @Test("Two keepers built from one definition hold the definition's entry instances")
    func entriesBuiltOnce() throws {
        let probe = LandOpsProbeEntry()
        var definition = makeLandOpsDefinition(
            extra: AnyActionHandler(type: LandOpsProbeAction.self, responseType: LandOpsAck.self, entry: probe),
            event: AnyClientEventHandler(eventType: LandOpsPing.self, site: nil, entry: probe)
        )
        definition.lifetimeHandlers.onFinalizeEntry = probe
        let first = LandKeeper<LandOpsState>(definition: definition, initialState: LandOpsState(), autoStartLoops: false)
        let second = LandKeeper<LandOpsState>(definition: definition, initialState: LandOpsState(), autoStartLoops: false)
        for keeper in [first, second] {
            let ops = keeper.behavior.ops
            #expect(try #require(ops.action(for: LandOpsProbeAction.self)?.entry as? LandOpsProbeEntry) === probe)
            #expect(try #require(ops.clientEvent(for: LandOpsPing.self)?.entry as? LandOpsProbeEntry) === probe)
            #expect(try #require(ops.onFinalize as? LandOpsProbeEntry) === probe)
        }
        // The table keeps the order of the definition's handlers.
        #expect(first.behavior.ops.actions.map { ObjectIdentifier($0.actionType) }
            == definition.actionHandlers.map { ObjectIdentifier($0.getActionType()) })
    }
}
