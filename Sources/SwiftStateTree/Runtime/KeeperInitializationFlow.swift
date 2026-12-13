// The keeper's initialization as a flow (#1335 F6a-1; plan
// `Notes/plans/2026-12-12-f6-initialization-onto-the-flow.md` §3): a trigger flow the host begins
// in `.initialize`'s step. The only path since F6c-1 (the default since F6b).
//
// Its links carry the model's segments (`initializeBegin`, `initializeResolved`,
// `initializeRecorded`, `initializeFinish`, `initializeDone`); since F6c-2 the progress is the
// instance's link and these values, and the model keeps only the outcome:
// - begin: the registration backstop, the sequence take, and OnInitialize itself when it has no
//   resolvers;
// - resolvers: OnInitialize's resolvers (a request), then OnInitialize's turn in the result's step;
// - record: the initialize record's hand-off (a request), then the finish in its result's step,
//   so the finish never shares a step with OnInitialize's turn and its late backstop (T11);
// - end: `initializeDone`, and the loops' start owed to the host, which emits it after the
//   committed entry so the owner starts the loop tasks in that step's flush (F6b, MF1).
//
// The engine's seams take the drain's branches: a drain that came first refuses the
// begin (#955), and a drain during the resolvers ends the flow at their result (#946). The host
// runs the acts owed to the initialization's end once its instance has no request in flight left
// (`initializationFlowEndIfDue`, §3.2 (b)): it is gone, or a failed land settled it.

import Foundation
import SwiftStateTurns

extension KeeperBehavior {
    /// Declares the initialization flow (F6a-1). Called with the behavior's store and reads set,
    /// as `declareJoinFlow`: the link bodies capture this copy.
    mutating func declareInitializationFlow() {
        initializationFlowIndex = flowDefinitions.count
        flowDefinitions.append(KeeperModel.initializationFlowDefinition(self))
    }
}

// MARK: - The flow's values

/// The trigger's value: the initialization carries nothing in.
@PlainData
struct KeeperInitializationStart: FlowValue {
    let live: Bool
}

/// Which link's work the last segment asked for; the links before it pass the value on.
@PlainData
enum KeeperInitializationNext: Sendable, Equatable {
    case resolve
    case record
    case loops
    case done
}

/// What every link carries: the next work, the loops' epoch once the finish asked for them,
/// OnInitialize's sequence while its resolvers run, and their result once the gate's worker made
/// it plain (F6c-2).
@PlainData
struct KeeperInitializationProgress: FlowValue {
    let next: KeeperInitializationNext
    let epoch: UInt64
    var ask: KeeperInitializationAsk? = nil
    var resolved: KeeperInitializationResolved? = nil
}

/// OnInitialize's sequence number, `sequence.next` right after the take (the apply's assert
/// that only land failures took numbers meanwhile), and the begin's context's tick, which the
/// apply's rebuilt context carries (its record's `resolvedAtTick` and its events' tick).
@PlainData
struct KeeperInitializationAsk: Sendable, Equatable {
    let sequence: Int64
    let sequenceAfterTake: Int64
    let tickId: Int64
}

/// The resolvers' result as a value (F6c-2, plan D2.1): their outputs, or how they failed, whose
/// error is parked (`KeeperInitializationFlowBox.takeResolvingAndError`).
@PlainData
struct KeeperInitializationResolved: Sendable {
    @PlainData
    enum Outcome: Sendable {
        case outputs([String: HeldResolverOutput])
        case timedOut
        case threw
    }
    let outcome: Outcome
    /// The run's task was cancelled (the shutdown exemption of `.failLand`).
    let cancelled: Bool
}

/// OnInitialize's turn's outputs the host makes after the entry (rule 6), as plain values: the
/// record is parked beside them, since it isn't plain (P2).
@PlainData
struct KeeperInitializeOwed: Sendable {
    let sequence: Int64
    let tickId: Int64
    let resolverOutputs: [String: HeldResolverOutput]
}

// MARK: - The definition

/// The labels of the gates whose requests the owner works on before their workers
/// (`LiveLandTurns.initializationFlowWork`), shared by the definition and that dispatch.
enum KeeperInitializationLink {
    static let resolvers = "resolvers"
    static let record = "record"
}

extension LandOps {
    /// The tick loop's interval when the land runs one: a tick handler and its interval. One
    /// source for the owner's start (`startLoopTasks`) and the flow's flags (F6b).
    var tickLoopInterval: Duration? { tick != nil ? tickInterval : nil }
    /// The sync loop's interval: the sync interval, else the tick interval.
    var syncLoopInterval: Duration? { syncInterval ?? tickInterval }
}

