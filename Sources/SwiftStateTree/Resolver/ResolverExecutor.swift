import Foundation
import Logging

/// Protocol for type-erased resolver execution
///
/// This allows storing resolver execution closures in a type-safe way.
public protocol AnyResolverExecutor: Sendable {
    func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput)
    /// The name errors use: the resolver's base type name, without generic arguments.
    var resolverName: String { get }
}

extension AnyResolverExecutor {
    public var resolverName: String {
        // ResolverExecutorWrapper<SomeResolver> -> SomeResolver
        let typeName = String(describing: type(of: self))
        if let genericStart = typeName.range(of: "<"),
           let genericEnd = typeName.range(of: ">", options: .backwards, range: genericStart.upperBound..<typeName.endIndex) {
            return ResolverExecutor.baseTypeName(String(typeName[genericStart.upperBound..<genericEnd.lowerBound]))
        }
        return typeName
    }
}

/// Type-erased wrapper for a specific resolver type
public struct ResolverExecutorWrapper<R: ContextResolver>: AnyResolverExecutor {
    public func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput) {
        let output = try await R.resolve(ctx: ctx)
        return (outputName, output)
    }
}

extension ResolverExecutorWrapper: ResolverOutputNaming {
    /// The full type name converted, generic arguments included, as the output has always been
    /// stored under.
    package var outputName: String {
        ResolverExecutor.convertResolverTypeToPropertyName(String(describing: R.self))
    }
}

/// Utility for executing resolvers in parallel and populating LandContext with outputs.
///
/// This module handles the parallel execution of all declared resolvers before
/// a handler runs, ensuring all resolver outputs are available
/// synchronously in the handler.
public enum ResolverExecutor {
    /// Execute multiple resolvers in parallel and populate the context with outputs.
    ///
    /// - Parameters:
    ///   - executors: Array of type-erased resolver executors
    ///   - resolverContext: The context to pass to each resolver
    ///   - landContext: The LandContext to populate with resolver outputs
    /// - Returns: Updated LandContext with all resolver outputs populated
    /// - Throws: `ResolverExecutionError` if any resolver fails, containing information about which resolver failed and why,
    ///   or `.timedOut` if the group runs past `ResolverDeadline` (`RESOLVER_TIMEOUT_MS`, #104)
    ///
    /// **Deadline**: a group still running at the deadline is cancelled and the call throws
    /// `.timedOut`. A resolver that ignores cancellation keeps running, and so do its external
    /// effects: a retry of the join or action runs it again, so a resolver with side effects must
    /// be idempotent (at-least-once).
    ///
    /// **Error Handling**:
    /// - If any resolver throws an error, all remaining resolvers are cancelled
    /// - The error is wrapped in `ResolverExecutionError` with the resolver name for better diagnostics
    /// - Example: If `ProductInfoResolver` fails with "product not found", the error will be:
    ///   `ResolverExecutionError.resolverFailed(name: "ProductInfoResolver", error: ResolverError.dataLoadFailed("product not found"))`
    public static func executeResolvers(
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext
    ) async throws -> LandContext {
        // No land owns this group: an abandonment moves only the generic gauge.
        try await executeResolvers(
            executors: executors,
            resolverContext: resolverContext,
            landContext: landContext,
            abandonment: ResolverAbandonment(kind: nil, counter: nil, metrics: ResolverDeadline.metrics)
        )
    }

    /// `executeResolvers` for a land's group: `abandonment` learns when the caller stops
    /// waiting while the group still runs (the deadline, or a cancellation), and when that group
    /// ends; it keeps the gauges and the land's per-kind count (#364).
    package static func executeResolvers(
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext,
        abandonment: ResolverAbandonment
    ) async throws -> LandContext {
        guard !executors.isEmpty, let deadline = ResolverDeadline.current(for: abandonment.kind) else {
            return try await runGroup(executors: executors, resolverContext: resolverContext, landContext: landContext, race: nil)
        }
        return try await runWithDeadline(deadline, executors: executors, resolverContext: resolverContext, landContext: landContext, abandonment: abandonment) {
            $0.noteTimedOut()
        }
    }

