// KeeperStepBench (#1097 §8, §10): the keeper's action path, for the per-action instruction count
// on the measurement host (Benchmarks/KeeperStepBench/run.sh, gate.sh) and, from #1097 PR C, the
// symbol check of the concrete keeper. Usage: KeeperStepBench <plain|resolved> [actions] | adapter [steps] | canary | layout
// Release builds only: debug numbers mean nothing.
//   canary: the detector's canary for the fatal job (scripts/check-turns-inlinable.sh). It runs
//   `TurnsUnspecializedCanary`, a generic actor from SwiftStateTurns, and exits 0 only when the
//   detector is compiled in and reported it exactly once; else it exits 1. So it passes in the
//   detector's build and fails in a plain release build (the job's negative leg).

import Foundation
import SwiftStateTurns

// A keeper that runs its step path unspecialized stops the process, in a build where the detector
// runs (`-c release -Xswiftc -assert-config -Xswiftc Debug`; see `TurnDiagnostics`). Elsewhere this
// has no effect. Until #1097 PR C the keeper is generic, so that build stops at its first batch.
TurnDiagnostics.unspecializedStepMode = .fatal

let args = CommandLine.arguments
if args.count > 1, args[1] == "layout" {
    // The gate's record of whether the land's state fits an existential's inline buffer (three
    // words) or lives in a box once the keeper holds it as `any StateNodeProtocol`.
    let size = MemoryLayout<BenchState>.size
    let buffer = 3 * MemoryLayout<Int>.size
    print("layout: BenchState size=\(size) stride=\(MemoryLayout<BenchState>.stride) inline-buffer=\(buffer) \(size <= buffer ? "inline" : "boxed")")
    exit(0)
}
if args.count > 1, args[1] == "canary" {
    // The canary must report, so the mode is `log`, with a hook that counts.
    TurnDiagnostics.unspecializedStepMode = .log
    let reported = CanaryReports()
    TurnDiagnostics.unspecializedStep = { reported.add($0.actorType) }
    let canary = TurnsUnspecializedCanary<Int>()
    let answer = try await canary.ping(7)
    let names = reported.names
    guard TurnDiagnostics.unspecializedStepCheckCompiled, answer == 7, names.count == 1,
          names[0].contains("TurnsUnspecializedCanary") else {
        FileHandle.standardError.write(Data("canary: FAILED: compiled in \(TurnDiagnostics.unspecializedStepCheckCompiled), answer \(answer), reports \(names)\n".utf8))
        exit(1)
    }
    print("canary: the detector is compiled in and reported \(names[0]) once")
    exit(0)
}
if args.count > 1, args[1] == "adapter" {
    // The transport adapter's core (#546 B2-3): its step path for the symbol check, and with the
    // detector fatal, a run that must not stop.
    let steps = args.count > 2 ? Int(args[2]) ?? 2000 : 2000
    let done = await adapterStepBenchRun(steps: steps)
    // Each step is a send that runs a segment of its own; the count is 0 in an optimized build.
    print("kind=adapter steps=\(done.steps) segments=\(done.segments)")
    exit(0)
}
#if KEEPER_STEP_BENCH
if args.count > 1, let mode = StepWorkload(rawValue: args[1]) {
    guard args.count == 3, let count = Int(args[2]), count >= 0 else {
        FileHandle.standardError.write(Data("usage: KeeperStepBench <clean-answer|dirty-output|join-churn> <count>\n".utf8))
        exit(2)
    }
    do {
        try await runStepWorkload(mode, count: count)
    } catch {
        FileHandle.standardError.write(Data("KeeperStepBench: \(error)\n".utf8))
        exit(1)
    }
    exit(0)
}
#endif
guard args.count > 1, let kind = BenchKind(rawValue: args[1]) else {
    FileHandle.standardError.write(Data("usage: KeeperStepBench <plain|resolved> [actions] | adapter [steps] | canary | layout\n".utf8))
    exit(2)
}
let actions = args.count > 2 ? Int(args[2]) ?? 200_000 : 200_000
let checksum = try await keeperStepBenchRun(kind: kind, actions: actions)
print("kind=\(kind.rawValue) actions=\(actions) checksum=\(checksum)")

/// The canary's reports, from the detector's hook.
final class CanaryReports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ name: String) { lock.withLock { stored.append(name) } }
    var names: [String] { lock.withLock { stored } }
}
