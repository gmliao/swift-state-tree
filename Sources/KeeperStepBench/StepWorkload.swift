#if KEEPER_STEP_BENCH
import Foundation
import Logging
import SwiftStateTree
@_spi(Diagnostics) import SwiftStateTreeTransport

enum StepWorkload: String {
    case clean = "clean-answer"
    case dirty = "dirty-output"
    case churn = "join-churn"
}

private enum BenchFailure: Error {
    case wrongTicket, incompleteJoin, incompleteDrain, wrongStepCounts
}

/// Count the writer's ordered response and first sync for each fresh session.
private actor StepSink: Transport {
    var delegate: TransportDelegate?
    private(set) var pairs = 0
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}

    func sendSessionFrames(_ frames: [SessionFrame]) async {
        if frames.count == 2, frames[0].sessionID == SessionID("s\(pairs)"),
           frames[1].sessionID == frames[0].sessionID, frames[0].data == Data([1]), !frames[1].data.isEmpty {
            pairs += 1
        }
    }
}

func runStepWorkload(_ mode: StepWorkload, count: Int) async throws {
    var logger = Logger(label: "bench")
    logger.logLevel = .critical
    let keeper = LandKeeper(definition: benchDefinition(), initialState: BenchState(),
                            autoStartLoops: false, landID: "keeper-step-bench", logger: logger)
    let sink = StepSink()
    let adapter = TransportAdapterBenchmarkHandle(keeper: keeper, transport: sink,
                                                  landID: "keeper-step-bench", logger: logger)
    try await keeper.attachTransport(adapter.keeperTransport).get()
    // Attaching can finish before the eager initialization task runs. Keep its step outside the count.
    try await keeper.initialize()
    let attachment = await keeper.beginStepBenchmark(emit: mode == .dirty)
    var checksum = 0
    switch mode {
    case .clean, .dirty:
        for _ in 0..<count {
            guard await keeper.syncTurnTicket(attachment: attachment) == attachment.ticket else {
                throw BenchFailure.wrongTicket
            }
            checksum += 1
        }
    case .churn:
        let player = PlayerSession(playerID: "p", deviceID: "dev", metadata: [:], isVerified: true)
        for i in 0..<count {
            let session = SessionID("s\(i)"), client = ClientID("c\(i)")
            await adapter.onConnect(sessionID: session, clientID: client)
            guard let joined = try await adapter.performJoin(
                playerSession: player, clientID: client, sessionID: session, authInfo: nil,
                joinResponse: { _, _ in Data([1]) }
            ), joined.sessionID == session else { throw BenchFailure.incompleteJoin }
            await adapter.onDisconnect(sessionID: session, clientID: client)
            checksum += 1
        }
        guard await adapter.waitForOutboundDrain(), await sink.pairs == count else { throw BenchFailure.incompleteDrain }
    }
    let steps = await keeper.endStepBenchmark()
    await keeper.forceShutdown()
    guard mode == .churn
        ? (count == 0 ? steps.completed == 0 : steps.completed >= count)
        : steps.completed == count && (mode == .clean ? steps.cleanAnswers : steps.dirtyOutputs) == count
    else { throw BenchFailure.wrongStepCounts }
    print("kind=\(mode.rawValue) operations=\(count) steps=\(steps.completed) clean=\(steps.cleanAnswers) dirty=\(steps.dirtyOutputs) checksum=\(checksum)")
}
#endif
