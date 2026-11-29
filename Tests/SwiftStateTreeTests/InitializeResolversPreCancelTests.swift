// Tests/SwiftStateTreeTests/InitializeResolversPreCancelTests.swift
//
// #955, Review r2 on #996: OnInitialize's resolvers, called by a task that is already
// cancelled, start no resolver and count nothing as abandoned, with the init deadline on or
// off. The check is OnInitialize's alone (`executeInitializeResolvers`); the other lanes still
// start a cancelled caller's group.

import Foundation
import Logging
import Testing
@testable import SwiftStateTree

/// Holds at its gate until the case ends: a started resolver keeps its group running, so the
/// abandoned gauge stays up under a mutant that starts it.
private final class PreCancelInitExecutor: AnyResolverExecutor, @unchecked Sendable {
    let resolverName = "preCancelInit"
    let gate = WatermarkGate()

    func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput) {
        await gate.enterAndWait()
        return (resolverName, CoreDiffOutput(value: 0))
    }
}

@Suite("OnInitialize's resolvers on a cancelled caller (#955, Review r2 on #996)", .timeLimit(.minutes(1)))
struct InitializeResolversPreCancelTests {
    @Test("A caller cancelled before OnInitialize's resolvers start gets CancellationError, starts no resolver and abandons nothing, with the init deadline off or on", arguments: [Duration.zero, .seconds(60)])
    func cancelledCallerStartsNoResolver(initDeadline: Duration) async {
        let executor = PreCancelInitExecutor()
        defer { executor.gate.release() }
        let metrics = ResolverDeadlineMetrics()
        let counter = LandAbandonmentCounter()
        let landContext = LandContext(
            landID: "init-pre-cancel",
            playerID: PlayerID("system"),
            clientID: ClientID("system"),
            sessionID: SessionID("system"),
            services: LandServices(),
            logger: Logger(label: "test"),
            deviceID: nil,
            metadata: [:],
            emitEventHandler: { _, _ in },
            requestSyncNowHandler: { },
            requestSyncBroadcastOnlyHandler: { }
        )
        let resolverContext = ResolverContext(landContext: landContext, currentState: CoreDiffState())
        // The caller cancels itself, then calls: the cancel lands before the group could start.
        let caller = Task { () -> Result<LandContext, any Error> in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ResolverDeadline.$initOverrideForTesting.withValue(initDeadline) {
                await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                    do {
                        return .success(try await ResolverExecutor.executeInitializeResolvers(
                            executors: [executor],
                            resolverContext: resolverContext,
                            landContext: landContext,
                            abandonment: ResolverAbandonment(kind: .onInitialize, counter: counter, metrics: metrics)
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
            }
        }
        let result = await caller.value
        guard case let .failure(error) = result else {
            Issue.record("a cancelled caller got a result")
            return
        }
        #expect(error is CancellationError, "\(error)")
        // A started group would be counted abandoned as the cancel wins the race, and stays so
        // while its resolver holds the gate.
        let snapshot = metrics.snapshot
        #expect(snapshot.abandoned == 0 && snapshot.abandonedOnInitialize == 0 && snapshot.initTimeouts == 0, "\(snapshot)")
        #expect(counter.count(.onInitialize) == 0)
        // The entry is read only after any started group has ended: the unstructured group may
        // not have reached the gate when the call returns (Review r3 on #996). With no group,
        // the count is 0 already and the wait returns at once.
        executor.gate.release()
        await counter.waitForCount(.onInitialize, 0)
        #expect(!executor.gate.hasEnteredForTesting, "a resolver started for a cancelled caller")
    }
}
