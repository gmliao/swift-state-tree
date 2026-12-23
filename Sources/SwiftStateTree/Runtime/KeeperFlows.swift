// The keeper as a flow host (#954 step 5b): the engine's requirements on `KeeperModel`. The join
// flow (plan §3.1) is declared on it; this file is the plumbing every keeper flow shares.

import Foundation
import SwiftStateTurns
#if DEBUG
import Synchronization
#endif

/// A flow's input on the keeper (#954): `KeeperInput.flowStep`'s payload.
enum KeeperFlowStep: Sendable {
    /// A parked instance's resume (a released gate's re-run).
    case resume(FlowInstanceID)
    /// An instance's timer fired at `at`.
    case timer(FlowInstanceID, at: TurnInstant)
    /// A link's request came back from its worker (`flowRun`).
    case result(FlowSeam, Result<any FlowValue, any Error>)
}

/// Tests only (#954 F): `KeeperInput.flowForTesting`'s command.
enum KeeperFlowTestCommand: Sendable {
    /// Begins the definition at `definition` with `value` and no caller, in a flow frame.
    case begin(definition: Int, value: any FlowValue)
    /// Begins it with the input's caller, which the flow answers (a gate's wait parks a caller).
    case beginCalled(definition: Int, value: any FlowValue)
    /// Releases every flow wait (`flowRelease`), so each parked instance resumes.
    case releaseAll
}

/// A keeper flow's answer (#954): its value at `.done`, as the caller's `KeeperReply`. A
/// `KeeperReply` isn't plain data, so a flow carries a plain value that names it.
protocol KeeperFlowAnswer: FlowValue {
    var keeperReply: KeeperReply { get }
}

/// What a flow item's input turn did inside `applyInputs` (#954 plan §7.5, 5b-2a): read by the
/// driver's closure from the engine's report.
enum KeeperFlowInputDisposition {
    /// The step committed (or the entry didn't step, which commits nothing): the batch goes on.
    /// The handoffs are the commit's answers, which `applyInputs` sends at the batch's end.
    case committed(handoffs: [FlowHandoff])
    /// The final check saw the land's failure: the batch ends at the item, as at a
    /// `.landFailure` item, and the flow's staging is dropped.
    case settled
}


/// The keeper's frame for a flow entry (#954 plan §7.5, the maintainer's F): what a link body
/// reaches besides the model. It holds the step's turn side, moved in by `consume` for the
/// entry's length (rev 0.5.12, P22: `KeeperTurnSide` has no cheap empty value, so it is moved,
/// not swapped), and the flow's own staging, fresh per entry (#159 (a)). The step's outputs are
/// never lent: `withFlowFrame` appends the staging to them when the entry committed and drops it
/// when the entry settled.
struct KeeperFlowFrame {
    var held: KeeperTurnSide?
    /// The flow's own staging: what this entry's links stage.
    var outputs = TurnOutputs()

    init(held: consuming KeeperTurnSide) {
        self.held = held
        #if DEBUG
        self.held?.failureTake?.entry.inEntry = true
        #endif
    }

    /// The side back from the entry, ending its span: the take is allowed again (debug guard,
    /// `KeeperFailureTake`). Every path that moves the side out of the frame goes through here.
    mutating func returnSide() -> KeeperTurnSide {
        #if DEBUG
        held?.failureTake?.entry.inEntry = false
        #endif
        return held.take()!
    }

    /// The side, in place: a link body reads and writes `frame.side`.
    var side: KeeperTurnSide {
        _read { yield held! }
        _modify { yield &held! }
    }
}

// The `FlowHost` conformance is on the declaration, with `@TurnMachine` (KeeperModel.swift).
extension KeeperModel {
    typealias Frame = KeeperFlowFrame
    /// What a worker's value act gets (`KeeperInitializationFlow.swift`).
    typealias FlowAccess = KeeperFlowAccess

