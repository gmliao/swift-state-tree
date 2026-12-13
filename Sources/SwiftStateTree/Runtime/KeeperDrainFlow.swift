// The keeper's drain as a flow (#1335 F5a; plan `Notes/plans/2026-12-12-f5-drain-onto-the-flow.md`
// §3.2): the host's teardown, a live keeper's only drain since F5c (the reevaluation keeper's
// actor drain stays, #612).
//
// The host begins it (`flowBeginTeardown`) once no tick is in flight: in `.drainStart`'s step, or
// at the tick record's step when a tick was in flight (`teardownOwedAfterTick`). Its links carry
// the drain's segments: the begin's drops and the initialization gate, the failure notice, one
// request per destroy handler, AfterFinalize, the transport's notice and `drainFinished`. The
// host's half of the end (the released stand-in, the stop callers, the core's end) runs in
// `drainEnded`, once the instance is gone (`drainFlowEndIfDone`).

import Foundation
import SwiftStateTurns

extension KeeperBehavior {
    /// Declares the drain flow (F5a), the host's one teardown. Called with the behavior's store
    /// and reads set, as `declareJoinFlow`: the link bodies capture this copy.
    mutating func declareDrainFlow() {
        drainFlowIndex = flowDefinitions.count
        flowDefinitions.append(KeeperModel.drainFlowDefinition(self))
    }
}

// MARK: - The flow's values

/// Why the drain began: a land failure carries it, and the failure notice link tells the port.
/// A stop's or the empty-room timer's drain carries none.
@PlainData
struct KeeperDrainFlowStart: FlowValue {
    let failure: LandFailure?
}

/// What every link after the begin carries.
@PlainData
struct KeeperDrainProgress: FlowValue {
    let failure: LandFailure?
    /// The destroy handlers run: false on a land whose initialization failed (#104) or never
    /// applied OnInitialize (#946). A re-evaluation keeper has no core, so no flow.
    let runsHandlers: Bool
}

/// A destroy handler's request. Its link files one only when the handler runs (declared, and the
/// land's gate lets it); otherwise the link passes its progress on (#1417).
@PlainData
struct KeeperDrainHandlerAsk: FlowValue {
    let progress: KeeperDrainProgress
}

/// A destroy handler's resolvers' result. `outputs` nil with no `failure`: the handler doesn't
/// run (the worker no longer returns it: a link with nothing to run passes on, #1417). With a `failure`, the handler runs with no outputs and `ctx.resolverFailure` (#593 (a)).
@PlainData
struct KeeperDrainHandlerResolved: FlowValue {
    let progress: KeeperDrainProgress
    let outputs: [String: HeldResolverOutput]?
    let failure: ResolverFailure?
}

/// AfterFinalize's worker input: its step and the scope the prepare opened, which the run closes.
struct KeeperDrainAfterFinalizePayload: Sendable {
    let step: KeeperAfterFinalizeStep
    let scoped: LandContext
    let scope: StepScope
}

/// The transport notice's ports: the one the begin captured, and one `setTransport` bound since
/// that differs from it (#698), each told once.
struct KeeperDrainNotifyPayload: Sendable {
    let captured: (any LandKeeperTransport)?
    let later: (any LandKeeperTransport)?
}

// MARK: - The definition

