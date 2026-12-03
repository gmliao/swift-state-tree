// Tests/SwiftStateTreeTestingTests/DeterminismCheckTests.swift
//
// The determinism check's in-process tests (#854).

import Foundation
import Testing
import SwiftStateTree
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct DetState: StateNodeProtocol {
    @Sync(.broadcast) var counter: Int = 0
    @Sync(.broadcast) var log: [String] = []
    @Sync(.broadcast) var stamp: Double = 0
    @Sync(.broadcast) var scores: [String: Int] = [:]
}

@Payload
struct DetBump: ActionPayload {
    typealias Response = DetAck
    let tag: String
}

@Payload
struct DetAck: ResponsePayload {
    let count: Int
    let at: Double
}

@Payload
struct DetPing: ClientEventPayload {
    let note: String
}

@Payload
struct DetGrant: ServerInputPayload {
    let amount: Int
}

/// A service with state: each call returns the next number. One instance is shared by every
/// keeper the check makes, so A and B read different numbers.
final class DetCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// Counts OnInitialize calls: one per keeper.
final class DetInitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func note() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

enum DetFlaw: String, Sendable {
    /// Deterministic.
    case none
    /// The action writes `Date()` into `stamp`.
    case date
    /// The action writes a shared counter service's next number into `counter`.
    case service
    /// The tick appends the state dictionary's whole iteration order (across processes only).
    case stateDictWalk
    /// The tick appends a handler-local dictionary's whole iteration order (across processes only).
    case localDictWalk
}

func detLand(_ flaw: DetFlaw, id: String = "determinism-test") -> LandDefinition<DetState> {
    Land(id, using: DetState.self) {
        ClientEvents { Register(DetPing.self) }
        Rules {
            HandleAction(DetBump.self) { state, action, ctx in
                state.counter += 1
                state.log.append(action.tag)
                switch flaw {
                case .date: state.stamp = Date().timeIntervalSince1970
                case .service: state.counter = ctx.services.get(DetCounter.self)!.next()
                default: break
                }
                return DetAck(count: state.counter, at: 0)
            }
            HandleEvent(DetPing.self) { state, event, _ in
                state.log.append("ping:\(event.note)")
            }
            HandleServerInput(DetGrant.self) { state, input, _ in
                state.counter += input.amount
            }
        }
        Lifetime {
            OnInitialize { state, ctx in
                ctx.services.get(DetInitCounter.self)?.note()
                for i in 0..<16 { state.scores["k\(i)"] = i }
            }
            // Hourly and stepped by hand: no real tick runs during a test.
            Tick(every: .seconds(3600)) { state, ctx in
                state.counter += ctx.random.nextInt(in: 0..<3)
                switch flaw {
                case .stateDictWalk:
                    state.log.append(state.scores.keys.joined(separator: ","))
                case .localDictWalk:
                    var local: [String: Int] = [:]
                    for i in 0..<16 { local["t\(i)"] = i }
                    state.log.append(local.keys.joined(separator: ","))
                default:
                    break
                }
            }
        }
    }
}

func detTicklessLand() -> LandDefinition<DetState> {
    Land("determinism-tickless", using: DetState.self) {
        Rules {
            HandleAction(DetBump.self) { state, _, _ in
                state.counter += 1
                return DetAck(count: state.counter, at: 0)
            }
        }
    }
}

/// Every input kind, then ticks; an action before ticks 0 and 2.
let detScript: [DeterminismStep] = [
    .join("p1"),
    .join("p2"),
    .action("p1", DetBump(tag: "a")),
    .ticks(2),
    .event("p2", DetPing(note: "hi")),
    .serverInput(DetGrant(amount: 5)),
    .action("p2", DetBump(tag: "b")),
    .ticks(1),
    .leave("p2"),
    .ticks(2),
]

let emptyEnvironment: [String: String] = [:]

