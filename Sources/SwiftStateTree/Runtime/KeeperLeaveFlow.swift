// The keeper's leave as flows (#1335 F4a; plan `Notes/plans/2026-12-12-f4-leave-onto-the-flow.md`
// §3.2, rev 3): `leave`, a leave call, and `takeoverLeave`, the leave a join's intake began. Behind
// `KeeperLeavePath`, whose default is the flow since F4b; F4c deletes the drive leave and the selector.

import Foundation
import SwiftStateTurns

/// Which path a keeper's leave takes: the drive leave (`leaveDrive`), or the leave flows (the
/// default since F4b). A test and debug switch, read once at the keeper's init (`forNewKeepers`).
/// Its own type, not F5's drain selector: F4c deletes it with the drive leave.
package enum KeeperLeavePath: String, Sendable {
    case drive
    case flow

    /// What a keeper created in this task uses. Its default is the `KEEPER_LEAVE_PATH`
    /// environment variable (`drive` or `flow`), so a whole suite runs under either value.
    @TaskLocal package static var forNewKeepers: KeeperLeavePath = fromEnvironment

    package static var fromEnvironment: KeeperLeavePath {
        let name = EnvHelpers.getEnvString(key: KeeperLeavePathEnvKeys.path, defaultValue: KeeperLeavePath.flow.rawValue)
        guard let path = KeeperLeavePath(rawValue: name) else {
            fatalError("\(KeeperLeavePathEnvKeys.path)=\(name): expected drive or flow")
        }
        return path
    }
}

package enum KeeperLeavePathEnvKeys {
    package static let path = "KEEPER_LEAVE_PATH"
}

// MARK: - Declaration

extension KeeperBehavior {
    /// Declares the leave flows (F4a): `leave`, a leave call's OnLeave resolvers, and
    /// `takeoverLeave`, a callerless leave's (a join's takeover, or a leave nobody awaits). Called
    /// with the behavior's store and reads set, as `declareJoinFlow`: the link bodies capture this
    /// copy.
    mutating func declareLeaveFlows() {
        leaveFlowIndex = flowDefinitions.count
        flowDefinitions.append(KeeperModel.leaveFlowDefinition(self))
        takeoverLeaveFlowIndex = flowDefinitions.count
        flowDefinitions.append(KeeperModel.takeoverLeaveFlowDefinition(self))
    }
}

// MARK: - The flows' values

/// A leave flow's start (plan rev 3.1): the leave `leaveBegin` began in the host's step, which
/// removed the entry and opened the window, and the attempt number keying its window here
/// (`KeeperMembership.leaveFlowWindows`) and its resolver inputs on the step's side.
@PlainData
struct KeeperLeaveFlowStart: FlowValue {
    let attempt: UInt64
    let capture: KeeperLeaveCapture
    /// `takeoverLeave`'s: no caller takes the append's answer, so the append leaves it on the
    /// step's side (`leaveFlowCallerlessAnswers`) for the host.
    let callerless: Bool
}

/// The resolve link's result: the outputs, or the failure the worker caught (P3): the flow
/// doesn't end on a resolver's throw or its deadline; the append applies the leave with it.
@PlainData
struct KeeperLeaveResolved: FlowValue {
    let start: KeeperLeaveFlowStart
    let outputs: [String: HeldResolverOutput]
    let failure: ResolverFailure?
    /// The caught error as the drive's warning logs it.
    let failureLog: String?
}

/// The append's answer, which `leave` hands to its host (`repliesThroughHost`) and
/// `takeoverLeave` leaves on the step's side: the host continues each as the drive continues the
/// same request (`leaveDrive`): `.applied` and `.dropped` end now, `.awaitInputTurn` waits on the
/// item's input turn.
@PlainData
enum KeeperLeaveFlowAnswer: KeeperFlowAnswer {
    /// Appended on a tick land: the item applies at the tick.
    case applied
    /// Appended on a tickless land: the caller waits for the item's input turn.
    case awaitInputTurn(sequence: Int64)
    /// The append's drain check dropped it (`leaveAppend`): the caller gets `landClosed`.
    case dropped

