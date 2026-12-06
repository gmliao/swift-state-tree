import Foundation
import Testing

/// The deadline-against-the-cap oracle of #1076's stop tests (plan §4, step 1): four instants on
/// one clock, under one lock, frozen at the chain's first terminal transition.
/// - `deadline`: one absolute instant, `window` after the chain's first committed step (its first
///   output's flush), so it can't expire before the chain starts.
/// - `stopSent`: just before the stopper's hop to the actor ("send attempted").
/// - `capped` / `stopStepped`: in the terminal step's flush, whichever ended the chain.
final class ChainOracle: @unchecked Sendable {
    struct Snapshot: Sendable {
        var deadline: ContinuousClock.Instant?
        var stopSent: ContinuousClock.Instant?
        var capped: ContinuousClock.Instant?
        var stopStepped: ContinuousClock.Instant?
    }

    let window: Duration
    private let lock = NSLock()
    private var current = Snapshot()
    private var terminal = false

    init(window: Duration) { self.window = window }

    var snapshot: Snapshot { lock.withLock { current } }

    func publishDeadline() {
        lock.withLock { if current.deadline == nil { current.deadline = .now + window } }
    }

    func noteStopSent() {
        lock.withLock { if !terminal, current.stopSent == nil { current.stopSent = .now } }
    }

    func noteTerminal(capped: Bool) {
        lock.withLock {
            guard !terminal else { return }
            terminal = true
            if capped { current.capped = .now } else { current.stopStepped = .now }
        }
    }

    /// The verdict (plan §4 step 1, r7 S-1): stopped passes; capped more than `grace` after the
    /// deadline is starved, told apart by whether the stop was sent; anything closer is
    /// inconclusive, recorded on its own.
    func verdict(_ label: String, stopped: Bool, steps: Int, grace: Duration, sourceLocation: SourceLocation = #_sourceLocation) {
        guard !stopped else { return }
        let seen = snapshot
        guard let capped = seen.capped, let deadline = seen.deadline else {
            Issue.record("\(label): the chain ended unstopped with no terminal record: \(seen)", sourceLocation: sourceLocation)
            return
        }
        let late = capped - deadline
        guard late > grace else {
            Issue.record("\(label): inconclusive: the chain capped at \(steps) steps \(late) after the deadline, inside the \(grace) grace", sourceLocation: sourceLocation)
            return
        }
        if seen.stopSent == nil {
            Issue.record("\(label): starved: deadline elapsed, no send before the cap (\(steps) steps, capped \(late) after the deadline)", sourceLocation: sourceLocation)
        } else {
            Issue.record("\(label): starved: sent before the cap, not stepped (\(steps) steps, capped \(late) after the deadline)", sourceLocation: sourceLocation)
        }
    }
}
