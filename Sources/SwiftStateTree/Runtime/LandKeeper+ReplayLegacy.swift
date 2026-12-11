// LandKeeper+ReplayLegacy.swift
//
// The actor-side bodies a re-evaluation keeper still runs: the replay runner's keeper
// (`ReevaluationEngine`, `ReevaluationRunnerImpl`) replays a record through them, outside
// the turn core. Live keepers never reach this file: they run on the turn core (#700).
// #612 redesigns replay on typed inputs and the turn core and deletes this file. Until then
// the reevaluation E2E (0 mismatches) guards it; don't add live behavior here.

import Foundation
import Logging
import SwiftStateTurns

extension LandKeeper {
    /// Re-evaluation: OnInitialize's `validate` threw on the recorded inputs (#593); see
    /// `ReplayFields.replayedInitializeRefusal`.
    package var replayedInitializeRefusal: String? { turnSide.replay?.replayedInitializeRefusal }

    /// The fallback record bytes of `batch`'s actions and client events that hold none, keyed by
    /// sequence, each encode's error kept for its own input: encoded before an input turn's body
    /// holds the model, because the encode runs the payload's `encode(to:)`, user code that must
    /// not run inside the hold (#700 K1b-5a, MF1). An action whose payload didn't decode gets no
    /// entry: its apply throws on the decode first.
    func prepareFallbackRecordBytes(_ batch: [KeeperPendingItem]) -> [Int64: Result<Data, any Error>] {
        KeeperModel.prepareFallbackRecordBytes(behavior, batch)
    }

    /// Throws the initialization's failure, if it failed. Every caller gets the same value: the
    /// entry is read, never taken.
    func throwIfInitializationFailed() throws {
        if let id = model.initializationFailure {
            throw failure(for: id, path: .initialization, sequence: nil)
        }
    }

    func flushOutputs(forTick tickId: Int64) async {
        let toFlush = outputCollector.emittedEvents
            .filter { $0.tickId == tickId }
            .sorted { $0.sequence < $1.sequence }
        if !toFlush.isEmpty {
            // Remove flushed events first to keep deterministic behavior even if downstream awaits.
            outputCollector.emittedEvents.removeAll { $0.tickId == tickId }
        }

        switch behavior.config.mode {
        case .live:
            // A live keeper flushes on its core (K2-3).
            preconditionFailure("LandKeeper: a live keeper's outputs flush on its core")
        case .reevaluation:
            if let sink = turnSide.replay?.reevaluationSink, !toFlush.isEmpty {
                let records = toFlush.map { item in
                    ReevaluationRecordedServerEvent(
                        kind: "serverEvent",
                        sequence: item.sequence,
                        tickId: item.tickId,
                        typeIdentifier: item.event.type,
                        payload: item.event.payload,
                        target: ReevaluationEventTargetRecord.from(item.target)
                    )
                }
                await sink.onEmittedServerEvents(tickId: tickId, events: records)
            }
        }

        // The tick's sync requests (`ctx.requestSyncNow()` and the like) are dropped: in-turn
        // paths take their own, and a re-evaluation keeper's replayed passes make their
        // broadcast-only call where they run (K2-3).
        model.syncRequestsByTick.removeValue(forKey: tickId)
    }