extension KeeperModel {
    static func initializationFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        // Each request is a gate's: it files one only when the segment before asked for its work,
        // and otherwise opens in the same entry, so a failed initialization ends there. The
        // owner runs a request's work before its worker (`LiveLandTurns.initializationFlowWork`);
        // the link after the gate takes the result.
        flow("initialize", trigger: KeeperInitializationStart.self)
            .apply("begin", yields: KeeperInitializationProgress.self) { m, frame, _ in
                let request = frame.withSideAndOutputs { side, outputs in m.initializeBegin(behavior, &side, &outputs) }
                return m.initializationFlowNext(behavior, request)
            }
            // The worker makes the owner work's result plain (F6c-2): outputs, or a failure whose
            // error stays parked for the apply.
            .gate(KeeperInitializationLink.resolvers, resolving: KeeperInitializationProgress.self, yields: KeeperInitializationProgress.self,
                  run: { progress, _ in
                      guard progress.next == .resolve else { return progress }
                      var resolved = progress
                      resolved.resolved = behavior.flowReads?.initialization.takeResolvedValue()
                      return resolved
                  }) { _, _, progress, wake in
                KeeperModel.initializationFlowGate(progress, wake, asks: .resolve)
            }
            // OnInitialize's turn: its state write here, its port calls and record the host's
            // after the entry (rule 6, `initializeOwedOutputs`).
            .apply("initialize", yields: KeeperInitializationProgress.self) { m, frame, gated in
                guard gated.value.next == .resolve else { return gated.value }
                guard let ask = gated.value.ask, let resolved = gated.value.resolved, let box = behavior.flowReads?.initialization else {
                    preconditionFailure("F6a-1: OnInitialize's resolvers returned with no result")
                }
                let parked = box.takeResolvingAndError()
                let request = frame.withSideAndOutputs { side, outputs in
                    m.initializeResolved(behavior, &side, &outputs, ask, resolved, error: parked.error)
                }
                return m.initializationFlowNext(behavior, request)
            }
            // Also without a record: the finish then runs in this result's step, after
            // OnInitialize's step and its late backstop (T11).
            .gate(KeeperInitializationLink.record, resolving: KeeperInitializationProgress.self, yields: KeeperInitializationProgress.self,
                  run: { progress, _ in progress }) { _, _, progress, wake in
                KeeperModel.initializationFlowGate(progress, wake, asks: .record)
            }
            .apply("finish", yields: KeeperInitializationProgress.self) { m, frame, gated in
                guard gated.value.next == .record else { return gated.value }
                let request = frame.withSideAndOutputs { side, outputs in m.initializeRecorded(behavior, &side, &outputs) }
                return m.initializationFlowNext(behavior, request)
            }
            // The loops' start (F6b): decided here, in the finish's step, with no await since
            // the finish read the drain (`initializeFinish`); the flags come from the same ops
            // the start reads. The start itself is the host's commit effect after the entry
            // (`initializationFlowAfterEntry`), flushed in this segment: no loop can send before
            // the initialization is done (MF1). The host answers the waits once the instance is
            // gone (`initializationFlowEndIfDue`): a link body can't reply.
            .apply("end", yields: KeeperInitializationProgress.self) { m, frame, progress in
                guard progress.next == .loops else { return progress }
                frame.withSideAndOutputs { side, outputs in
                    m.initializeDone(behavior, &side, &outputs, tickLoopConfigured: behavior.ops.tickLoopInterval != nil,
                                     syncLoopConfigured: behavior.ops.syncLoopInterval != nil)
                    // A test's hook in the end's step (a failure posted while it runs settles it).
                    side.probe?("initialization-end")
                }
                // The host takes it after the entry (`initializationFlowAfterEntry`); the epoch
                // is the model's `loopEpoch`, which the finish bumped.
                m.initializationOwesLoopStart = true
                return KeeperInitializationProgress(next: .done, epoch: progress.epoch)
            }
            // No caller: these exits answer nobody. The host reads the phase the links left.
            .onDrain { _, _ in .refused(LandInputRejection.landClosed) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .end().definition
    }

    /// A request gate's step: a request for its own work, the value on at once otherwise, and the
    /// result once it came back.
    static func initializationFlowGate(
        _ progress: KeeperInitializationProgress, _ wake: FlowWake<KeeperInitializationProgress>, asks: KeeperInitializationNext
    ) -> FlowGate<KeeperModel, KeeperInitializationProgress, KeeperInitializationProgress, KeeperInitializationProgress, FlowNoWaits> {
        switch wake {
        case .first: progress.next == asks ? .request(progress) : .open(progress)
        case let .result(resolved): .open(resolved)
        case .released, .timer: preconditionFailure("F6a-1: the \(asks) gate parks nothing and arms no timer")
        }
    }

    /// The next link's work, from the request a segment returned.
    mutating func initializationFlowNext(_ behavior: KeeperBehavior, _ request: KeeperInitializeRequest) -> KeeperInitializationProgress {
        guard let box = behavior.flowReads?.initialization else { preconditionFailure("F6a-1: an initialization link with no flow box") }
        switch request {
        case .checkReplayHeader, .runReplayBeforeTickZero:
            preconditionFailure("F6a-1: a re-evaluation keeper's initialization stays on the keeper (#612)")
        case let .runResolvers(resolving):
            box.holdResolving(resolving)
            return KeeperInitializationProgress(next: .resolve, epoch: 0,
                                                ask: KeeperInitializationAsk(sequence: resolving.sequence, sequenceAfterTake: resolving.sequenceAfterTake,
                                                                             tickId: resolving.ctx.tickId ?? lastCommittedTickId))
        case .finish:
            // OnInitialize applied (its outputs owed to the host, which stages the record) or the
            // land has none: the record gate, whose result's step runs the finish.
            return KeeperInitializationProgress(next: .record, epoch: 0)
        case .startLoops:
            // The loop tasks carry it on every `.tickDue` and `.syncDue` (F6d's ground).
            loopEpoch &+= 1
            return KeeperInitializationProgress(next: .loops, epoch: loopEpoch)
        case .done:
            return KeeperInitializationProgress(next: .done, epoch: 0)
        }
    }
}
