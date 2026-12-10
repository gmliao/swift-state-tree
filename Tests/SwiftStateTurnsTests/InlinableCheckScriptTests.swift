#if os(macOS) || os(Linux)
import Foundation
import Testing

/// scripts/check-turns-inlinable.sh's matcher and negative control, run on fixed text: neither
/// case builds a bench (Review on #1186: the timer group's control and whole-name types).
struct InlinableCheckScriptTests {
    private func script() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("scripts/check-turns-inlinable.sh"), encoding: .utf8)
    }

    private func shell(_ program: String, _ arguments: String...) throws -> (Int32, String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", program, "inlinable-probe"] + arguments
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }

    @Test("The specialization matcher reads whole type names: a similarly named bench type doesn't count")
    func rejectsLookalikeTimerType() throws {
        let source = try script()
        // The matcher is three functions: the symbol reader, the specialization parser, missing_in.
        let start = try #require(source.range(of: "defined_text_symbols() {"))
        let end = try #require(source.range(of: "\nbinary=\"$(build_bench"))
        let matcher = String(source[start.lowerBound ..< end.lowerBound])
        let required = "(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.fireDeadline("
        let harness = #"""
        set -euo pipefail
        # nm -B's format: address, type (T: a defined text symbol), name. The reader keeps only these.
        nm() { printf '%s\n' '0000000000001000 T fixture' '                 U undefined'; }
        # Fails unless the reader passed on exactly the defined symbol (the U line dropped).
        swift() { [ "$(cat)" = fixture ] || exit 9; printf '%s\n' "$fixture"; }
        """# + "\n" + matcher + #"""

        fixture=$1
        missing_in fixture 'TurnsBench\.(TimerBenchMachine|TimerBenchActor)' "$2"
        """#
        let prefix = "function signature specialization <Arg[1] = Dead> of generic specialization"
        let valid = "\(prefix) <TurnsBench.TimerBenchActor> of \(required)deadline)"
        // The status too: a harness that fails also prints nothing.
        let (status, accepted) = try shell(harness, valid, required)
        #expect(status == 0)
        #expect(accepted.isEmpty)
        let lookalike = "\(prefix) <TurnsBench.TimerBenchActorShadow> of \(required)deadline)"
        let (_, missing) = try shell(harness, lookalike, required)
        #expect(missing == required + "\n")
    }

    @Test("The negative control fails when the timer bench is still specialized without @inlinable")
    func negativeControlRejectsTimerSpecialization() throws {
        let source = try script()
        let variablesStart = try #require(source.range(of: "BENCH_TYPES="))
        let variablesEnd = try #require(source.range(of: "# The adopter's step path"))
        let controlStart = try #require(source.range(of: "# Only stdout is the path;"))
        let controlEnd = try #require(source.range(of: "# The cross-package adopter (case 2)"))
        // The decision code only: the fake check finds a specialization on the timer bench and
        // none on the others.
        let control = source[controlStart.lowerBound ..< controlEnd.lowerBound]
            .replacingOccurrences(of: #""$control/build.log""#, with: "/dev/null")
        let harness = #"""
        set -euo pipefail
        control=.
        build_bench() { printf '%s\n' fixture; }
        missing_in() {
          if [[ "$2" != "$TIMER_TYPES" ]]; then printf '%s\n' "$3"; fi
        }
        """# + "\n" + source[variablesStart.lowerBound ..< variablesEnd.lowerBound]
            + control
        let (status, output) = try shell(harness)
        #expect(status == 1, Comment(rawValue: output))
    }
}
#endif