    /// Built once with the behavior (`KeeperBehavior.flowDefinitions`), so a link body reaches
    /// the land's operations and the turn side through what it captured, not through the model.
    static func flowDefinitions(_ behavior: KeeperBehavior) -> [FlowDefinition<KeeperModel>] { behavior.flowDefinitions }
    static func flowKey(_ instance: FlowInstanceID) -> KeeperKey { .flow(instance) }
    static func flowResumeInput(_ instance: FlowInstanceID) -> KeeperInput { .flowStep(.resume(instance)) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> KeeperInput { .flowStep(.timer(instance, at: at)) }
    static func flowEvent(of input: KeeperInput) -> FlowEvent? {
        guard case let .flowStep(step) = input else { return nil }
        return switch step {
        case let .resume(id): .resume(id)
        case let .timer(id, at): .timer(id, at: at)
        case let .result(seam, result): .result(seam, result)
        }
    }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> KeeperEffect { .flow(seam, call) }
    /// A keeper flow's answer is a `KeeperFlowAnswer` value, which names its `KeeperReply`.
    static func flowReply(_ value: any FlowValue) -> KeeperReply {
        guard let answer = value as? any KeeperFlowAnswer else {
            preconditionFailure("#954: a keeper flow answers a KeeperFlowAnswer, got \(type(of: value))")
        }
        return answer.keeperReply
    }

    /// The land's shared drain flag, which the drain's start sets (the keeper's `isDraining`).
    func flowIsDraining(_ behavior: KeeperBehavior) -> Bool {
        behavior.flowReads?.drainFlag.isSet ?? false
    }

    /// A caller's set-once flag, registered by the flow's begin (`KeeperFlowReads`).
    func flowCallerFlag(_ caller: InputID, _ behavior: KeeperBehavior) -> Bool {
        behavior.flowReads?.callerFlag(caller) ?? false
    }

    /// The land's noted failure (`KeeperNotedFailure`, which the host's take before this check
    /// fills, #1335 F5-0) and the drain flag's failure: a failed land commits nothing (§4.8).
    func flowFinalCheck(_ behavior: KeeperBehavior) -> String? {
        guard let reads = behavior.flowReads else { return nil }
        // The drain flag first: once set it is the land's cause, and a later post to the mailbox
        // doesn't replace it (Review r1 on #1263, MF3).
        return (reads.drainFlag.failure ?? reads.notedFailure.failure).map { "\($0)" }
    }

    /// The join flow's reservation (#954 5b-2b), released on every exit of its instance: the
    /// attempt's record and its place. Its row in
    /// `KeeperFlowReads` goes at the step's end (`pruneJoinRows`), which has the behavior.
    /// The leave flows' window (F4a), released on every exit of their instance: an unresolved
    /// window ends and counts as a drop (`leaveFlowReleaseWindow`).
    mutating func flowReleaseAcquired(_ hold: String, of instance: FlowInstanceID, call: any FlowValue) {
        switch (hold, call) {
        case let ("reservation", call as KeeperJoinFlowCall):
            membership.endAttempt(call.attempt)
        case let ("leaveWindow", start as KeeperLeaveFlowStart):
            leaveFlowReleaseWindow(start.attempt)
        default:
            preconditionFailure("#954: a keeper flow released \(hold) of \(instance) with a \(type(of: call)) call")
        }
    }

    /// The input turn takes a keeper sequence here and waits in `pendingItems` in the land's
    /// order (plan rev 0.5.8). Model only (a forward gets no frame, §7.5): the step's driver
    /// schedules a tickless land's drain after the entry (`flowKickInputTurns`).
    /// A join's input turn on a land without OnJoin takes no number (#954 5b-2b, case 12): the
    /// join records nothing; the item keeps its place after the last number.
    mutating func flowAppendInputTurn(_ engineSequence: UInt64) {
        let numbered = !flowInputTurnIsJoin(engineSequence) || membership.joinInputTurnTakesSequence
        var item = KeeperPendingFlowInputTurnItem(
            sequence: numbered ? sequence.take() : -(Int64(engineSequence) + 1),
            engineSequence: engineSequence, resolvedAtTick: lastCommittedTickId
        )
        if !numbered {
            item.numbered = false
            item.orderAfter = sequence.next - 1
        }
        pendingItems.append(.flowInputTurn(item))
        flowInputTurnAppended = true
    }

    /// Whether the input turn `engineSequence` is a join flow's (its instance's call is a
    /// `KeeperJoinFlowCall`).
    func flowInputTurnIsJoin(_ engineSequence: UInt64) -> Bool {
        guard let instance = flows.inputTurns[engineSequence], let record = flows.records[instance] else { return false }
        return record.call is KeeperJoinFlowCall
    }

    /// A flow item's answer: the handoff's exit as the caller's reply.
    static func flowHandoffReply(_ handoff: FlowHandoff) -> Result<KeeperReply, any Error> {
        switch handoff.reply {
        case .done(let value): .success(flowReply(value))
        case .refused(let error), .failed(let error): .failure(error)
        }
    }

    /// The drivers with no `Turn` (a re-evaluation keeper, a lone shutdown) pass these: no flow
    /// item reaches them, since a re-evaluation keeper runs no flows (D37) and a shutdown's
    /// batch is the shutdown alone.
    static func noFlowInputTurn(_: inout KeeperModel, _: inout KeeperFlowFrame, _ item: KeeperPendingFlowInputTurnItem) -> KeeperFlowInputDisposition {
        preconditionFailure("#954: flow input turn \(item.sequence) reached a driver with no turn (D37)")
    }

    static func noFlowDrop(_ model: inout KeeperModel) {
        precondition(!model.pendingItems.contains { if case .flowInputTurn = $0 { true } else { false } },
                     "#954: a flow item reached a drain with no turn (D37)")
    }

    /// The flow items' answers, last in the turn body (#954 5b-2a, Review r1 MF2): a turn that
    /// ended the land, or will end it (a refusal stored in the step, which the body or the
    /// frame's backstop applies), answers `landClosed`, as it answers every consumed caller.
    /// Probe `flow-reply <caller>`, once per send.
    func answerFlowHandoffs(
        _ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ handoffs: [FlowHandoff], refusals: [FlowHandoff] = [],
        _ send: (KeeperFlowReply) -> Void
    ) {
        // A join drain's refusal (#954 5b-2b) already names the land's end (`landShuttingDown`).
        for refusal in refusals {
            side.probe?("flow-reply \(refusal.target)")
            send(Self.flowReply(of: refusal, closed: false))
        }
        guard !handoffs.isEmpty else { return }
        // No take here: the batch end in `applyInputs` took the mail right before (F5-0), and a
        // failure posted after it applies at the next boundary (the join flow's case 4).
        let closed = side.failure != nil || side.sharedNotedFailure.failure != nil
            || behavior.reentrySentinel.reentryFailure != nil
        for handoff in handoffs {
            side.probe?("flow-reply \(handoff.target)")
            send(Self.flowReply(of: handoff, closed: closed))
        }
    }

    /// `closed`: the turn ended the land, so nobody is told a success. A mailed join whose session
    /// the transport had admitted is told which entry to undo.
    static func flowReply(of handoff: FlowHandoff, closed: Bool) -> KeeperFlowReply {
        switch handoff.target {
        case let .caller(caller):
            return .caller(caller, closed ? .failure(LandInputRejection.landClosed) : flowHandoffReply(handoff))
        case let .conversation(token):
            guard closed else { return .conversation(token: token, .join(joinReply(handoff.reply))) }
            if case let .done(value) = handoff.reply, case let .committed(committed, admitted: true)? = value as? KeeperJoinFlowAnswer {
                return .conversation(token: token, .join(.failedAfterAdmission(committed.entryGeneration, .join(.landShuttingDown))))
            }
            return .conversation(token: token, .join(.landClosed))
        case .nobody:
            preconditionFailure("FlowHandoff: a handoff answers somebody")
        }
    }

    static func noFlowReply(_ reply: KeeperFlowReply) {
        preconditionFailure("#954: a flow reply \(reply) reached a driver with no turn (D37)")
    }

    /// The flow items still waiting in `pendingItems`, taken out (MF-4: the end drops them).
    mutating func flowTakePendingInputTurns() -> [UInt64] {
        flowInputTurnAppended = false
        var taken: [UInt64] = []
        pendingItems.removeAll { item in
            guard case let .flowInputTurn(flowItem) = item else { return false }
            taken.append(flowItem.engineSequence)
            return true
        }
        return taken
    }
}

/// The flow engine's reads outside a step frame (#954): references the keeper already shares
/// (its drain flag and failure mailbox), and the flow callers' set-once flags by input.
final class KeeperFlowReads: @unchecked Sendable {
    let drainFlag: KeeperDrainFlag
    let notedFailure: KeeperNotedFailure
    /// The initialization flow's values between links that aren't plain (F6a-1): its links and
    /// the owner's work before its workers reach it through the behavior.
    let initialization = KeeperInitializationFlowBox()
    /// The keeper's three stored mail credits (#546 B3-3d PR 1a): the void's, and the first
    /// note's and first submit's.
    let credits = KeeperCredits()
    /// The reply credits of the attempts' ends (#546 1b-3), by token. Its teardown is owed by the
    /// detach's and the core's end's steps, and run by the keeper's `deinit`.
    let attemptReplies = ReplyCreditTable<KeeperAttemptReply>()
    #if DEBUG
    /// The keeper's own joins on their way as mail (`KeeperJoinEntrance`).
    let facadeJoins = Mutex(KeeperJoinEntrance.Pending())
    /// A test harness's marks for a mailed join, which carries none: read by the step that begins it.
    /// Set once, by the core's init.
    var mailedJoinMarks: (@Sendable (SessionID) -> KeeperHarnessJoinMarks?)?
    #endif
    /// Tests (#546 B3-3d PR 1a, r25e): asked by a drain link's `run` with the link's name before
    /// its calls; an error fails that link, so the teardown ends before its `end` link and
    /// `drainFlowEndIfDone` finishes the destruction. Set before the drain starts.
    var drainLinkFailureForTesting: (@Sendable (String) -> (any Error)?)?
    private let lock = NSLock()
    private var callerFlags: [InputID: @Sendable () -> Bool] = [:]

    init(drainFlag: KeeperDrainFlag, notedFailure: KeeperNotedFailure) {
        self.drainFlag = drainFlag
        self.notedFailure = notedFailure
    }

    /// Registers `caller`'s flag (the flow's begin), or removes it with nil (its end).
    func setCallerFlag(_ caller: InputID, _ flag: (@Sendable () -> Bool)?) {
        lock.withLock { callerFlags[caller] = flag }
    }

    func callerFlag(_ caller: InputID) -> Bool {
        lock.withLock { callerFlags[caller] }?() ?? false
    }

    /// The join flow's rows (#954 5b-2b): the calls' non-plain parts, by attempt number.
    private var joinRows: [UInt64: KeeperJoinCallRow] = [:]

    func withJoinRows<T>(_ body: (inout [UInt64: KeeperJoinCallRow]) -> T) -> T {
        lock.withLock { body(&joinRows) }
    }
}
