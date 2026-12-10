// Tests only: what a sync commit's part 3 does for a test (#546 B2-3, B2-D9).

#if DEBUG
/// What the next sync commit runs in its part 3 (`setSyncCommitPart3ProbeForTesting`).
package enum SyncCommitPart3Probe: Sendable {
    /// Reports whether the engine's commit flag is set there.
    case observe(@Sendable (Bool) -> Void)
    /// Emits a log line through the adapter's logger: traps.
    case log
    /// Defers a log line through `logAfterCommit`, as part 3's own lines go: it is emitted
    /// through the adapter's (wrapped) logger after the commit, then reports whether the
    /// engine's commit flag was set at the emission.
    case deferredLog(@Sendable (Bool) -> Void)
    /// Runs a keeper sync turn from there: traps.
    case keeperSyncTurn
}
#endif