extension KeeperModel {
    static func drainFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        flow("drain", trigger: KeeperDrainFlowStart.self)
            .apply("begin", yields: KeeperDrainProgress.self) { m, frame, start in
                KeeperModel.drainFlowFramework(onFailedLand: frame.side.failure != nil) { m.drainFlowBegin(behavior, &frame, start) }
            }
            // A port call is a request, never a link body (rule 6). Only a failure start makes it;
            // without one the link passes its progress on (#1417). Each link's `passingOn` reads
            // the progress and the behavior's fixed fields, never the side.
            .prepare("failureNotice", resolving: KeeperDrainProgress.self, yields: KeeperDrainProgress.self,
                     carrying: Optional<any LandKeeperTransport>.self,
                     passingOn: { _, progress in progress.failure == nil ? progress : nil }) { _, frame, progress in
                FlowAsk(progress, payload: frame.side.teardownPort)
            } run: { progress, port, _ in
                if let failure = progress.failure { await port?.landDidFail(failure) }
                return progress
            } validate: { _, _, _ in .accept(()) } apply: { _, _, progress, _ in progress }
            .prepare("onDestroyWhenEmpty", resolving: KeeperDrainHandlerResolved.self, yields: KeeperDrainProgress.self,
                     carrying: KeeperDestroyHandlerStep.self,
                     passingOn: { _, progress in KeeperModel.drainFlowRuns(behavior, .onDestroyWhenEmpty, progress) ? nil : progress },
                     resolvedInTurn: { _, progress in KeeperModel.drainFlowResolvedWithoutResolvers(behavior, .onDestroyWhenEmpty, progress) }) { m, frame, progress in
                m.drainFlowHandlerAsk(behavior, frame, .onDestroyWhenEmpty, progress)
            } run: { ask, step, _ in
                await KeeperModel.drainFlowRunHandlerResolvers(ask, step)
            } validate: { _, _, _ in .accept(()) } apply: { m, frame, resolved, _ in
                m.drainFlowApplyHandler(behavior, &frame, .onDestroyWhenEmpty, resolved)
            }
            .prepare("onFinalize", resolving: KeeperDrainHandlerResolved.self, yields: KeeperDrainProgress.self,
                     carrying: KeeperDestroyHandlerStep.self,
                     passingOn: { _, progress in KeeperModel.drainFlowRuns(behavior, .onFinalize, progress) ? nil : progress },
                     resolvedInTurn: { _, progress in KeeperModel.drainFlowResolvedWithoutResolvers(behavior, .onFinalize, progress) }) { m, frame, progress in
                // Built from the State the handler will see: OnDestroyWhenEmpty's write is in.
                m.drainFlowHandlerAsk(behavior, frame, .onFinalize, progress)
            } run: { ask, step, _ in
                await KeeperModel.drainFlowRunHandlerResolvers(ask, step)
            } validate: { _, _, _ in .accept(()) } apply: { m, frame, resolved, _ in
                m.drainFlowApplyHandler(behavior, &frame, .onFinalize, resolved)
            }
            .prepare("afterFinalize", resolving: KeeperDrainProgress.self, yields: KeeperDrainProgress.self,
                     carrying: KeeperDrainAfterFinalizePayload.self,
                     passingOn: { _, progress in KeeperModel.drainFlowRuns(behavior, .afterFinalize, progress) ? nil : progress }) { m, frame, progress in
                FlowAsk(progress, payload: m.drainFlowAfterFinalizePayload(behavior, frame, progress))
            } run: { progress, payload, _ in
                await payload.step.handler(payload.step.snapshot, payload.scoped)
                payload.scope.close()
                return progress
            } validate: { _, _, _ in .accept(()) } apply: { _, _, progress, _ in progress }
            .prepare("notify", resolving: KeeperDrainProgress.self, yields: KeeperDrainProgress.self,
                     carrying: KeeperDrainNotifyPayload.self) { _, frame, progress in
                FlowAsk(progress, payload: KeeperModel.drainFlowNotifyPayload(frame.side))
            } run: { progress, ports, _ in
                if let error = behavior.flowReads?.drainLinkFailureForTesting?("notify") { throw error }
                await ports.captured?.onLandDestroyed()
                await ports.later?.onLandDestroyed()
                return progress
            } validate: { _, _, _ in .accept(()) } apply: { _, _, progress, _ in progress }
            .apply("end", yields: KeeperDrainProgress.self) { m, frame, progress in
                KeeperModel.drainFlowFramework(onFailedLand: frame.side.failure != nil) {
                    frame.withSideAndOutputs { side, outputs in m.drainFinished(behavior, &side, &outputs) }
                }
                // The transport goes with its last call (#346): the side keeps no port past the end.
                frame.side.teardownPort = nil
                frame.side.failureClosedPort = nil
                frame.side.teardownRandom = nil
                return progress
            }
            // The teardown passes every drain seam, so this exit has no path; nobody is answered.
            .onDrain { _, _ in .refused(LandInputRejection.landClosed) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .teardown()
            .end().definition
    }
}

// MARK: - The links' bodies

extension KeeperModel {
    /// A teardown link's framework part on a failed land (F5-core rule b, D27): run as the
    /// engine's part 3, so a land handler entered from it traps in debug builds. The destroy
    /// handlers are the land's cleanup callback and run outside it (`drainFlowApplyHandler`).
    static func drainFlowFramework<R>(onFailedLand failed: Bool, _ body: () -> R) -> R {
        failed ? FlowTripwire.committing(body) : body()
    }

