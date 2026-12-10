// The flow engine's two debug tripwires (#954 plan §3.4 and §4.8, #1239). Both trap in debug
// builds only; a release build checks nothing and pays nothing.
//
// - `deciding` (the foundation rule, §3.4): a link's `validate` and `apply` run back to back in
//   one segment. The engine sets the core's flag around the two closures; an act that would make
//   the segment wait or hand work to a later step (a request, a timer, a barrier wait, a queued
//   input, untracked work, a follow-up) or the step's end while it is set traps. The flag is
//   the core's: a second core stepped synchronously from inside a decision isn't held by it.
// - The commit flag (D27, §4.8): a step that commits an output runs user code only before its
//   final fail-stop check. The engine sets the flag from the check to the end of the commit (or
//   of the settlement); entering user code while it is set traps. The engine checks its own
//   calls of link and exit bodies; a host checks its entries that run user code (its `LandOps`
//   entries, its log helper, a behavior closure) with `FlowTripwire.userCode(_:)`. The flag is
//   the thread's, on purpose: a nested synchronous call into another core's step from part 3
//   is held by it too (part 3 calls into nothing that runs user code, whichever core owns it);
//   a task started there runs elsewhere and doesn't see it.

#if DEBUG
import Foundation
#endif

/// The foundation rule's trap: `act` ran while a link's `validate` and `apply` were running.
@usableFromInline
func flowDecidingTrap(_ act: String) -> Never {
    fatalError("#954 foundation rule: \(act) between a link's validate and apply; a link that needs to wait is two links")
}

/// The D27 commit flag (#954 §4.8): what a host's entries that run user code check.
package enum FlowTripwire {
    #if DEBUG
    /// Thread-local, not task-local: part 3 runs synchronously on the step's thread and never
    /// suspends, and a task it starts must not inherit the flag.
    private static let key = "SwiftStateTurns.FlowTripwire.committing"

    /// Whether this thread is in a flow step's part 3 (from the final check to the end of its
    /// commit or settlement).
    package static var isCommitting: Bool { Thread.current.threadDictionary[key] != nil }

    /// Runs `body` as part 3: with the flag set, the previous value restored after (so it nests).
    /// The engine's `finishStep` uses it; a host whose own commit runs outside a flow step (the
    /// adapter's sync commit) arms it around that commit's part 3.
    package static func committing<R>(_ body: () throws -> R) rethrows -> R {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[key]
        dictionary[key] = true
        defer { dictionary[key] = previous }
        return try body()
    }
    #else
    package static var isCommitting: Bool { false }

    @inline(__always)
    package static func committing<R>(_ body: () throws -> R) rethrows -> R { try body() }
    #endif

    /// Traps when `entry` (user code: a link or exit body, a `LandOps` entry, a framework log
    /// call, a behavior closure) is entered in a flow step's part 3. Debug builds only.
    @inline(__always)
    package static func userCode(_ entry: @autoclosure () -> String) {
        #if DEBUG
        if isCommitting {
            fatalError("#954 D27: \(entry()) entered after a flow step's final check; part 3 runs framework code only")
        }
        #endif
    }
}