    /// `executeResolvers` with the OnInitialize deadline (`RESOLVER_INIT_TIMEOUT_MS`, #104).
    /// Every join, leave and action awaits the initialization, so a stuck OnInitialize resolver
    /// would hold them all; a timeout fails the land's initialization instead.
    ///
    /// With the deadline off the group still runs in the race, with no timer: a land that fails
    /// during the resolvers cancels them (#955), and the call must return then even if a
    /// resolver ignores the cancellation. Only the abandoned gauges can move, never a timeout.
    /// A call with resolvers, already cancelled, throws `CancellationError` before any resolver
    /// starts.
    package static func executeInitializeResolvers(
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext,
        abandonment: ResolverAbandonment
    ) async throws -> LandContext {
        guard !executors.isEmpty else {
            return try await runGroup(executors: executors, resolverContext: resolverContext, landContext: landContext, race: nil)
        }
        // An initialization cancelled before this point (a land failure that cancelled the run's
        // task after its driver started it, #955) starts no resolver, and nothing is abandoned.
        // Best effort: a cancel that lands after this check, before the race creates the group's
        // task, still starts the group; the race answers at once, and only a resolver that ignores
        // the cancel runs on (Review r3 on #996). The other lanes don't check here: on a
        // deadline-on lane a cancelled caller still starts its group and counts it as abandoned
        // until it ends; with `RESOLVER_TIMEOUT_MS=0`, and on the destroy lane, the group runs
        // through `runGroup` and nothing is counted.
        try Task.checkCancellation()
        return try await runWithDeadline(ResolverDeadline.currentInit, executors: executors, resolverContext: resolverContext, landContext: landContext, abandonment: abandonment) {
            $0.noteInitTimedOut()
        }
    }

    /// `executeResolvers` without the deadline, for the destroy handlers' resolvers
    /// (OnDestroyWhenEmpty, OnFinalize, #104). They run on the destroy path, outside every
    /// player's queue, and a cut-off one would leave its handler without its output (the data
    /// for a final save, for example): the handler still runs, with `ctx.resolverFailure` (#593 (a)).
    package static func executeResolversWithoutDeadline(
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext
    ) async throws -> LandContext {
        try await runGroup(executors: executors, resolverContext: resolverContext, landContext: landContext, race: nil)
    }

