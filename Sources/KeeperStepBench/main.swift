// KeeperStepBench (#1097 §8, §10): the keeper's action path, for the per-action instruction count
// on the measurement host (Benchmarks/KeeperStepBench/run.sh, gate.sh) and, from #1097 PR C, the
// symbol check of the concrete keeper. Usage: KeeperStepBench <plain|resolved> [actions]
// Release builds only: debug numbers mean nothing.

import Foundation
import SwiftStateTurns

// A keeper that runs its step path unspecialized stops the process, in a build where the detector
// runs (`-c release -Xswiftc -assert-config -Xswiftc Debug`; see `TurnDiagnostics`). Elsewhere this
// has no effect. Until #1097 PR C the keeper is generic, so that build stops at its first batch.
TurnDiagnostics.unspecializedStepMode = .fatal

let args = CommandLine.arguments
guard args.count > 1, let kind = BenchKind(rawValue: args[1]) else {
    FileHandle.standardError.write(Data("usage: KeeperStepBench <plain|resolved> [actions]\n".utf8))
    exit(2)
}
let actions = args.count > 2 ? Int(args[2]) ?? 200_000 : 200_000
let checksum = try await keeperStepBenchRun(kind: kind, actions: actions)
print("kind=\(kind.rawValue) actions=\(actions) checksum=\(checksum)")