@Suite("DeterminismCheck")
struct DeterminismCheckTests {
    @Test("A deterministic land passes 600 ticks of every input kind")
    func deterministicLandPasses() async throws {
        var script = detScript
        script.append(.ticks(595))
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), script: script, ticks: 600,
            environment: emptyEnvironment
        )
    }

    @Test("Date() in an action fails at that action's tick, naming the field")
    func dateFails() async throws {
        let failure = await failure(of: detLand(.date))
        guard case let .diverged(tick, _, inputs, fields, outcome, _) = failure else {
            Issue.record("expected diverged, got \(String(describing: failure))")
            return
        }
        #expect(tick == 0)
        #expect(fields == ["stamp"])
        #expect(outcome == nil)
        #expect(inputs == [#".join("p1")"#, #".join("p2")"#, #".action("p1", DetBump(tag: "a"))"#])
    }

    @Test("A shared counter service fails at the first action, naming counter")
    func sharedServiceFails() async throws {
        var services = LandServices()
        services.register(DetCounter(), as: DetCounter.self)
        let failure = await failure(of: detLand(.service), services: services)
        guard case let .diverged(tick, between, _, fields, _, _) = failure else {
            Issue.record("expected diverged, got \(String(describing: failure))")
            return
        }
        #expect(tick == 0)
        #expect(between == "A and B, session 1")
        #expect(fields == ["counter"])
    }

    @Test("Three keepers per session: OnInitialize runs three times a session")
    func everyKeeperRuns() async throws {
        let counter = DetInitCounter()
        var services = LandServices()
        services.register(counter, as: DetInitCounter.self)
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), services: services, script: detScript, ticks: 5,
            sessions: 3, environment: emptyEnvironment
        )
        #expect(counter.count == 9)
    }

    @Test("inProcess: false runs one keeper, so only the trace compares")
    func traceOnlyRunsOneKeeper() async throws {
        let counter = DetInitCounter()
        var services = LandServices()
        services.register(counter, as: DetInitCounter.self)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("determinism-\(UUID().uuidString)").appendingPathComponent("trace.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), services: services, script: detScript, ticks: 5,
            sessions: 3, trace: url, environment: [DeterminismEnvKeys.traceUpdate: "1"], inProcess: false
        )
        #expect(counter.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("SWIFT_DETERMINISTIC_HASHING set, to any value, is refused")
    func deterministicHashingRefused() async throws {
        for value in ["1", "0", "yes"] {
            let error = await #expect(throws: DeterminismFailure.self) {
                try await DeterminismCheck.run(
                    detLand(.none), initialState: DetState(), script: detScript, ticks: 5,
                    environment: ["SWIFT_DETERMINISTIC_HASHING": value]
                )
            }
            guard case .deterministicHashingSet = error else {
                Issue.record("\(value): expected deterministicHashingSet, got \(String(describing: error))")
                continue
            }
        }
    }

    @Test("A tickless land is refused")
    func ticklessRefused() async throws {
        let error = await #expect(throws: DeterminismFailure.self) {
            try await DeterminismCheck.run(
                detTicklessLand(), initialState: DetState(), script: [.join("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
        }
        guard case .ticklessLand = error else {
            Issue.record("expected ticklessLand, got \(String(describing: error))")
            return
        }
    }

    @Test("ticks: that isn't the script's sum is refused")
    func tickMismatchRefused() async throws {
        do {
            try await DeterminismCheck.run(
                detLand(.none), initialState: DetState(), script: detScript, ticks: 600,
                environment: emptyEnvironment
            )
            Issue.record("expected scriptTickMismatch")
        } catch let DeterminismFailure.scriptTickMismatch(declared, scripted) {
            #expect(declared == 600)
            #expect(scripted == 5)
        }
    }

    @Test("A step prints as written")
    func stepDescription() {
        #expect(DeterminismStep.action("p1", DetBump(tag: "a")).description == #".action("p1", DetBump(tag: "a"))"#)
        #expect(DeterminismStep.ticks(3).description == ".ticks(3)")
        #expect(DeterminismStep.serverInput(DetGrant(amount: 5)).description == ".serverInput(DetGrant(amount: 5))")
    }

    @Test("The public run reads the process environment")
    func defaultEnvironmentIsTheProcesss() {
        #expect(DeterminismCheck.defaultEnvironment == ProcessInfo.processInfo.environment)
    }

    private func failure(
        of definition: LandDefinition<DetState>, services: LandServices = LandServices()
    ) async -> DeterminismFailure? {
        do {
            try await DeterminismCheck.run(
                definition, initialState: DetState(), services: services, script: detScript, ticks: 5,
                environment: emptyEnvironment
            )
            return nil
        } catch let failure as DeterminismFailure {
            return failure
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }
}