    /// Races the group against `deadline` (#104); a nil deadline arms no timer, and only the
    /// caller's cancellation ends the race early (#955). The race returns at the deadline even
    /// if a resolver ignores cancellation: a task group waits for its children, so the group runs in
    /// an unstructured task the race doesn't wait for. A late result is dropped; the race writes
    /// no keeper state, so nothing changes when the abandoned task ends.
    ///
    /// The deadline bounds resolvers, not the scheduling of the task that delivers the group's
    /// result: when it passes with no resolver still running, the group's own result (its
    /// output or a resolver's error) wins, and no timeout is counted (#448).
    ///
    /// Cancelling the caller cancels the group, and the call throws `CancellationError` at once,
    /// even if a resolver ignores the cancellation: the group then counts as abandoned (not as a
    /// timeout) until its task ends.
    ///
    /// Every abandoned gauge moves through `abandonment`'s transitions: up when the deadline or
    /// the cancellation wins the race, down when the group's task ends (#364).
    private static func runWithDeadline(
        _ deadline: Duration?,
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext,
        abandonment: ResolverAbandonment,
        countTimeout: @escaping @Sendable (ResolverDeadlineMetrics) -> Void
    ) async throws -> LandContext {
        let metrics = ResolverDeadline.metrics
        // Read here: the cancellation handler runs in the canceller's context, not this task's.
        let groupEnded = ResolverDeadline.abandonedGroupEndedForTesting
        let leakLogger = ResolverDeadline.leakLoggerForTesting ?? Self.leakLogger
        let race = ResolverDeadlineRace(names: executors.map(extractResolverName))
        let work = Task {
            try await runGroup(executors: executors, resolverContext: resolverContext, landContext: landContext, race: race)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ResolverDeadline.beforeRaceWaitForTesting?()
                race.install(continuation)
                Task {
                    let result = await work.result
                    await ResolverDeadline.beforeResultDeliveryForTesting?()
                    race.settle(result)
                }
                guard let deadline else { return }
                let timer = Task {
                    // A cancelled sleep: the group settled first.
                    guard (try? await safeTaskSleep(for: deadline)) != nil else { return }
                    await ResolverDeadline.deadlinePassedForTesting?()
                    let stillRunning = race.stillRunning
                    guard !stillRunning.isEmpty else {
                        // Every resolver has finished, and the task delivering the group's
                        // result hasn't settled the race yet (#448). What's left is the group's
                        // merge, which runs no resolver code, so the wait is bounded: the group's
                        // own result wins, and no timeout is counted.
                        race.settle(await work.result)
                        return
                    }
                    let timedOut = ResolverExecutionError.timedOut(names: stillRunning, after: deadline)
                    guard race.settle(.failure(timedOut), onWin: {
                        countTimeout(metrics)
                        abandonment.noteBegan(stillRunning: stillRunning)
                    }) else { return }
                    work.cancel()
                    logLeak(leakLogger, abandonment, stillRunning: stillRunning, reason: "its deadline (\(deadline)) passed")
                    // The abandoned gauges come down when the group's task ends, which a
                    // resolver that ignores cancellation may never let happen.
                    _ = await work.result
                    await groupEnded?()
                    abandonment.noteEnded()
                }
                race.setTimer(timer)
            }
        } onCancel: {
            // Settled before the group is cancelled: a group that honours the cancellation
            // would otherwise finish first, with its resolver's error instead.
            // Abandoned, not timed out: no timeout is counted.
            // Read before `settle` takes the race's lock (its `onWin` runs under it).
            let stillRunning = race.stillRunning
            let won = race.settle(.failure(CancellationError()), onWin: {
                abandonment.noteBegan(stillRunning: stillRunning)
            })
            work.cancel()
            guard won else { return }
            logLeak(leakLogger, abandonment, stillRunning: stillRunning, reason: "its caller was cancelled")
            // Created after `settle` returned, so the end can't be counted before the begin.
            Task {
                _ = await work.result
                await groupEnded?()
                abandonment.noteEnded()
            }
        }
    }

    private static let leakLogger = Logger(label: "com.swiftstatetree.resolver-leak")

    /// One warning when a group's caller stops waiting while resolvers still run (#364): the
    /// group's kind and the resolvers' names. Swift cancellation is cooperative, so a resolver
    /// that ignores it keeps running, with its external effects; the per-kind `abandoned*` gauges
    /// count the group until its task ends. Logged outside every abandonment lock.
    private static func logLeak(_ logger: Logger, _ abandonment: ResolverAbandonment, stillRunning: [String], reason: String) {
        // The counted kind, as the gauge moved, not the declared one (a merged join group).
        let kind = abandonment.countedKindForLog?.rawValue ?? "unowned"
        logger.warning(
            "Resolver group abandoned while still running: \(stillRunning.joined(separator: ", ")) (\(kind)); \(reason). A resolver must honour cancellation (await cancellation-aware APIs, check Task.isCancelled).",
            metadata: [
                "kind": .string(kind),
                "resolvers": .string(stillRunning.joined(separator: ",")),
            ]
        )
    }

    /// Test hook: called with a resolver's property name once the group has collected its
    /// output, so a test can order a sibling's failure after it without timing.
    @TaskLocal package static var outputCollectedForTesting: (@Sendable (String) -> Void)?

    private static func runGroup(
        executors: [any AnyResolverExecutor],
        resolverContext: ResolverContext,
        landContext: LandContext,
        race: ResolverDeadlineRace?
    ) async throws -> LandContext {
        var updatedContext = landContext

        // Execute all resolvers in parallel using TaskGroup
        // We use a custom error type to capture which resolver failed
        try await withThrowingTaskGroup(of: (resolver: String, name: String, output: any ResolverOutput).self) { group in
            for executor in executors {
                group.addTask {
                    let resolverName = extractResolverName(from: executor)
                    defer { race?.resolverFinished(resolverName) }
                    do {
                        let (name, output) = try await executor.execute(ctx: resolverContext)
                        return (resolverName, name, output)
                    } catch {
                        // Wrap error with resolver name for better diagnostics
                        throw ResolverExecutionError.resolverFailed(name: resolverName, underlyingError: error)
                    }
                }
            }

            // Collect all results
            // If any resolver throws, the error will be propagated and remaining tasks cancelled
            // Two outputs under one name fail the group: which one a handler would read would
            // depend on completion order. Registration refuses the built-in cases early; this
            // catches an executor it can't name (a custom `AnyResolverExecutor`).
            let outputCollected = outputCollectedForTesting
            var collectedFrom: [String: String] = [:]
            for try await (resolverName, propertyName, output) in group {
                if let first = collectedFrom[propertyName] {
                    throw ResolverExecutionError.duplicateOutput(name: propertyName, resolvers: [first, resolverName])
                }
                collectedFrom[propertyName] = resolverName
                updatedContext.setResolverOutput(output, forPropertyName: propertyName)
                outputCollected?(propertyName)
            }
        }

        return updatedContext
    }

    /// Create a resolver executor for a specific resolver type
    ///
    /// - Parameter resolverType: The resolver type
    /// - Returns: A type-erased executor that can execute the resolver
    public static func createExecutor<R: ContextResolver>(for resolverType: R.Type) -> any AnyResolverExecutor {
        return ResolverExecutorWrapper<R>()
    }

    /// Convert a resolver type name to the name its output is recorded under
    ///
    /// Examples:
    /// - "ProductInfoResolver" -> "productInfo"
    /// - "UserProfileResolver" -> "userProfile"
    /// - "ShopConfigResolver" -> "shopConfig"
    public static func convertResolverTypeToPropertyName(_ typeName: String) -> String {
        var name = typeName
        
        // Remove "Resolver" suffix if present
        if name.hasSuffix("Resolver") {
            name = String(name.dropLast(8))
        }
        
        // Convert to camelCase (e.g., "ProductInfo" -> "productInfo")
        guard !name.isEmpty else { return name }
        
        let firstChar = name.first!.lowercased()
        let rest = String(name.dropFirst())
        
        return firstChar + rest
    }
    
    /// Extract resolver name from executor for error reporting
    private static func extractResolverName(from executor: any AnyResolverExecutor) -> String {
        executor.resolverName
    }
}
