// Tests/SwiftStateTreeTests/ReevaluationDrainTests.swift
//
// A reevaluation keeper replays recorded inputs and must not run destroy handlers (DestroyWhenEmpty,
// OnFinalize, AfterFinalize): the record holds no finalize event, so there is nothing to verify
// them against, and their resolvers and AfterFinalize could reach outside services (#826).

import Foundation
import Testing
@testable import SwiftStateTree

// MARK: - State

@StateNodeBuilder
struct ReevalDrainState: StateNodeProtocol {
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

// MARK: - Counter box + global keyed registry

/// Mutable counter that tracks whether destroy-handler code ran.
final class ReevalDrainBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var finalizeBuilderCount = 0
    private(set) var finalizeResolverCount = 0
    private(set) var destroyWhenEmptyExecutorCount = 0
    private(set) var afterFinalizeRan = false

    func incrementFinalizeBuilder() { lock.withLock { finalizeBuilderCount += 1 } }
    func incrementFinalizeResolver() { lock.withLock { finalizeResolverCount += 1 } }
    func incrementDestroyWhenEmptyExecutor() { lock.withLock { destroyWhenEmptyExecutorCount += 1 } }
    func setAfterFinalizeRan() { lock.withLock { afterFinalizeRan = true } }
}

/// Integer-keyed registry so the @PlainData resolver (which must be Codable) can reach a box.
private nonisolated(unsafe) var _drainBoxes: [Int: ReevalDrainBox] = [:]
private nonisolated(unsafe) var _drainBoxNext = 0
private let _drainBoxLock = NSLock()

private func registerBox(_ box: ReevalDrainBox) -> Int {
    _drainBoxLock.withLock {
        let key = _drainBoxNext
        _drainBoxNext += 1
        _drainBoxes[key] = box
        return key
    }
}
private func lookupBox(_ key: Int) -> ReevalDrainBox? {
    _drainBoxLock.withLock { _drainBoxes[key] }
}

// MARK: - Resolver

@PlainData
struct ReevalDrainOutput: ResolverOutput {
    let value: Int
}

/// Increments `box.finalizeResolverCount` when it runs.
@PlainData
struct CountingFinalizeResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = ReevalDrainOutput

    let boxKey: Int

    func resolve(_ deps: NoServices) async throws -> ReevalDrainOutput {
        lookupBox(boxKey)?.incrementFinalizeResolver()
        return ReevalDrainOutput(value: 1)
    }
}

// MARK: - Transport stub

// MARK: - Counting executor for DestroyWhenEmpty resolvers

private final class CountingResolverExecutor: AnyResolverExecutor, @unchecked Sendable {
    private let box: ReevalDrainBox
    let resolverName: String = "CountingResolverExecutor"

    init(box: ReevalDrainBox) { self.box = box }

    func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput) {
        box.incrementDestroyWhenEmptyExecutor()
        return ("countingOutput", ReevalDrainOutput(value: 0))
    }
}

// MARK: - Helpers

private func makeReevalDrainDefinition(box: ReevalDrainBox) -> LandDefinition<ReevalDrainState> {
    let key = registerBox(box)
    var definition = Land("reeval-drain", using: ReevalDrainState.self) {
        Rules {
            OnJoin { state, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
        }
        Lifetime {
            DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
                state.log.append("destroyWhenEmpty")
            }
            OnFinalize(resolvers: { _, _ in
                box.incrementFinalizeBuilder()
                return CountingFinalizeResolver(boxKey: key)
            }) { state, _, _ in
                state.log.append("finalize")
            }
            AfterFinalize { _, _ in
                box.setAfterFinalizeRan()
            }
        }
    }
    definition.lifetimeHandlers.onDestroyWhenEmptyResolverExecutors = [CountingResolverExecutor(box: box)]
    return definition
}

private func makeLiveKeeper(
    definition: LandDefinition<ReevalDrainState>
) -> LandKeeper<ReevalDrainState> {
    LandKeeper<ReevalDrainState>(
        definition: definition,
        initialState: ReevalDrainState(),
        mode: .live,
        autoStartLoops: false,
        landID: "reeval-drain:live"
    )
}

// MARK: - Tests

@Suite("A live keeper's forced shutdown runs its destroy handlers (#826)", .timeLimit(.minutes(1)))
struct ReevaluationDrainTests {

    @Test("Live keeper: forced shutdown runs all destroy handlers")
    func liveDrainStillRunsLandCode() async throws {
        let box = ReevalDrainBox()
        let definition = makeReevalDrainDefinition(box: box)
        let keeper = makeLiveKeeper(definition: definition)

        await keeper.awaitInitialization()
        await keeper.forceShutdown()

        let log = await keeper.currentState().log
        #expect(box.finalizeBuilderCount == 1, "OnFinalize resolver builder must run on a live keeper forced shutdown")
        #expect(box.finalizeResolverCount == 1, "OnFinalize resolver must run on a live keeper forced shutdown")
        #expect(box.destroyWhenEmptyExecutorCount == 1, "DestroyWhenEmpty resolver executor must run on a live keeper forced shutdown")
        #expect(box.afterFinalizeRan, "AfterFinalize must run on a live keeper forced shutdown")
        #expect(log.contains("finalize"), "OnFinalize handler must append 'finalize' on a live keeper forced shutdown")
        #expect(log.contains("destroyWhenEmpty"), "DestroyWhenEmpty handler also runs on a live keeper forced shutdown")
    }
}
