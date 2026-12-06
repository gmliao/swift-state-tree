// The turn core's process-wide diagnostics (#1097 §8.1): a step path that runs unspecialized.

import Foundation

/// Process-wide reports from the turn core, for its adopters' builds and tools.
///
/// **An unspecialized step path.** The core's step path (``TurnActor``'s driver and
/// ``TurnCore``'s step) is `@inlinable`, and is fast only where the compiler specializes it on a
/// concrete actor type. An actor that is generic and declared in one module, but instantiated from
/// another (a library's `actor Room<State>: TurnActor`, used by an app), runs the generic copy:
/// every step pays for generic metadata, several times the specialized cost, and nothing fails.
/// The rule that avoids it: a machine and its actor are non-generic, and an adopter's own types
/// are erased at the machine's edge (a table of operations, or `any P` with `P: PlainData` for
/// values). A generic machine's `handle` compiled in a library also runs generic under a concrete
/// actor; this detector can't see that half.
///
/// **The detector** checks, on each core's first batch, whether its actor type is concrete in the
/// code that runs (`_isConcrete`), and reports a core whose isn't, once per core. It sees a
/// generic actor only, not a generic machine behind a concrete one. Where it runs:
/// - only in a build with SwiftPM's `DEBUG` define unset, and with the debug assert configuration:
///   `swift build -c release -Xswiftc -assert-config -Xswiftc Debug`, an optimized build with
///   the detector on. The check can tell the shapes apart only in optimized code.
/// - not in a debug build (`DEBUG` set): every step path there is the generic copy, so every core
///   would report.
/// - not in a plain release build: the assert configuration is `Release`, and the check folds
///   away, so it costs nothing.
/// - an optimized build with `DEBUG` defined has it off: an accepted false negative.
/// - a build outside SwiftPM at `-Onone` (plain `swiftc`, CMake) defines no `DEBUG`, so the
///   detector runs there and reports every core. Define `TURNS_UNSPECIALIZED_CHECK_OFF` to turn it
///   off in such a build.
public enum TurnDiagnostics {
    /// What a report of an unspecialized step path does.
    public enum UnspecializedStepMode: Sendable, Equatable {
        /// Calls ``unspecializedStep`` if set, else writes one line to standard error. The default.
        case log
        /// As `log`, then stops the process: for a benchmark or a check that must not run
        /// unspecialized.
        case fatal
    }

    /// One core whose step path ran unspecialized.
    public struct UnspecializedStep: Sendable, Equatable {
        /// The actor's type, as `String(reflecting:)` names it.
        public let actorType: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var mode = UnspecializedStepMode.log
    nonisolated(unsafe) private static var hook: (@Sendable (UnspecializedStep) -> Void)?
    nonisolated(unsafe) private static var reports = 0

    /// What a report does. Set it before the first core runs; a core reports once, on its first
    /// batch.
    public static var unspecializedStepMode: UnspecializedStepMode {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }

    /// Called with each report, instead of the standard-error line. Called on the reporting
    /// core's actor, in its first batch: it must not call back into that actor.
    public static var unspecializedStep: (@Sendable (UnspecializedStep) -> Void)? {
        get { lock.withLock { hook } }
        set {
            // The old hook is released after the unlock: a capture's `deinit` may read
            // `TurnDiagnostics`, and the lock isn't recursive.
            let old = lock.withLock { () -> (@Sendable (UnspecializedStep) -> Void)? in
                defer { hook = newValue }
                return hook
            }
            _ = old
        }
    }

    /// How many cores have reported in this process. A check that runs a deliberately generic
    /// actor reads it to prove the detector is compiled in and armed.
    public static var unspecializedStepsReported: Int {
        lock.withLock { reports }
    }

    /// Whether the detector is compiled into SwiftStateTurns' own module, under that module's
    /// build settings (see the type's doc for when); the compiler folds the answer when it builds
    /// the module. The step path is inlined into the adopter's module and compiled under its
    /// settings, so only a core that reports (a canary) proves the inlined check is armed there.
    public static var unspecializedStepCheckCompiled: Bool {
        #if !DEBUG && !TURNS_UNSPECIALIZED_CHECK_OFF
        return _isDebugAssertConfiguration()
        #else
        return false
        #endif
    }

    /// The step path's report, once per core. Out of line: the step path inlines only the check.
    @usableFromInline @inline(never)
    static func noteUnspecializedStep(_ actorType: Any.Type) {
        let report = UnspecializedStep(actorType: String(reflecting: actorType))
        let (mode, hook) = lock.withLock { () -> (UnspecializedStepMode, (@Sendable (UnspecializedStep) -> Void)?) in
            reports += 1
            return (self.mode, self.hook)
        }
        if let hook {
            hook(report)
        } else {
            FileHandle.standardError.write(Data("SwiftStateTurns: \(report.actorType) runs its step path unspecialized (a generic actor instantiated from another module); see TurnDiagnostics\n".utf8))
        }
        if mode == .fatal {
            fatalError("SwiftStateTurns: \(report.actorType) runs its step path unspecialized (TurnDiagnostics.unspecializedStepMode is .fatal)")
        }
    }
}