    /// Only the host reads the answer (`leaveFlowAnswers`); this is its success form.
    var keeperReply: KeeperReply { .done }

    /// The drive's request this answer continues as.
    var request: KeeperLeaveRequest {
        switch self {
        case .applied: .done
        case let .awaitInputTurn(sequence): .awaitInputTurn(sequence: sequence)
        case .dropped: .droppedByDrain
        }
    }
}

/// One leave flow's window (plan rev 3.1): the entry's leave in flight it opened in the host's
/// step. `resolved` once the append ran: the pending item, or the append's own drop, owns the
/// window then. The release of `leaveWindow` ends an unresolved window, on every exit.
@PlainData
struct KeeperLeaveFlowWindow: Sendable {
    let player: PlayerID
    let generation: Epoch
    var resolved: Bool = false
}

/// The OnLeave resolvers' inputs, built by `leaveBegin` from the outgoing entry's services. They
/// cross from the host's step to the resolve link's request in the step's side
/// (`leaveFlowResolverInputs`), which the host empties after the begin.
struct KeeperLeaveResolverInputs: Sendable {
    let resolverContext: ResolverContext
    let landContext: LandContext
    let counter: LandAbandonmentCounter
}

// MARK: - The definitions

extension KeeperModel {
    /// `leave`: a leave call whose OnLeave resolvers run. intake (the window, acquired), resolve
    /// (the resolvers, a failure as a value), append (the commit and the last link; its answer
    /// goes to the host).
    static func leaveFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        flow("leave", call: KeeperLeaveFlowStart.self)
            .validate("intake", yields: KeeperLeaveFlowStart.self, acquires: "leaveWindow") { _, _, _ -> FlowVerdict<Void> in
                .accept(())
            } apply: { m, _, start, _ in
                m.leaveFlowIntake(start)
            }
            .prepare("resolve", resolving: KeeperLeaveResolved.self, yields: KeeperLeaveResolved.self,
                     carrying: Optional<KeeperLeaveResolverInputs>.self) { _, frame, start in
                FlowAsk(start, payload: frame.side.leaveFlowResolverInputs[start.attempt])
            } run: { start, inputs, worker in
                await KeeperModel.leaveFlowRunResolvers(start, inputs, worker.behavior)
            } validate: { _, _, _ in .accept(()) } apply: { _, _, resolved, _ in resolved }
            .apply("append", yields: KeeperLeaveFlowAnswer.self, commits: .cancelContract) { m, frame, resolved in
                m.leaveFlowAppend(behavior, &frame, resolved)
            }
            .onDrain { _, _ in
                behavior.logger.warning("OnLeave dropped: the land started closing during its resolvers")
                return .refused(LandInputRejection.landClosed)
            }
            .unsuperseded()
            // A leave's caller registers no cancel flag: it is never cancelled once its entry is gone.
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .refused(error) }
            .acquires("leaveWindow")
            .repliesThroughHost()
            .runsDuringDrain()
            .end().definition
    }

    /// `takeoverLeave`: the same links, with no caller (a join's takeover, or a leave nobody awaits).
    static func takeoverLeaveFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        flow("takeoverLeave", trigger: KeeperLeaveFlowStart.self)
            .validate("intake", yields: KeeperLeaveFlowStart.self, acquires: "leaveWindow") { _, _, _ -> FlowVerdict<Void> in
                .accept(())
            } apply: { m, _, start, _ in
                m.leaveFlowIntake(start)
            }
            .prepare("resolve", resolving: KeeperLeaveResolved.self, yields: KeeperLeaveResolved.self,
                     carrying: Optional<KeeperLeaveResolverInputs>.self) { _, frame, start in
                FlowAsk(start, payload: frame.side.leaveFlowResolverInputs[start.attempt])
            } run: { start, inputs, worker in
                await KeeperModel.leaveFlowRunResolvers(start, inputs, worker.behavior)
            } validate: { _, _, _ in .accept(()) } apply: { _, _, resolved, _ in resolved }
            .apply("append", yields: KeeperLeaveFlowAnswer.self) { m, frame, resolved in
                m.leaveFlowAppend(behavior, &frame, resolved)
            }
            .onDrain { _, _ in
                behavior.logger.warning("OnLeave dropped: the land started closing during its resolvers")
                return .refused(LandInputRejection.landClosed)
            }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .acquires("leaveWindow")
            .runsDuringDrain()
            .end().definition
    }
}

