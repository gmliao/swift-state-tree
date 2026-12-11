// Sources/SwiftStateTreeTesting/DeterminismFailure.swift
//
// Why a determinism check failed (#854).

import Foundation

/// Why `DeterminismCheck.run` failed. A thrown error fails a test under Swift Testing and XCTest
/// alike, so the check needs neither framework.
public enum DeterminismFailure: Error, CustomStringConvertible {
    /// Two runs of the same script differed.
    ///
    /// - `tick`: the first tick whose comparison differed, counted from 0. When an input's
    ///   outcome differed before its tick ran, the tick it was applied before.
    /// - `between`: which runs, such as "A and B, session 1", "A and C, session 1" or "this run
    ///   and the trace".
    /// - `inputs`: the steps applied since the previous tick, as written (`DeterminismStep`'s
    ///   description).
    /// - `fields`: the top-level state fields whose values differ. Empty when only an input's
    ///   outcome differed.
    /// - `outcome`: the two outcomes at intake, when an input's outcome differed: accepted, an
    ///   action job started, a server input's outcome, or the error the input threw. Runs
    ///   compare the outcome's kind (a refusal's case, an error's type); this gives the full
    ///   text. An action's response isn't one: a tick land runs the handler in the tick.
    /// - `hashes`: the two state hashes, or the two outcome hashes when only an outcome differed.
    case diverged(
        tick: Int64,
        between: String,
        inputs: [String],
        fields: [String],
        outcome: String?,
        hashes: (String, String)
    )
    /// The trace file doesn't exist, and `SST_DETERMINISM_TRACE_UPDATE` isn't set.
    case traceMissing(URL)
    /// The trace file was written for another script, state type or trace format (or can't be
    /// read), and `SST_DETERMINISM_TRACE_UPDATE` isn't set.
    case traceStale(URL, expected: String, found: String)
    /// `SWIFT_DETERMINISTIC_HASHING` is set: it would hide a hash-order dependency.
    case deterministicHashingSet
    /// The land has no `Tick` handler (a `Tick(every:)` without a body runs it tickless): its
    /// inputs can apply after `stepTickOnce` returns, so a per-tick comparison would race.
    case ticklessLand
    /// `ticks:` isn't the sum of the script's `.ticks` steps.
    case scriptTickMismatch(declared: Int, scripted: Int)
    /// `sessions:` is below 1.
    case invalidSessions(Int)
    /// A run's land failed, its initialization failed, it was destroyed, or its state couldn't
    /// be converted or encoded, so there is nothing to compare.
    case landFailed(run: String, reason: String)
    /// On a tick land a join takes its own tick (#954 5c): the join `step` wasn't answered after
    /// that tick, in run `run`.
    case joinUnanswered(run: String, step: String)

    public var description: String {
        switch self {
        case let .diverged(tick, between, inputs, fields, outcome, hashes):
            var text = "tick \(tick) diverged between \(between) after [\(inputs.joined(separator: ", "))]"
            if !fields.isEmpty { text += ": fields [\(fields.joined(separator: ", "))] differ" }
            if let outcome { text += ": outcomes differ (\(outcome))" }
            return text + " (hashes \(hashes.0), \(hashes.1))"
        case let .traceMissing(url):
            return "no determinism trace at \(url.path); run once with \(DeterminismEnvKeys.traceUpdate)=1 to write it, and commit it"
        case let .traceStale(url, expected, found):
            return "the determinism trace at \(url.path) is for another script or state (fingerprint \(found), expected \(expected)); rerun with \(DeterminismEnvKeys.traceUpdate)=1 to rewrite it"
        case .deterministicHashingSet:
            return "\(DeterminismEnvKeys.deterministicHashing) is set; it would hide a hash-order dependency"
        case .ticklessLand:
            return "the land has no Tick handler; the determinism check compares after each tick"
        case let .scriptTickMismatch(declared, scripted):
            return "ticks: \(declared), but the script's .ticks steps add up to \(scripted)"
        case let .invalidSessions(sessions):
            return "sessions: \(sessions); it must be at least 1"
        case let .landFailed(run, reason):
            return "run \(run) failed: \(reason)"
        case let .joinUnanswered(run, step):
            return "run \(run): the join \(step) wasn't answered at its tick"
        }
    }
}
