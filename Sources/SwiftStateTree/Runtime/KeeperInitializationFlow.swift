// The keeper's initialization as a flow (#1335 F6a-1; plan
// `Notes/plans/2026-12-12-f6-initialization-onto-the-flow.md` §3): a trigger flow the host begins
// in `.initialize`'s step, behind `KEEPER_INITIALIZATION_PATH=flow` until F6b flips the default.
//
// Its links carry the drive's segments (`initializeBegin`, `initializeResolved`,
// `initializeRecorded`, `initializeFinish`, `initializeDone`), which keep their phases until F6c:
// - begin: the registration backstop, the sequence take, and OnInitialize itself when it has no
//   resolvers;
// - resolvers: OnInitialize's resolvers (a request), then OnInitialize's turn in the result's step;
// - record: the initialize record's hand-off (a request), then the finish in its result's step,
//   so the finish never shares a step with OnInitialize's turn and its late backstop (T11);
// - loops: the owner's loops, started by a fenced act through `KeeperFlowAccess` (§3.2 (a));
// - end.
//
// The engine's seams replace the drive's drain branches: a drain that came first refuses the
// begin (#955), and a drain during the resolvers ends the flow at their result (#946). The host
// runs the acts owed to the initialization's end once its instance has no request in flight left
// (`initializationFlowEndIfDue`, §3.2 (b)): it is gone, or a failed land settled it.

import Foundation
import SwiftStateTurns

/// Which path a keeper's initialization takes: the drive (the default until F6b) or the
/// initialization flow. A test and debug switch, read once at the keeper's init (`forNewKeepers`).
package enum KeeperInitializationPath: String, Sendable {
    case drive
    case flow

    /// What a keeper created in this task uses. Its default is the `KEEPER_INITIALIZATION_PATH`
    /// environment variable (`drive` or `flow`), so a whole suite runs under either value.
    @TaskLocal package static var forNewKeepers: KeeperInitializationPath = fromEnvironment

    package static var fromEnvironment: KeeperInitializationPath {
        let name = EnvHelpers.getEnvString(key: KeeperInitializationPathEnvKeys.path, defaultValue: KeeperInitializationPath.drive.rawValue)
        guard let path = KeeperInitializationPath(rawValue: name) else {
            fatalError("\(KeeperInitializationPathEnvKeys.path)=\(name): expected drive or flow")
        }
        return path
    }
}

package enum KeeperInitializationPathEnvKeys {
    package static let path = "KEEPER_INITIALIZATION_PATH"
}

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

/// What every link carries: the next work, and the loops' epoch once the finish asked for them.
@PlainData
struct KeeperInitializationProgress: FlowValue {
    let next: KeeperInitializationNext
    let epoch: UInt64
}

/// The loops link's result: the two flags the act read (`initializeDone`'s).
@PlainData
struct KeeperInitializationLoops: FlowValue {
    let progress: KeeperInitializationProgress
    let tickLoopConfigured: Bool
    let syncLoopConfigured: Bool
}

// MARK: - The definition

/// The labels of the gates whose requests the owner works on before their workers
/// (`LiveLandTurns.initializationFlowWork`), shared by the definition and that dispatch.
enum KeeperInitializationLink {
    static let resolvers = "resolvers"
    static let record = "record"
    static let loops = "loops"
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
            .gate(KeeperInitializationLink.resolvers, resolving: KeeperInitializationProgress.self, yields: KeeperInitializationProgress.self,
                  run: { progress, _ in progress }) { _, _, progress, wake in
                KeeperModel.initializationFlowGate(progress, wake, asks: .resolve)
            }
            // OnInitialize's turn: its state write here, its port calls and record the host's
            // after the entry (rule 6, `initializeOwedOutputs`).
            .apply("initialize", yields: KeeperInitializationProgress.self) { m, frame, gated in
                guard gated.value.next == .resolve else { return gated.value }
                guard let taken = behavior.flowReads?.initialization.takeResolution() else {
                    preconditionFailure("F6a-1: OnInitialize's resolvers returned with no result")
                }
                let request = frame.withSideAndOutputs { side, outputs in
                    m.initializeResolved(behavior, &side, &outputs, taken.resolving, taken.result, initializationTaskCancelled: taken.cancelled)
                }
                return m.initializationFlowNext(behavior, request)
            }
            // Also without a record: the finish then runs in this result's step, after
            // OnInitialize's step and its late backstop (T11), as the drive's `.finish` does.
            .gate(KeeperInitializationLink.record, resolving: KeeperInitializationProgress.self, yields: KeeperInitializationProgress.self,
                  run: { progress, _ in progress }) { _, _, progress, wake in
                KeeperModel.initializationFlowGate(progress, wake, asks: .record)
            }
            .apply("finish", yields: KeeperInitializationProgress.self) { m, frame, gated in
                guard gated.value.next == .record else { return gated.value }
                let request = frame.withSideAndOutputs { side, outputs in m.initializeRecorded(behavior, &side, &outputs) }
                return m.initializationFlowNext(behavior, request)
            }
            .gate(KeeperInitializationLink.loops, resolving: KeeperInitializationLoops.self, yields: KeeperInitializationLoops.self, run: { progress, worker in
                // nil: refused, and the result's seam ends the flow.
                let started = await worker.act { access in access.startLoops(epoch: progress.epoch) }
                return KeeperInitializationLoops(progress: progress, tickLoopConfigured: started?.tick ?? false,
                                                 syncLoopConfigured: started?.sync ?? false)
            }) { _, _, progress, wake -> FlowGate<KeeperModel, KeeperInitializationProgress, KeeperInitializationLoops, KeeperInitializationLoops, FlowNoWaits> in
                switch wake {
                case .first:
                    guard progress.next == .loops else {
                        return .open(KeeperInitializationLoops(progress: progress, tickLoopConfigured: false, syncLoopConfigured: false))
                    }
                    return .request(progress)
                case let .result(loops):
                    return .open(loops)
                case .released, .timer:
                    preconditionFailure("F6a-1: the loops gate parks nothing and arms no timer")
                }
            }
            // The host answers the initialization's waits once the instance is gone
            // (`initializationFlowEndIfDue`): a link body can't reply.
            .apply("end", yields: KeeperInitializationProgress.self) { m, frame, gated in
                let loops = gated.value
                guard loops.progress.next == .loops else { return loops.progress }
                frame.withSideAndOutputs { side, outputs in
                    m.initializeDone(behavior, &side, &outputs, tickLoopConfigured: loops.tickLoopConfigured,
                                     syncLoopConfigured: loops.syncLoopConfigured)
                }
                return KeeperInitializationProgress(next: .done, epoch: loops.progress.epoch)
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

    /// The next link's work, from the request a drive segment returned.
    mutating func initializationFlowNext(_ behavior: KeeperBehavior, _ request: KeeperInitializeRequest) -> KeeperInitializationProgress {
        guard let box = behavior.flowReads?.initialization else { preconditionFailure("F6a-1: an initialization link with no flow box") }
        switch request {
        case .checkReplayHeader, .runReplayBeforeTickZero:
            preconditionFailure("F6a-1: a re-evaluation keeper's initialization stays on the keeper (#612)")
        case let .runResolvers(resolving):
            box.holdResolving(resolving)
            return KeeperInitializationProgress(next: .resolve, epoch: 0)
        case .submitRecord:
            preconditionFailure("F6a-1: OnInitialize's record is the host's on the flow path (initializeOwedOutputs)")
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
