// Tests/SwiftStateTreeTests/ActionHandlerIndexTests.swift
//
// #700 K1b-1, F9: a queued action names its handler by a position in the land's handlers. The
// position is meaningful only in this process, so the type isn't Codable (pinned here, in the
// package: the must-not-compile harness builds an external package, which can't name a package
// type). An index outside the handlers is skipped at apply, with a log, as a missing handler is.

import Foundation
import Testing
@testable import SwiftStateTree

@Payload
struct HandlerIndexCodableControl: ActionPayload {
    typealias Response = HandlerIndexAck
    let n: Int
}

@Payload
struct HandlerIndexAck: ResponsePayload {
    let n: Int
}

@StateNodeBuilder
struct HandlerIndexState: StateNodeProtocol {
    @Sync(.broadcast)
    var applied: [Int] = []

    public init() {}
}

@Suite("A queued action's handler index (#700 K1b-1, F9)")
struct ActionHandlerIndexTests {
    @Test("The index isn't Codable; a Codable type passes the same casts")
    func handlerIndexIsNotCodable() {
        #expect(!(ActionHandlerIndex.self is any Encodable.Type))
        #expect(!(ActionHandlerIndex.self is any Decodable.Type))
        // Positive control: the casts do find a conformance when there is one.
        #expect(HandlerIndexCodableControl.self is any Encodable.Type)
        #expect(HandlerIndexCodableControl.self is any Decodable.Type)
    }

    /// An action queued with an index outside the handlers, on the core (#1090: the actor's
    /// `applyPendingItemForTesting` case, on the differential's twin). Nothing builds such an
    /// index live; the branch is defensive. The twin copies the queued item and its tick applies it.
    @Test("An index outside the land's action handlers is skipped at apply, and isn't recorded; a valid action next to it is",
          arguments: [HandlerIndexOutOfRange.pastTheEnd, .negative])
    func outOfRangeIndexIsSkipped(_ position: HandlerIndexOutOfRange) async throws {
        let definition = Land("handler-index", using: HandlerIndexState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                HandleAction(HandlerIndexCodableControl.self) { state, action, _ in
                    state.applied.append(action.n)
                    return HandlerIndexAck(n: action.n)
                }
            }
        }
        let source = LandKeeper<HandlerIndexState>(
            definition: definition,
            initialState: HandlerIndexState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: "handler-index:\(UUID().uuidString)"
        )
        await source.awaitInitialization()
        let index = ActionHandlerIndex(position.position(handlers: definition.actionHandlers.count))
        await source.appendPendingItemForTesting(.action(LandKeeper<HandlerIndexState>.PendingActionItem(
            sequence: 1_000_000,
            decoded: .value(HandlerIndexCodableControl(n: 7)),
            handlerIndex: index,
            recorded: nil,
            playerID: PlayerID("p1"),
            clientID: ClientID("c1"),
            sessionID: SessionID("s1"),
            heldResolverOutputs: [:],
            resolvedAtTick: 0
        )))
        // Control (Review on #1089): a valid action in the same tick runs and is recorded, so
        // "skipped, not recorded" is told apart from "nothing recorded at all".
        await source.appendPendingItemForTesting(.action(LandKeeper<HandlerIndexState>.PendingActionItem(
            sequence: 1_000_001,
            decoded: .value(HandlerIndexCodableControl(n: 8)),
            handlerIndex: ActionHandlerIndex(0),
            recorded: nil,
            playerID: PlayerID("p1"),
            clientID: ClientID("c1"),
            sessionID: SessionID("s1"),
            heldResolverOutputs: [:],
            resolvedAtTick: 0
        )))
        let harness = KeeperCoreHarness(await source.coreTwinForTesting())
        await harness.start()
        #expect(await harness.differentialRead().model.pendingItems.count == 2, "both items are queued on the core")
        await harness.drive(.tickDue(fold: nil, foldStart: nil))
        await harness.waitForSubmissions()
        let read = await harness.differentialRead()
        #expect(read.model.pendingItems.isEmpty, "the tick took both items")
        #expect(read.model.state.applied == [8], "only the valid action's handler ran")
        #expect(read.failure == nil)
        let frames = await (try #require(await source.getReevaluationRecorder())).getAllFrames()
        let recorded = frames.flatMap { $0.actions.map(\.sequence) }
        #expect(recorded == [1_000_001], "only the valid action is recorded: \(recorded)")
    }
}

extension ActionHandlerIndexTests {
    /// A hand-built item with no index (#1090). Nothing live builds one: the intake takes the
    /// index from the definition. The drain then finds the handler by the value's type.
    @Test("A hand-built item with no index runs the handler its value's type names, and is recorded")
    func itemWithoutAnIndexRunsTheValueTypesHandler() async throws {
        let definition = Land("handler-index", using: HandlerIndexState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                HandleAction(HandlerIndexCodableControl.self) { state, action, _ in
                    state.applied.append(action.n)
                    return HandlerIndexAck(n: action.n)
                }
            }
        }
        let source = LandKeeper<HandlerIndexState>(
            definition: definition,
            initialState: HandlerIndexState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: "handler-index:\(UUID().uuidString)"
        )
        await source.awaitInitialization()
        await source.appendPendingItemForTesting(.action(LandKeeper<HandlerIndexState>.PendingActionItem(
            sequence: 1_000_000,
            decoded: .value(HandlerIndexCodableControl(n: 7)),
            handlerIndex: nil,
            recorded: nil,
            playerID: PlayerID("p1"),
            clientID: ClientID("c1"),
            sessionID: SessionID("s1"),
            heldResolverOutputs: [:],
            resolvedAtTick: 0
        )))
        let harness = KeeperCoreHarness(await source.coreTwinForTesting())
        await harness.start()
        await harness.drive(.tickDue(fold: nil, foldStart: nil))
        await harness.waitForSubmissions()
        let read = await harness.differentialRead()
        #expect(read.model.state.applied == [7])
        let frames = await (try #require(await source.getReevaluationRecorder())).getAllFrames()
        #expect(frames.flatMap { $0.actions.map(\.typeIdentifier) } == [String(describing: HandlerIndexCodableControl.self)])
    }
}

/// An index outside the handlers, on either side.
enum HandlerIndexOutOfRange: Sendable, CustomTestStringConvertible {
    case pastTheEnd
    case negative

    func position(handlers count: Int) -> Int {
        switch self {
        case .pastTheEnd: count
        case .negative: -1
        }
    }

    var testDescription: String {
        switch self {
        case .pastTheEnd: "past the end"
        case .negative: "negative"
        }
    }
}