    /// The begin (the reevaluation drain's `drainAfterTicks`, after the host dropped the flow items): the
    /// pending inputs are dropped, the port and the drain's one detached generator are kept for
    /// the later links, and the initialization's gate decides whether the destroy handlers run.
    mutating func drainFlowBegin(_ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ start: KeeperDrainFlowStart) -> KeeperDrainProgress {
        dropPendingInputs(behavior, &frame.side, reason: "drain")
        destroyHandlersStarted = true
        // #698: the port the land is bound to now; `notify` tells it, and a later one too. A
        // failure start keeps the port its failure captured (`startFailureTeardownIfNeeded`).
        if start.failure == nil {
            frame.side.teardownPort = frame.side.attachedTransport ?? frame.side.sharedBoundRequester.port
        }
        // OnDestroyWhenEmpty, OnFinalize and AfterFinalize continue one sequence.
        frame.side.teardownRandom = detachedRandom(behavior)
        let stateIsSetUp = initializationApplied || behavior.ops.initialize == nil
        return KeeperDrainProgress(failure: start.failure, runsHandlers: initializationFailure == nil && stateIsSetUp && behavior.config.mode == .live)
    }

    /// Whether a destroy handler's link asks for its resolvers: the land declares the handler and
    /// the gate lets the handlers run. Else the link passes its progress on (#1417). Read from the
    /// progress and the behavior's fixed fields alone, so replay makes the same decision.
    static func drainFlowRuns(_ behavior: KeeperBehavior, _ kind: KeeperDestroyHandlerKind, _ progress: KeeperDrainProgress) -> Bool {
        guard progress.runsHandlers else { return false }
        switch kind {
        case .onDestroyWhenEmpty: return behavior.ops.onDestroyWhenEmpty != nil
        case .onFinalize: return behavior.ops.onFinalize != nil
        case .afterFinalize: return behavior.ops.afterFinalize != nil
        }
    }

    /// A destroy handler's resolved value when it declares no resolvers (#1424): the link files no
    /// request, and its apply runs the handler in this entry. Read from the behavior's fixed fields
    /// alone, so replay makes the same decision. An OnFinalize that declares resolvers but builds
    /// none this time still asks: that is decided from the State, in the frame.
    static func drainFlowResolvedWithoutResolvers(
        _ behavior: KeeperBehavior, _ kind: KeeperDestroyHandlerKind, _ progress: KeeperDrainProgress
    ) -> KeeperDrainHandlerResolved? {
        let declaresResolvers: Bool
        switch kind {
        case .onDestroyWhenEmpty: declaresResolvers = !behavior.ops.onDestroyWhenEmptyResolverExecutors.isEmpty
        case .onFinalize: declaresResolvers = behavior.ops.onFinalize?.declaration != nil
        case .afterFinalize: return nil
        }
        return declaresResolvers ? nil : KeeperDrainHandlerResolved(progress: progress, outputs: [:], failure: nil)
    }

    /// A destroy handler's request: its resolvers, built from the State it will see. Only a link
    /// whose `drainFlowRuns` holds gets here; the begin sets `teardownRandom` for every drain.
    func drainFlowHandlerAsk(
        _ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ kind: KeeperDestroyHandlerKind, _ progress: KeeperDrainProgress
    ) -> FlowAsk<KeeperDrainHandlerAsk, KeeperDestroyHandlerStep> {
        let side = frame.side
        guard let random = side.teardownRandom else {
            fatalError("drain flow: \(kind.name) asks for its resolvers with no teardown random; the begin sets it for every drain")
        }
        let ctx = makeContext(behavior, side, playerID: behavior.config.systemPlayerID,
                              clientID: behavior.config.systemClientID, sessionID: behavior.config.systemSessionID)
        let resolvers: [any AnyResolverExecutor]
        switch kind {
        case .onDestroyWhenEmpty:
            resolvers = behavior.ops.onDestroyWhenEmptyResolverExecutors
        case .onFinalize:
            guard let entry = behavior.ops.onFinalize else { fatalError("drain flow: OnFinalize asks for its resolvers but isn't declared") }
            resolvers = entry.prepare(state, NoEntryInput(), ValidateContext(ctx))
        case .afterFinalize:
            preconditionFailure("F5a: AfterFinalize has its own link")
        }
        let step = KeeperDestroyHandlerStep(kind: kind, ctx: ctx, resolvers: resolvers,
                                            resolverContext: makeResolverContext(behavior, ctx), random: random)
        return FlowAsk(KeeperDrainHandlerAsk(progress: progress), payload: step)
    }