// MARK: - The links' bodies

extension KeeperModel {
    /// intake: the window `leaveBegin` opened, recorded under the attempt for the release.
    mutating func leaveFlowIntake(_ start: KeeperLeaveFlowStart) -> KeeperLeaveFlowStart {
        membership.beginLeaveFlow(start.attempt, of: start.capture.playerID, generation: start.capture.entryGeneration)
        return start
    }

    /// resolve's worker: the OnLeave resolvers; a throw or the deadline comes back as a value.
    static func leaveFlowRunResolvers(_ start: KeeperLeaveFlowStart, _ inputs: KeeperLeaveResolverInputs?, _ behavior: KeeperBehavior) async -> KeeperLeaveResolved {
        guard let inputs else { preconditionFailure("F4a: the resolve link's prepare carries the inputs leaveBegin built") }
        do {
            let ctx = try await ResolverExecutor.executeResolvers(
                executors: behavior.ops.onLeaveResolverExecutors,
                resolverContext: inputs.resolverContext,
                landContext: inputs.landContext,
                abandonment: ResolverAbandonment(kind: .onLeave, counter: inputs.counter, metrics: ResolverDeadline.metrics)
            )
            return KeeperLeaveResolved(start: start, outputs: ctx.getAllResolverOutputs(), failure: nil, failureLog: nil)
        } catch {
            return KeeperLeaveResolved(start: start, outputs: [:], failure: ResolverFailure(error), failureLog: "\(error)")
        }
    }

    /// append: F4-0's append for both outcomes, the drive's own segment. The window is resolved
    /// on both outcomes: the pending item owns it, or the append's drop ended it and counted.
    mutating func leaveFlowAppend(_ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ resolved: KeeperLeaveResolved) -> KeeperLeaveFlowAnswer {
        membership.resolveLeaveFlow(resolved.start.attempt)
        let capture = resolved.start.capture
        let request = frame.withSideAndOutputs { side, outputs in
            if let failure = resolved.failure {
                return leaveResolversFailed(behavior, &side, &outputs, capture, failure: failure, logged: resolved.failureLog ?? failure.description)
            }
            return leaveAppend(behavior, &side, &outputs, capture, resolverOutputs: resolved.outputs, resolvedAtTick: lastCommittedTickId)
        }
        let answer: KeeperLeaveFlowAnswer = switch request {
        case .done: .applied
        case let .awaitInputTurn(sequence): .awaitInputTurn(sequence: sequence)
        case .droppedByDrain: .dropped
        case .runOnLeaveResolvers: preconditionFailure("F4a: an append requests no resolvers")
        }
        if resolved.start.callerless { frame.side.leaveFlowCallerlessAnswers.append(answer) }
        return answer
    }

    /// The release of `leaveWindow`, on every exit of a leave flow's instance: an exit before
    /// the append (a drain at the resolve seam, the end walk) ends the window it opened and
    /// counts the drop, as `leaveAppend`'s drain branch does for the drive. It wakes no join
    /// parked on `.leaveEnd`: the release has no step's turn, and the drain sweep that set the
    /// flag (`endAllLeavesInFlight`, whose step releases those joins) ran first. No join parks
    /// after it, since a join on a draining land exits its own `onDrain` (plan rev 3.1).
    mutating func leaveFlowReleaseWindow(_ attempt: UInt64) {
        guard let window = membership.endLeaveFlow(attempt) else { return }
        _ = membership.endLeave(window.player, generation: window.generation)
        KeeperModel.noteLeaveDropped()
    }
}