    /// Runs the initialization once; every caller waits for it. Throws `LandInitializationError`
    /// if it failed (#104), to this caller and every later one.
    func ensureInitialized() async throws {
        assert(liveTurns == nil, "LandKeeper: a live keeper runs on its turn core, never through ReplayLegacy (K2-3)")
        try throwIfInitializationFailed()
        if model.didInitialize { return }
        if let task = initializationTask {
            noteInitializationWait()
            await task.value
            try throwIfInitializationFailed()
            return
        }

        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.performInitialization()
        }
        initializationTask = task
        await task.value
        await holds.at(.initializationStarterResumed)
        // `didInitialize` was set by the initialization's last segment, before the task ended,
        // so a waiter that resumes first sees it too (#934).
        initializationTask = nil
        try throwIfInitializationFailed()
    }

    func noteInitializationWait() {
        initializationWaits += 1
        let waits = initializationWaits
        resumeInitializationWaitWatchers { $0.count <= waits }
    }

    func resumeInitializationWaitWatchers(where ready: (_ watcher: (id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)) -> Bool) {
        let resumed = initializationWaitWatchers.filter(ready)
        initializationWaitWatchers.removeAll(where: ready)
        resumed.forEach { $0.continuation.resume() }
    }

    /// Tears the land down after its initialization failed (#104): the normal drain, without the
    /// destroy handlers (`initializationFailure` is set). Started from `performInitialization`,
    /// in a Task of its own: the drain's `forceShutdown` path would otherwise wait for the
    /// initialization it is part of.
    func tearDownAfterFailedInitialization() async {
        await holds.at(.failedInitializationTeardown)
        model.players.removeAll()
        turnSide.playerServices.removeAll()
        model.membership.rejoinReservations.removeAll()
        model.dropPendingInputs(behavior, &turnSide, reason: "initialization failed")
        await shutdownIfIdle(cause: .initializationFailed)
    }

    /// A record's resolver outputs as the replayed handler reads them: each held as recorded, and
    /// decoded by `LandContext`'s subscript with the record's codec when the handler asks (#707).
    /// A record whose numbers were read from JSON (a JSON view, or a 3.x record converted from
    /// one, #1203) gets the integer-to-float allowance, as its recorded events do
    /// (`ReevaluationReplayFrame.integralFloats(for:)`).
    func replayedResolverOutputs(
        _ recorded: [String: ReevaluationRecordedResolverOutput]
    ) -> [String: HeldResolverOutput] {
        let integralFloats = turnSide.replay?.reevaluationSource?.readsJSONRecord ?? false
        return recorded.mapValues {
            .recorded(RecordedResolverOutput(typeIdentifier: $0.typeIdentifier, value: $0.value, integralFloats: integralFloats))
        }
    }

    /// Re-evaluation of a record with an initialize record (format 2.1): OnInitialize runs here,
    /// before tick 0, as in the live run: at the recorded sequence, at tick -1 and with the
    /// recorded resolver outputs. Its events are flushed at tick -1 for the initialize check.
    func replayInitializeBeforeTickZero() async {
        guard behavior.config.mode == .reevaluation,
              let source = turnSide.replay?.reevaluationSource,
              let entry = behavior.ops.initialize,
              let record = try? await source.getInitializeRecord(),
              let recorded = try? await source.getLifecycleEvents(for: 0)
                .first(where: { $0.kind == LifecycleKind.initialize.rawValue })
        else { return }
        let resolverOutputs = replayedResolverOutputs(recorded.resolverOutputs)
        model.sequence.next = record.sequence
        _ = model.sequence.take()
        let ctx = model.makeContext(behavior, turnSide,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID,
            tickId: model.lastCommittedTickId,
            resolverOutputs: resolverOutputs
        )
        do {
            // `invoke` throws only from `validate`, before `apply` writes (#593).
            try model.withHandlerStep(behavior, turnSide, ctx) { m, ctx in
                try runInitialize(entry, &m.state, ctx)
            }
        } catch {
            noteReplayedInitializeRefusal(error)
        }
        turnSide.replay!.replayedInitializeBeforeTickZero = true
        await flushOutputs(forTick: model.lastCommittedTickId)
    }

    /// A replayed OnInitialize's `validate` threw (#593): logged, and kept for the initialize
    /// check (`replayedInitializeRefusal`). Nothing was written, and `validate` emits nothing.
    func noteReplayedInitializeRefusal(_ error: any Error) {
        behavior.logger.error("❌ OnInitialize's validate refused during re-evaluation: nothing is written", metadata: [
            "error": .string(String(describing: error)),
        ])
        turnSide.noteReplayedInitializeRefusal(error)
    }

    /// The initialization's driver (#700 K2-1b): each segment runs in a turn body and returns
    /// the await it needs; the driver performs it and runs the next segment. A segment never
    /// awaits, and keeper state is written only in segments, except the loops' tasks, which are
    /// actor fields until K2-2's core timers.
    func performInitialization() async {
        var request = withTurn { m, side, outputs in m.initializeBegin(behavior, &side, &outputs) }
        while true {
            switch request {
            case let .checkReplayHeader(source):
                // A record whose payloads this replay has no decoder for is refused before
                // anything is replayed (#700 K1a): `ReevaluationRecordPayloadError.noDecoder`.
                // A source whose metadata can't be read is refused too (fails closed). The
                // legacy replay path, until #612.
                var encoding: RecordPayloadEncoding?
                var failure: (any Error)?
                do {
                    encoding = try await source.getMetadata().effectivePayloadEncoding
                    try await behavior.payloadDecoders.check(source)
                } catch {
                    failure = error
                }
                request = withTurn { m, side, outputs in
                    m.initializeAfterReplayHeader(behavior, &side, &outputs, encoding: encoding, failure: failure)
                }
            case .runReplayBeforeTickZero:
                // The legacy replay path, until #612.
                await replayInitializeBeforeTickZero()
                request = withTurn { m, side, outputs in m.initializeFinish(behavior, &side, &outputs) }
            case .runResolvers, .submitRecord, .finish:
                // Requested only by a live initialization, which runs on the core (K2-3).
                preconditionFailure("LandKeeper: a live keeper initializes on its core")
            case .startLoops:
                // In the segment the request came from: no await since its drain check.
                configureLoops()
                let tickLoopConfigured = actorTickLoopConfiguredAt != nil, syncLoopConfigured = syncTask != nil
                withTurn { m, side, outputs in
                    m.initializeDone(behavior, &side, &outputs, tickLoopConfigured: tickLoopConfigured, syncLoopConfigured: syncLoopConfigured)
                }
                resumeInitializationWaitWatchers { _ in true }
                return
            case .done:
                resumeInitializationWaitWatchers { _ in true }
                return
            }
        }
    }

    /// `debugEndWork(_:)` for a caller outside a turn body.
    func debugEndWork() {
        model.debugEndWork(&turnSide)
    }

    /// Returns the entry's error and leaves it; a miss as `takeFailure`.
    func failure(for id: FailureID, path: KeeperFailurePath, sequence: Int64?) -> any Error {
        if let error = turnSide.failures[id] { return error }
        return model.noteFailureMiss(behavior, id, path: path, sequence: sequence)
    }

    func submitServerInputErased(_ input: any ServerInputPayload) async -> ServerInputOutcome {
        do {
            try await ensureInitialized()
        } catch {
            return .refused(.draining)
        }
        // From here to the append, one synchronous segment (S1).
        return withTurn { m, side, outputs in m.serverInputIntake(behavior, &side, &outputs, input) }
    }

    /// A re-evaluation tick's inputs (`runTick`): applies the pending inputs that are ready, in
    /// order (`applyInputs`), then records them. A re-evaluation keeper has no transport (decision
    /// A), so a leave's broadcast-only sync request has nothing to run. The tick flushes the outputs after its handler, so they include its state changes. A live
    /// keeper applies inputs only in turns (#546 L2d); this is the re-evaluation keeper's legacy
    /// tick path until #612.
    ///
    /// An input whose `validate` throws fails alone and the pass goes on (`applyInputs`).
    func processPendingActions() async {
        let executingTickId = model.executingTickIdForPendingItems()
        model.beginPass(behavior)
        var outputs = TurnOutputs()
        let application = model.applyInputs(behavior, &turnSide, &outputs, model.readyPendingItemsInOrder(), executingTickId: executingTickId, reportJoins: { m, side, outputs, results in m.reportJoinsOutsideTurn(behavior, &side, &outputs, results) }, flowInputTurn: KeeperModel.noFlowInputTurn)
        flushOutsideTurn(&outputs)
        let applied = application.applied
        // Numbered in the apply segment, before any read after it (#563).
        _ = model.takePassOrdinal(behavior, applied: applied)
        await holds.at(.turnRecord)
        let recordedActions = applied.recordedActions
        let recordedClientEvents = applied.recordedClientEvents
        let recordedLifecycleEvents = applied.recordedLifecycleEvents
        let recordedServerInputs = applied.recordedServerInputs

        // Record inputs to ReevaluationRecorder
        if let recorder = reevaluationRecorder,
           !recordedActions.isEmpty || !recordedClientEvents.isEmpty || !recordedLifecycleEvents.isEmpty
            || !recordedServerInputs.isEmpty
        {
            // Use the tick ID that was used for processing (nextTickId - 1, since we incremented it before processing)
            let recordingTickId = model.nextTickId - 1
            await recorder.record(
                tickId: recordingTickId,
                actions: recordedActions,
                clientEvents: recordedClientEvents,
                lifecycleEvents: recordedLifecycleEvents,
                serverInputs: recordedServerInputs,
                // A tickless land records them on its pass instead (#586).
                rejected: isTickless ? [] : applied.rejected
            )

            // Flush if needed
            try? await recorder.flushIfNeeded(currentTick: recordingTickId)
        }

    }

    /// Re-evaluation only: replays a tickless frame's inputs pass by pass, in recorded order,
    /// each pass as an input turn (`runInputTurn`, the live drain's turn) with its inputs in
    /// listed order, right after restoring the pass's sequence watermark (#325, #321). Returns
    /// whether a leave asked for a broadcast-only sync; with no transport (decision A) the only
    /// caller discards it, until #612 removes this path.
    ///
    /// Linear in the frame's inputs (a tickless frame holds the whole session): they are indexed
    /// by sequence once, each pass takes its batch from the index, and the turns leave the queue
    /// alone; the frame's inputs are removed from it once, at the end.
    ///
    /// Holds at `.inputDrain` first and submits each turn's record (`.turnRecord`), as the live
    /// drain does; without a hook or a recorder neither suspends. The passes are checked against
    /// every input loaded for the frame before any turn runs: each loaded input must be ready,
    /// carry its own sequence, and be named by exactly one pass; no pass may name anything else;
    /// watermarks must not decrease. OnInitialize's lifecycle input is outside them: it was
    /// replayed before tick 0, and is applied (as a no-op) first. If the queue changed across
    /// the awaits between passes, the index is rebuilt from it, so a pass never applies an input
    /// that is no longer queued. When the passes don't match, no further input of the frame is
    /// applied (they are dropped from the queue) and the mismatch is kept for the engine and the
    /// hosted runner (`takeRecordedPassMismatch(for:)`), which fail the tick: a record whose
    /// order can't be trusted is never replayed in some other order.
    func replayRecordedPasses(_ passes: [ReevaluationRecordedPass], tickId: Int64) async -> Bool {
        await holds.at(.inputDrain)
        let isInitialize: (KeeperPendingItem) -> Bool = { item in
            if case let .lifecycle(lifecycle) = item, lifecycle.kind == .initialize { return true }
            return false
        }
        let initializeItems = model.readyPendingItemsInOrder().filter(isInitialize)
        model.pendingItemScans += model.pendingItems.count
        let inputs = model.pendingItems.filter { !isInitialize($0) }.sorted { $0.sequence < $1.sequence }

        var mismatch: String?
        var bySequence: [Int64: KeeperPendingItem] = [:]
        for item in inputs where mismatch == nil {
            if bySequence.updateValue(item, forKey: item.sequence) != nil {
                mismatch = "the tick holds more than one input with sequence \(item.sequence)"
            } else if item.resolvedAtTick >= model.nextTickId {
                mismatch = "the input with sequence \(item.sequence) resolves at tick \(item.resolvedAtTick), after the tick"
            }
        }
        var named: Set<Int64> = []
        var previousWatermark = Int64.min
        // From record format 3.4 each pass carries its ordinal (#563); they must continue this
        // land's count with no gap, as the live land numbered them.
        let ordinalBase = model.passOrdinal
        for (index, pass) in passes.enumerated() where mismatch == nil {
            if let ordinal = pass.ordinal, ordinal != ordinalBase + Int64(index) + 1 {
                mismatch = "pass \(index) is numbered \(ordinal), expected \(ordinalBase + Int64(index) + 1)"
            } else if pass.ordinal == nil, (turnSide.replay?.replayRecordsPassOrdinals ?? false) {
                // A 3.4 record numbers every tickless pass: a missing ordinal is a malformed record.
                mismatch = "pass \(index) has no ordinal, which a record from 3.4 on always carries"
            }
            if pass.sequenceBefore < previousWatermark {
                mismatch = "pass \(index) starts at sequence \(pass.sequenceBefore), before the previous pass's \(previousWatermark)"
            }
            previousWatermark = pass.sequenceBefore
            if mismatch == nil, (turnSide.replay?.replayRecordsRejected ?? false), let rejected = pass.rejected {
                mismatch = Self.malformedRejected(rejected, inputs: Set(pass.inputs), scope: "pass \(index)")
            }
            for sequence in pass.inputs where mismatch == nil {
                if bySequence[sequence] == nil {
                    mismatch = "pass \(index) names sequence \(sequence), which is not a recorded input of the tick"
                } else if !named.insert(sequence).inserted {
                    mismatch = "sequence \(sequence) is named by more than one pass"
                }
            }
        }
        if mismatch == nil, named.count != bySequence.count {
            let missing = bySequence.keys.filter { !named.contains($0) }.sorted()
            mismatch = "no pass names the recorded inputs \(missing)"
        }

        let executingTickId = model.executingTickIdForPendingItems()
        var initializeOutputs = TurnOutputs()
        var syncBroadcastOnly = model.applyInputs(behavior, &turnSide, &initializeOutputs, initializeItems, executingTickId: executingTickId, reportJoins: { m, side, outputs, results in m.reportJoinsOutsideTurn(behavior, &side, &outputs, results) }, flowInputTurn: KeeperModel.noFlowInputTurn)
            .applied.shouldSyncBroadcastOnly
        flushOutsideTurn(&initializeOutputs)
        // The turns below leave the queue as it is; nothing else changes it during replay, but
        // if something did across an await, the index is rebuilt from what is still queued.
        let queuedCount = model.pendingItems.count
        var queued = bySequence
        for (index, pass) in passes.enumerated() where mismatch == nil {
            if model.pendingItems.count != queuedCount {
                model.pendingItemScans += model.pendingItems.count
                let still = Set(model.pendingItems.map(\.sequence))
                queued = queued.filter { still.contains($0.key) }
            }
            var batch: [KeeperPendingItem] = []
            for sequence in pass.inputs {
                guard let item = queued.removeValue(forKey: sequence) else {
                    mismatch = "pass \(index) names sequence \(sequence), which is no longer queued"
                    break
                }
                batch.append(item)
            }
            if mismatch != nil { break }
            // No await between the restore and the turn: the turn numbers from the watermark.
            restoreSequenceWatermark(pass.sequenceBefore, tickId: tickId, point: "pass")
            _ = takeReplayRejected()
            let outcome = runInputTurn(batch, removingFromQueue: false)
            let replayedRejected = takeReplayRejected()
            if (turnSide.replay?.replayRecordsRejected ?? false),
               let divergence = Self.rejectedDivergence(recorded: pass.rejected ?? [], replayed: replayedRejected) {
                mismatch = "pass \(index): \(divergence)"
            }
            if outcome.syncBroadcastOnly { syncBroadcastOnly = true }
            // Live, a failure applied as an input in this pass ended it there: its inputs'
            // events were never sent, so the replayed pass sends none either (#535 D9).
            if let end = turnSide.replay?.replayFailureEnd, end.tickId == tickId, let failingPass = end.pass, failingPass == model.passOrdinal {
                outputCollector.emittedEvents.removeAll { $0.tickId == tickId && $0.sequence >= pass.sequenceBefore }
            }
            // The pass and the state after it, taken in the segment that applied it, for what
            // the record read after it (`afterPass`, #563).
            let ordinalAfter = model.passOrdinal
            let stateAfter = model.state
            if !outcome.record.isEmpty {
                await submitTurnRecord(outcome.record)
            }
            // Replay has no callers; this clears the turn's outcomes (`inputTurnResults`).
            model.resumeInputTurnWaiters(behavior, &turnSide, for: outcome.appliedItems)
            // The pass's events reach the sink now, not after the frame's last pass, so the
            // sync-output check sees each pass's events before the outputs read after it.
            await flushOutputs(forTick: tickId)
            if let observer = replayPassObserver {
                await observer(ordinalAfter, stateAfter as! State)
            }
        }
        if let mismatch {
            turnSide.replay!.recordedPassMismatches[tickId] = mismatch
            behavior.logger.error("Re-evaluation: the record's passes don't match its inputs", metadata: [
                "tickId": .stringConvertible(tickId),
                "reason": .string(mismatch),
            ])
        }
        // Every input loaded for the frame, applied or (after a mismatch) not, in one scan.
        model.removePendingItems(inputs[...])
        return syncBroadcastOnly
    }

    /// Sets `replayRecordsPassOrdinals` from the record's version (re-evaluation only).
    package func setReplayRecordsPassOrdinals(_ value: Bool) {
        // `?`: a live keeper has no replay fields, and the call writes nothing there, as before the move.
        turnSide.replay?.replayRecordsPassOrdinals = value
    }


    /// Sets `replayRecordsRejected` from the record's version (re-evaluation only).
    package func setReplayRecordsRejected(_ value: Bool) {
        turnSide.replay?.replayRecordsRejected = value
    }


    func takeReplayRejected() -> [Int64] {
        defer { turnSide.replay!.replayRejected = [] }
        return turnSide.replay!.replayRejected
    }

    /// Why a recorded `rejected` list is malformed for inputs `inputs` (#586): it names an input
    /// that isn't one of them, or one twice. Nil when it's well formed.
    static func malformedRejected(_ rejected: [Int64], inputs: Set<Int64>, scope: String) -> String? {
        var seen: Set<Int64> = []
        for sequence in rejected {
            if !inputs.contains(sequence) {
                return "\(scope) lists sequence \(sequence) as rejected, which is not one of its inputs"
            }
            if !seen.insert(sequence).inserted {
                return "\(scope) lists sequence \(sequence) as rejected more than once"
            }
        }
        return nil
    }

    /// How the inputs refused in replay differ from those refused live (#586), or nil.
    static func rejectedDivergence(recorded: [Int64], replayed: [Int64]) -> String? {
        let live = Set(recorded), again = Set(replayed)
        if let sequence = live.subtracting(again).min() {
            return "input \(sequence) was rejected live and applied in replay"
        }
        if let sequence = again.subtracting(live).min() {
            return "input \(sequence) was applied live and rejected in replay"
        }
        return nil
    }

    /// Installs `replayFailureEnd` (re-evaluation only).
    package func setReplayFailureEnd(tickId: Int64, pass: Int64?) {
        turnSide.replay?.replayFailureEnd = ReplayFailureEnd(tickId: tickId, pass: pass)
    }

    /// Re-evaluation only: whether a take found the sequence counter at `Int64.max` (#741). The run
    /// throws `ReevaluationRecordContentError.sequenceExhausted` at its next step boundary.
    package func replaySequenceExhausted() -> Bool {
        model.sequence.exhausted
    }

    /// Installs `replayPassObserver` (re-evaluation only).
    package func setReplayPassObserver(_ observer: (@Sendable (Int64, State) async -> Void)?) {
        replayPassObserver = observer
    }


    /// Re-evaluation: takes why `tickId`'s recorded passes didn't match its inputs, if they didn't.
    package func takeRecordedPassMismatch(for tickId: Int64) -> String? {
        turnSide.replay?.recordedPassMismatches.removeValue(forKey: tickId)
    }

    /// Tests only, re-evaluation keepers: removes the queued input with `sequence`, as a queue
    /// that changed across a replay pass's await would (#1090).
    func removePendingItemForTesting(sequence: Int64) {
        precondition(liveTurns == nil, "removePendingItemForTesting writes a re-evaluation keeper's queue")
        model.pendingItems.removeAll { $0.sequence == sequence }
    }

    /// Re-evaluation only: move the shared sequence counter forward to a recorded watermark.
    ///
    /// The counter is never moved back. If replay has already taken more numbers than live did,
    /// the extra server event shows up in the per-tick server-event comparison instead.
    func restoreSequenceWatermark(_ watermark: Int64?, tickId: Int64, point: String) {
        guard behavior.config.mode == .reevaluation, let watermark else { return }
        if model.sequence.next <= watermark {
            model.sequence.next = watermark
        } else {
            // Replay has taken more numbers than live did; later ticks may mismatch because of
            // this, so log where it started.
            behavior.logger.warning("Re-evaluation sequence counter is past the recorded watermark", metadata: [
                "tickId": .stringConvertible(tickId),
                "point": .string(point),
                "counter": .stringConvertible(model.sequence.next),
                "watermark": .stringConvertible(watermark),
            ])
        }
    }

    func runTick(allowWhenNoTickTask: Bool) async {
        assert(liveTurns == nil, "LandKeeper: a live keeper runs on its turn core, never through ReplayLegacy (K2-3)")
        // Check if task was cancelled before executing tick
        // This prevents ticks from running after shutdown has started
        guard !Task.isCancelled else { return }

        // The loop's tick is starting: a sync firing from now on no longer folds into it.
        if !allowWhenNoTickTask { nextTickDeadline = nil }

        // No tick body starts while frozen; a body already running is drained by `debugFreeze`.
        // Declared first, so it runs last: the in-flight count below ends before the freeze
        // accounting.
        guard model.tickAdmit() == .admitted else { return }
        defer { debugEndWork() }

        // A tickless land in re-evaluation still steps through the recorded ticks: each step
        // applies that tick's recorded inputs and flushes their events under it (#268).
        let tickHandler = behavior.ops.tick

        // Double-check: if tickTask is nil, we're in shutdown, don't run (unless manually stepping)
        if !allowWhenNoTickTask {
            guard tickTask != nil else { return }
        }
        // A tick runs whole or not at all: none starts once the drain has started (a manual
        // step included), and the drain waits for one in flight before it takes the pending
        // inputs and runs the destroy handlers. Same synchronous segment as the start.
        // Re-evaluation: a replayed shutdown ended the replay; stop as past the recorded range.
        if behavior.config.mode == .reevaluation, model.shutdownTurnApplied {
            tickTask?.cancel()
            tickTask = nil
            return
        }
        // `shutdownRequested`: a forced shutdown waits for the tick in flight, then applies its
        // turn; no tick starts in between (#382).
        // The tick's ID is taken BEFORE processing pending actions, so they can execute in this
        // tick; it increments with each tick, for deterministic replay.
        guard let tickId = model.tickStart(turnSide) else { return }
        defer { endTickInFlight() }

        // In re-evaluation mode, stop when we exceed the recorded tick range (prevent simulation beyond record)
        if behavior.config.mode == .reevaluation, let source = turnSide.replay?.reevaluationSource {
            let maxTickId = (try? await source.getMaxTickId()) ?? -1
            if tickId > maxTickId {
                tickTask?.cancel()
                tickTask = nil
                return
            }
        }

        // Recorded sequence watermarks for this tick (re-evaluation only; nil for older records).
        var replayWatermarks: ReevaluationSequenceWatermarks?
        // A tickless land's recorded passes for this tick (3.1 on; empty otherwise).
        var replayPasses: [ReevaluationRecordedPass] = []
        // A tick land's inputs refused live in this tick (3.5 on, #586; empty otherwise).
        var replayFrameRejected: [Int64] = []

        // In re-evaluation mode, load actions, client events, and lifecycle events from ReevaluationSource.
        if behavior.config.mode == .reevaluation, let source = turnSide.replay?.reevaluationSource {
            do {
                replayWatermarks = try await source.getSequenceWatermarks(for: tickId)
                replayPasses = try await source.getPasses(for: tickId)
                replayFrameRejected = try await source.getRejected(for: tickId)
                let recordedActions = try await source.getActions(for: tickId)
                let recordedClientEvents = try await source.getClientEvents(for: tickId)
                let recordedServerInputs = try await source.getServerInputs(for: tickId)
                let recordedLifecycleEvents = try await source.getLifecycleEvents(for: tickId)
                if (turnSide.replay?.replayRecordsRejected ?? false), !replayFrameRejected.isEmpty {
                    let inputs = Set(recordedActions.map(\.sequence) + recordedClientEvents.map(\.sequence)
                        + recordedServerInputs.map(\.sequence) + recordedLifecycleEvents.map(\.sequence))
                    if let reason = Self.malformedRejected(replayFrameRejected, inputs: inputs, scope: "tick \(tickId)") {
                        turnSide.replay!.recordedPassMismatches[tickId] = turnSide.replay!.recordedPassMismatches[tickId] ?? reason
                        behavior.logger.error("Re-evaluation: the record's rejected inputs are malformed", metadata: [
                            "tickId": .stringConvertible(tickId),
                            "reason": .string(reason),
                        ])
                    }
                }

                // Convert recorded actions to KeeperPendingItem
                for recordedAction in recordedActions {
                    // Find the action type handler by matching type identifier
                    guard let handlerPosition = behavior.ops.actions.firstIndex(where: { handler in
                        let actionTypeName = String(describing: handler.actionType)

                        // Direct type name match (e.g., "AddGoldAction" == "AddGoldAction")
                        if actionTypeName == recordedAction.typeIdentifier {
                            return true
                        }

                        // Match last component (e.g., "Module.AddGoldAction" == "AddGoldAction")
                        if actionTypeName.split(separator: ".").last == recordedAction.typeIdentifier.split(separator: ".").last {
                            return true
                        }

                        return false
                    }) else {
                        behavior.logger.warning("Handler not found for recorded action type", metadata: [
                            "typeIdentifier": .string(recordedAction.typeIdentifier),
                        ])
                        continue
                    }

                    // Get the action type from handler (we know it's ActionPayload.Type)
                    let actionTypeAny = behavior.ops.actions[handlerPosition].actionType
                    guard let actionType = actionTypeAny as? any ActionPayload.Type else {
                        behavior.logger.warning("Action type is not ActionPayload", metadata: [
                            "typeIdentifier": .string(recordedAction.typeIdentifier),
                        ])
                        continue
                    }

                    let resolverOutputs = replayedResolverOutputs(recordedAction.resolverOutputs)

                    // Decoded here, once, with the decoder its encoding's transport uses live
                    // (#700 K1a), never the record codec's byte-matching one (#806's class). A
                    // payload that doesn't decode is still queued, and fails when it is applied.
                    let recorded = RecordedPayloadBytes(
                        bytes: recordedAction.payload,
                        encoding: recordedAction.payloadEncoding ?? turnSide.replay!.replayHeaderPayloadEncoding
                    )
                    let decoded = DecodedAction(catching: {
                        let source = try behavior.payloadDecoders.makeSource(recorded.bytes, recorded.encoding)
                        try source.validateRecordable()
                        return try source.decodeAction(actionType)
                    })
                    let pendingItem = KeeperPendingItem.action(
                        KeeperPendingActionItem(
                            sequence: recordedAction.sequence,
                            decoded: decoded,
                            handlerIndex: ActionHandlerIndex(handlerPosition),
                            recorded: recorded,
                            playerID: PlayerID(recordedAction.playerID),
                            clientID: ClientID(recordedAction.clientID),
                            sessionID: SessionID(recordedAction.sessionID),
                            heldResolverOutputs: resolverOutputs,
                            resolvedAtTick: recordedAction.resolvedAtTick
                        )
                    )
                    model.pendingItems.append(pendingItem)
                }

                // Convert recorded client events to KeeperPendingItem: decoded here, as an action is.
                // A descriptor without the decode is decoded with its type, as at intake.
                for recordedClientEvent in recordedClientEvents {
                    let recorded = RecordedPayloadBytes(
                        bytes: recordedClientEvent.payload,
                        encoding: recordedClientEvent.payloadEncoding ?? turnSide.replay!.replayHeaderPayloadEncoding
                    )
                    let payload: KeeperPendingClientEventPayload
                    do {
                        let source = try behavior.payloadDecoders.makeSource(recorded.bytes, recorded.encoding)
                        let descriptor = definition.clientEventRegistry.findDescriptor(for: recordedClientEvent.typeIdentifier)
                        if let decode = descriptor?.decodeClientEvent {
                            try source.validateRecordable()
                            payload = .decoded(try decode(source))
                        } else if let descriptor,
                                  behavior.ops.clientEvent(for: descriptor.type) != nil {
                            payload = KeeperModel.decodeWithDescriptorType(descriptor, source)
                        } else {
                            // No handler: apply skips the event at its lookup, so nothing decodes it.
                            payload = .failed(.undecodable("no handler for \(recordedClientEvent.typeIdentifier)"))
                        }
                    } catch {
                        payload = .failed(RecordedPayloadDecodeFailure(error))
                    }
                    let pendingItem = KeeperPendingItem.clientEvent(
                        KeeperPendingClientEventItem(
                            sequence: recordedClientEvent.sequence,
                            typeIdentifier: recordedClientEvent.typeIdentifier,
                            payload: payload,
                            recorded: recorded,
                            playerID: PlayerID(recordedClientEvent.playerID),
                            clientID: ClientID(recordedClientEvent.clientID),
                            sessionID: SessionID(recordedClientEvent.sessionID),
                            resolvedAtTick: recordedClientEvent.resolvedAtTick
                        )
                    )
                    model.pendingItems.append(pendingItem)
                }

                // Recorded server inputs (#387): replay needs none of the outside work. One this
                // land doesn't declare can't be reproduced: it fails the tick.
                for recorded in recordedServerInputs {
                    guard let handler = behavior.ops.serverInputs[recorded.typeIdentifier] else {
                        let reason = "recorded server input \(recorded.sequence) has type \(recorded.typeIdentifier), which the land doesn't declare"
                        turnSide.replay!.recordedPassMismatches[tickId] = turnSide.replay!.recordedPassMismatches[tickId] ?? reason
                        behavior.logger.error("Re-evaluation: a recorded server input can't be applied", metadata: [
                            "tickId": .stringConvertible(tickId),
                            "reason": .string(reason),
                        ])
                        continue
                    }
                    // Decoded once, here, from the recorded bytes (canonical MessagePack in every
                    // record, #700 K1a). A payload that doesn't decode is still queued: it fails
                    // alone when it is applied, with the error a decode there would throw.
                    let decoded = DecodedServerInput(catching: { try handler.decode(recorded.payload) })
                    model.pendingItems.append(.serverInput(KeeperPendingServerInputItem(
                        sequence: recorded.sequence,
                        typeIdentifier: recorded.typeIdentifier,
                        bytes: recorded.payload,
                        decoded: decoded,
                        resolvedAtTick: recorded.resolvedAtTick
                    )))
                }

                // Convert recorded lifecycle events to KeeperPendingItem
                for recordedLifecycleEvent in recordedLifecycleEvents {
                    if recordedLifecycleEvent.kind == KeeperModel.shutdownLifecycleKind {
                        model.pendingItems.append(.shutdown(KeeperPendingShutdownItem(
                            sequence: recordedLifecycleEvent.sequence,
                            resolvedAtTick: recordedLifecycleEvent.resolvedAtTick
                        )))
                        continue
                    }
                    // A kind this build doesn't know can't be reproduced: it fails the tick,
                    // rather than being replayed as something else.
                    guard let kind = LifecycleKind(rawValue: recordedLifecycleEvent.kind) else {
                        let reason = "recorded lifecycle event \(recordedLifecycleEvent.sequence) has kind \(recordedLifecycleEvent.kind), which this build doesn't know"
                        turnSide.replay!.recordedPassMismatches[tickId] = turnSide.replay!.recordedPassMismatches[tickId] ?? reason
                        behavior.logger.error("Re-evaluation: a recorded lifecycle event can't be applied", metadata: [
                            "tickId": .stringConvertible(tickId),
                            "reason": .string(reason),
                        ])
                        continue
                    }

                    let resolverOutputs = replayedResolverOutputs(recordedLifecycleEvent.resolverOutputs)

                    var lifecycle = PendingLifecycleItem(
                        sequence: recordedLifecycleEvent.sequence,
                        kind: kind,
                        playerID: recordedLifecycleEvent.playerID.map(PlayerID.init),
                        clientID: recordedLifecycleEvent.clientID.map(ClientID.init),
                        sessionID: recordedLifecycleEvent.sessionID.map { SessionID($0) },
                        deviceID: recordedLifecycleEvent.deviceID,
                        isGuest: recordedLifecycleEvent.isGuest,
                        metadata: recordedLifecycleEvent.metadata,
                        heldResolverOutputs: resolverOutputs,
                        resolvedAtTick: recordedLifecycleEvent.resolvedAtTick
                    )
                    // The recorded failure (#1326): replay runs the handler live ran, never the resolvers.
                    lifecycle.resolverFailure = recordedLifecycleEvent.resolverFailure
                    model.pendingItems.append(.lifecycle(lifecycle))
                }
            } catch {
                behavior.logger.error("Error loading actions from ReevaluationSource", metadata: [
                    "tickId": .stringConvertible(tickId),
                    "error": .string(String(describing: error)),
                ])
            }
        }

        // Sequence watermark W1 (before inputs): restored after the source-loading awaits.
        restoreSequenceWatermark(replayWatermarks?.beforeInputs, tickId: tickId, point: "beforeInputs")

        // Process pending actions before tick handler
        // Don't flush outputs yet - defer until after tick handler to ensure
        // outputs include state changes from the tick handler
        // A failing input fails alone; the others and the tick handler still run.
        if replayPasses.isEmpty {
            _ = takeReplayRejected()
            await processPendingActions()
            // A tick land's refused inputs are on its frame (#586); a tickless frame without
            // passes (an older record) has none to compare.
            if behavior.config.mode == .reevaluation, (turnSide.replay?.replayRecordsRejected ?? false), !isTickless,
               let divergence = Self.rejectedDivergence(recorded: replayFrameRejected, replayed: takeReplayRejected()) {
                let reason = "tick \(tickId): \(divergence)"
                turnSide.replay!.recordedPassMismatches[tickId] = turnSide.replay!.recordedPassMismatches[tickId] ?? reason
                behavior.logger.error("Re-evaluation: an input's validate decided differently than live", metadata: [
                    "tickId": .stringConvertible(tickId),
                    "reason": .string(reason),
                ])
            }
        } else {
            // A re-evaluation keeper has no transport (decision A), so a replayed pass's
            // broadcast-only request has no bridge to call (K2-3).
            _ = await replayRecordedPasses(replayPasses, tickId: tickId)
        }
        // Replay of a tick land whose recorded failure ended this tick's inputs ends it the same way.
        let replayEndsHere = behavior.config.mode == .reevaluation && !isTickless && turnSide.replay?.replayFailureEnd?.tickId == tickId
        if failure != nil || replayEndsHere {
            // The land failed in this tick's inputs (#535, a legacy failure arrives here as a
            // `landFailure` item): no tick handler, no state hash, no W2 and no outputs, as the
            // in-turn tick (`runTickTurn`). The inputs applied before it were recorded.
            model.lastCommittedTickId = tickId
            _ = model.takeEmittedEvents(turnSide, forTick: tickId)
            _ = model.syncRequestsByTick.removeValue(forKey: tickId)
            return
        }

        let ctx = model.makeContext(behavior, turnSide,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID,
            tickId: tickId
        )

        // Sequence watermark W2 (before the tick handler). processPendingActions awaits after
        // its item loop, so inputs arriving then may have taken numbers since W1.
        restoreSequenceWatermark(replayWatermarks?.beforeTickHandler, tickId: tickId, point: "beforeTickHandler")

        // The handler runs on the state in place, in one synchronous segment, with the land's
        // generator bound (`withHandlerStep`). A replayed shutdown frame (#382) runs no tick
        // handler: live applied the shutdown as a turn of its own, between ticks. A tickless or
        // shutdown frame binds nothing.
        if !model.shutdownTurnApplied, let tickHandler {
            model.withHandlerStep(behavior, turnSide, ctx) { m, ctx in
                runLifecycle(tickHandler, &m.state, ctx)
            }
        }

        // Update lastCommittedTickId after tick execution completes
        // This represents the world state's current committed tick
        model.lastCommittedTickId = tickId

        // Flush deterministic outputs (emitted events + sync requests) for this tick.
        await flushOutputs(forTick: tickId)

        // Note: Tick handler does NOT trigger automatic network sync
        // Network synchronization is handled separately by the sync mechanism
    }

    /// Runs one turn body. The body gets the turn side and a fresh `TurnOutputs`, both `inout`.
    /// Before this returns, and before any suspension in the caller: the depth drops, the
    /// staged outputs flush (once, in staging order), and the backstop applies a refused
    /// re-entry the body didn't apply. A throwing body flushes the same way.
    ///
    /// The result is fixed before the `defer`s run, so it can't carry anything the flush makes
    /// (a submission's task): `withTurnSubmitting` returns that. The final flush runs on a copy
    /// of the side, so no access to `turnSide` is held while its actions run.
    @discardableResult
    func withTurn<R>(_ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) throws -> R) rethrows -> R {
        assert(liveTurns == nil, "LandKeeper: a live keeper runs on its turn core, never through ReplayLegacy (K2-3)")
        return try KeeperTurnFrame.run(
            sentinel,
            flush: { outputs in flushOutsideTurn(&outputs) },
            lateReentry: { applyLateReentry(since: $0) }
        ) { outputs in
            try body(&model, &turnSide, &outputs)
        }
    }

    /// `withTurn` for a body whose flush makes the submission its caller awaits: the body runs
    /// in an inner scope (the depth drops when it ends), then an explicit flush, and this returns
    /// the turn's last submission (from any of its flushes, `callOut`'s included) with the body's
    /// result. A throw flushes in the `defer` instead.
    func withTurnSubmitting<R>(
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) throws -> R
    ) rethrows -> (result: R, submission: RecorderSubmission?) {
        assert(sentinel.bodyDepth == 0, "turn bodies don't nest")
        var outputs = TurnOutputs()
        let violationsBefore = sentinel.reentryViolations
        var flushed = false
        defer {
            if !flushed {
                let side = turnSide
                side.flush(&outputs)
            }
            applyLateReentry(since: violationsBefore)
        }
        let result: R
        do {
            sentinel.bodyDepth += 1
            defer { sentinel.bodyDepth -= 1 }
            result = try body(&model, &turnSide, &outputs)
        }
        let side = turnSide
        side.flush(&outputs)
        flushed = true
        return (result, outputs.lastSubmission)
    }

    /// Flushes the outputs of a shared helper called outside any turn body (plan §3.2): in the
    /// caller's segment, right after the call, so no effect is dropped or delayed past it.
    func flushOutsideTurn(_ outputs: inout TurnOutputs) {
        let side = turnSide
        side.flush(&outputs)
    }

    /// The backstop: a re-entry refused during a body that didn't apply it (a call not made
    /// through `callOut`). The body's result was already fixed, so this is logged as late.
    func applyLateReentry(since violationsBefore: Int) {
        guard var late = model.applyLateReentry(behavior, &turnSide, since: violationsBefore) else { return }
        flushOutsideTurn(&late.outputs)
        KeeperModel.noteLateReentry(behavior, late.applied)
    }

    /// Submits `record` after every earlier submission (turn order) and returns once it is
    /// recorded. No-op without a recorder. On a tickless land the record ends the turn's
    /// record (#327). It is enqueued before the first `await`, in the caller's synchronous
    /// segment, so it is the turn's last enqueue; the hold (tests) comes after it.
    ///
    /// The submission is staged in its own turn body and flushed before the hold, and this
    /// awaits that exact task, never the tracker's tail after the hold, which could be a later
    /// turn's. Without a recorder there is no task, and the hold is still entered.
    func submitTurnRecord(_ record: ReevaluationTickRecord) async {
        let (_, submission) = withTurnSubmitting { m, _, outputs in
            m.stageRecorderSubmission(behavior, record, endsTurn: isTickless, outputs: &outputs)
        }
        await holds.at(.turnRecord)
        await submission?.taken()
    }

    func endTickInFlight() {
        guard model.tickEnd() else { return }
        let waiters = tickIdleWaiters
        tickIdleWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Returns once no tick is in flight. Called by the drain after `isDraining` is set, so no
    /// new tick starts meanwhile.
    func waitForTickInFlight() async {
        guard model.ticksInFlight > 0 else { return }
        await withCheckedContinuation { tickIdleWaiters.append($0) }
    }

    /// One tickless input turn, synchronous: applies `batch`, takes the events emitted and the
    /// sync requests made, and hands them to the transport with the sync phase when requested.
    /// The outcomes of the applied inputs wait in `inputTurnResults` until the record is in.
    ///
    /// An input P whose `validate` throws is refused alone, as on the legacy path (`applyInputs`):
    /// P's caller gets P's error, and every other input of the batch is applied and its caller
    /// gets its own outcome. P wrote nothing and requested nothing (#586). P is recorded in
    /// order, as rejected, so replay checks it is refused the same way.
    ///
    /// A turn that ends the land (a failure item in the batch, a failure a transport noted
    /// outside the turn, or a failed sync phase) sends nothing, and every consumed caller gets
    /// `landClosed` instead of its outcome. The record keeps those inputs as applied: a recorded
    /// input carries no outcome, so replay has none to compare.
    func runInputTurn(_ batch: [KeeperPendingItem], removingFromQueue: Bool = true) -> KeeperInputTurnOutcome {
        // The record's bytes for an input that holds none are encoded here, before the body
        // holds the model: the encode runs the payload's own `encode(to:)` (#700 K1b-5a, MF1).
        let preparedRecordBytes = prepareFallbackRecordBytes(batch)
        return withTurn { m, side, outputs in
            m.inputTurnBody(behavior, &side, &outputs, batch, removingFromQueue: removingFromQueue, preparedRecordBytes: preparedRecordBytes,
                            flowInputTurn: KeeperModel.noFlowInputTurn, sendFlowReply: KeeperModel.noFlowReply)
        }
    }

    func shutdownIfIdle(cause: LandDestructionCause) async {
        // Destruction runs once; a second caller (the empty-room timer and `forceShutdown`)
        // waits for the one in progress.
        if let drainTask {
            await drainTask.value
            return
        }
        guard model.players.isEmpty else { return }
        // Same synchronous segment as the emptiness check: joins from now on are rejected.
        drainFlag.set(cause: cause)
        model.releaseHeldInputsForDrain(behavior, &turnSide)
        // Clears the leave markers; off the core no join waits on one.
        model.endAllLeavesInFlight(&turnSide)
        // No action job can be delivered any more; their callers get `.landClosed`.
        model.cancelAllActionJobs(behavior, &turnSide)
        let task = Task { await self.drainAfterIdleCheck() }
        drainTask = task
        resumeDrainStartedWaitersForTesting()
        await task.value
    }

    /// The drain's driver (#700 K2-1b): each segment runs in a turn body and returns the await
    /// it needs. After the tick wait no ticket is needed: intake, deliveries and every
    /// lifecycle append are rejected while draining, no tick starts, and no input is pending;
    /// each segment after `drainAfterTicks` asserts that instead of relying on prose.
    func drainAfterIdleCheck() async {
        await holds.at(.drainStart)
        // Cancel tick and sync tasks FIRST to prevent any new ticks/syncs from starting. They
        // are actor fields until K2-2's core timers.
        tickTask?.cancel()
        tickTask = nil
        syncTask?.cancel()
        syncTask = nil

        var request = withTurn { m, side, outputs in m.drainBegin(behavior, &side, &outputs, dropFlowInputs: KeeperModel.noFlowDrop) }
        while true {
            switch request {
            case .waitForTick:
                // No tick starts from now on (`isDraining`); one already running finishes whole.
                await waitForTickInFlight()
                request = withTurn { m, side, outputs in m.drainAfterTicks(behavior, &side, &outputs, dropFlowInputs: KeeperModel.noFlowDrop) }
            case let .runDestroyResolvers(step):
                let result: Result<LandContext, any Error>
                do {
                    result = .success(try await ResolverExecutor.executeResolversWithoutDeadline(
                        executors: step.resolvers,
                        resolverContext: step.resolverContext,
                        landContext: step.ctx
                    ))
                } catch {
                    result = .failure(error)
                }
                request = withTurn { m, side, outputs in m.destroyHandlerResolved(behavior, &side, &outputs, step, result) }
            case let .runAfterFinalize(step):
                // Its outputs are dropped: nothing takes them after the drain began, and one made
                // after an internal await would reach the collector off the keeper (#893).
                let (scoped, scope) = openStepScope(step.ctx, random: step.random, droppingInto: destroyHandlerOutputsDropped)
                await step.handler(step.snapshot, scoped)
                scope.close()
                request = withTurn { m, side, outputs in m.drainAfterFinalize(behavior, &side, &outputs) }
            case .notifyTransport:
                // The destruction's last call to the transport, `onLandDestroyed`, then this
                // instance drops its link to it. The transport (the adapter) holds this keeper,
                // so the link is a reference cycle: kept, it would keep the keeper, its state and
                // the adapter alive after the land is gone (#346). A keeper never attached tells
                // the adapter bound by its first sync request (#546 L2a).
                await (transport ?? boundSyncRequester)?.onLandDestroyed()
                withTurn { m, side, outputs in m.drainFinished(behavior, &side, &outputs) }
                // With no await since the turn: the released stand-in, then the detach, at depth
                // zero (a body's `setTransport` is refused).
                releasedTransport = ReleasedLandTransport(landID: behavior.config.actualLandID ?? definition.id, logger: behavior.logger)
                setTransport(nil)
                return
            }
        }
    }
}
