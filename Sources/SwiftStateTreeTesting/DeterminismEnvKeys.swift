// Sources/SwiftStateTreeTesting/DeterminismEnvKeys.swift

import Foundation

/// The environment variables `DeterminismCheck.run` reads.
public enum DeterminismEnvKeys: Sendable {
    /// Truthy: a run with a trace file writes it, or rewrites it, instead of comparing against it.
    /// Unset, a missing or stale trace fails the check, so it never passes without comparing.
    public static let traceUpdate = "SST_DETERMINISM_TRACE_UPDATE"
    /// Swift's own switch for a fixed hash seed. The check refuses to run while it is set.
    static let deterministicHashing = "SWIFT_DETERMINISTIC_HASHING"
}