    /// A destroy handler's resolvers, in the worker, with no deadline. Never throws: a failure is
    /// handed to the handler, and the teardown goes on.
    static func drainFlowRunHandlerResolvers(_ ask: KeeperDrainHandlerAsk, _ step: KeeperDestroyHandlerStep) async -> KeeperDrainHandlerResolved {
        guard !step.resolvers.isEmpty else { return KeeperDrainHandlerResolved(progress: ask.progress, outputs: [:], failure: nil) }
        do {
            let ctx = try await ResolverExecutor.executeResolversWithoutDeadline(
                executors: step.resolvers, resolverContext: step.resolverContext, landContext: step.ctx)
            return KeeperDrainHandlerResolved(progress: ask.progress, outputs: ctx.getAllResolverOutputs(), failure: nil)
        } catch {
            return KeeperDrainHandlerResolved(progress: ask.progress, outputs: nil, failure: ResolverFailure(error))
        }
    }

    /// A destroy handler's apply (the reevaluation drain's `destroyHandlerResolved`): a resolver
    /// failure is logged, and the handler runs with no outputs and `ctx.resolverFailure`
    /// (#593 (a)), as OnLeave does (#1326). The land is ending, so there is no other place left
    /// to react to it.
    mutating func drainFlowApplyHandler(
        _ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ kind: KeeperDestroyHandlerKind, _ resolved: KeeperDrainHandlerResolved
    ) -> KeeperDrainProgress {
        if let failure = resolved.failure {
            behavior.logger.error("❌ \(kind.name) resolvers failed: the handler runs with the failure", metadata: [
                "code": .string(failure.code), "error": .string(failure.description),
            ])
        }
        // The destroy handler runs on a failed land too (LandFailureTests): the
        // one user code a teardown link enters, outside the commit flag.
        // The begin sets it for every drain, and a link that resolves in the turn (#1424) skips
        // `drainFlowHandlerAsk`'s check, so the apply keeps it: a handler is never skipped silently.
        guard let random = frame.side.teardownRandom else {
            fatalError("drain flow: \(kind.name) applies with no teardown random; the begin sets it for every drain")
        }
        guard let outputs = resolved.outputs ?? (resolved.failure != nil ? [:] : nil) else { return resolved.progress }
        let ctx = makeContext(behavior, frame.side, playerID: behavior.config.systemPlayerID,
                              clientID: behavior.config.systemClientID, sessionID: behavior.config.systemSessionID,
                              resolverOutputs: outputs, resolverFailure: resolved.failure)
        applyDestroyHandler(behavior, frame.side, kind, ctx: ctx, random: random)
        return resolved.progress
    }

    /// AfterFinalize's step, with its scope opened here and closed by the run. Only a link whose
    /// `drainFlowRuns` holds gets here (the land declares it and the gate lets the handlers run).
    func drainFlowAfterFinalizePayload(
        _ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ progress: KeeperDrainProgress
    ) -> KeeperDrainAfterFinalizePayload {
        let side = frame.side
        guard let handler = behavior.ops.afterFinalize, let random = side.teardownRandom else {
            fatalError("drain flow: AfterFinalize asks to run with no handler or no teardown random; the link passes on without them")
        }
        let ctx = makeContext(behavior, side, playerID: behavior.config.systemPlayerID,
                              clientID: behavior.config.systemClientID, sessionID: behavior.config.systemSessionID)
        let step = KeeperAfterFinalizeStep(snapshot: state, ctx: ctx, random: random, handler: handler)
        let (scoped, scope) = side.openStepScope(ctx, random: random, droppingInto: side.sharedDestroyHandlerOutputsDropped)
        return KeeperDrainAfterFinalizePayload(step: step, scoped: scoped, scope: scope)
    }

    /// #698: the captured port, and the port bound now when `setTransport` replaced it during
    /// the teardown with another object, so each transport that was attached hears of the end.
    static func drainFlowNotifyPayload(_ side: KeeperTurnSide) -> KeeperDrainNotifyPayload {
        let captured = side.teardownPort
        let current = side.attachedTransport ?? side.sharedBoundRequester.port
        return KeeperDrainNotifyPayload(captured: captured, later: drainFlowIsAnotherPort(current, than: captured) ? current : nil)
    }

    /// Whether `port` is a transport other than `captured`. Only an object has an identity to
    /// compare; a value-type port is taken as the same one, so a struct port that replaced
    /// another struct mid-drain isn't told (only tests bind struct ports; Codex nit on #1362).
    static func drainFlowIsAnotherPort(_ port: (any LandKeeperTransport)?, than captured: (any LandKeeperTransport)?) -> Bool {
        guard let port else { return false }
        guard type(of: port) is AnyClass else { return captured == nil }
        guard let captured else { return true }
        guard type(of: captured) is AnyClass else { return true }
        return (port as AnyObject) !== (captured as AnyObject)
    }
}
