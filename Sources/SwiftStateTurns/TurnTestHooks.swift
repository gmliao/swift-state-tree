// Sources/SwiftStateTurns/TurnTestHooks.swift

/// The hooks a test installs on a core (`TurnCore.hooks`): every place the core calls out to
/// a test is a field here, and nowhere else. `TurnCore.onDiagnostic` isn't one: it is an
/// observer that the package's adopters set (the runtime detector's `TurnDiagnostics`), and it
/// stays on the core. Each is nil unless a test sets it, and the core
/// checks it where it is called: one nil check, no other cost. An observing hook runs on the
/// actor, inside the core's own code, and must not send, query or step; a holding one returns
/// a closure that the core's job awaits before it goes on.
///
/// The pattern is a set of named test seams kept in one value (as `HoldPoints` is for an actor's
/// awaits in SwiftStateTree). `HoldPoints` isn't used here: its one hook is async and keyed by
/// a point, and most of these run synchronously inside a step's driver, where nothing can
/// await, and take or return different things.
///
/// Each field keeps `ForTesting` in its name, so the hooks ratchet
/// (`scripts/check-fortesting-ratchet.py`) still counts every one of them, here.
@usableFromInline
package struct TurnTestHooks {
    /// Called on the actor at each wake of the core's timer that isn't foreign, with
    /// whether it was superseded, before it steps anything. Observe-only, as
    /// `onContinuationJobForTesting`; one nil check per wake.
    @usableFromInline package var onTimerWakeForTesting: ((_ superseded: Bool) -> Void)?

    /// Called where a quiescence wait registers, after its re-check and before the entry,
    /// so a test can see on which executor that runs.
    @usableFromInline package var onQuiescenceRegistrationForTesting: (() -> Void)?

    /// Called once at the start of each continuation job's synchronous entry
    /// (`continueBatch`), after the job's charge and any yield (`ownJob`, #1076), before it takes
    /// the due follow-ups, in every build configuration; a test sees the job boundaries with it.
    /// It runs on the actor, between steps, after the job's flag clears and before the job takes
    /// the due follow-ups. Observe-only: a hook that called `send` or `query` would run a nested
    /// segment there, ahead of the capture. It costs one nil check per job, not per segment.
    @usableFromInline package var onContinuationJobForTesting: (() -> Void)?

    /// Called on the actor in the epilogue, after the segment's last check and before its
    /// closing check, so a test can post there (#1093). Debug builds call it.
    @usableFromInline package var onBeforeCloseCheckForTesting: (() -> Void)?

    /// Called on the actor when an edge wake's job starts, after its count; the closure it
    /// returns is awaited there, so a test can hold that wake (#1093). Debug builds call it.
    @usableFromInline package var onEdgeWakeHoldForTesting: (() -> @Sendable () async -> Void)?

    /// The same for a continuation job, so a test can land an entry (a worker's return)
    /// between a capped batch and its continuation (#1136). Debug builds call it.
    @usableFromInline package var onContinuationHoldForTesting: (() -> @Sendable () async -> Void)?

    /// Called on the actor when a nested entry's step emitted outputs (#1625 PR C): a step run
    /// inside another member's borrow, whose outputs are delivered only after that borrow.
    /// Observe-only, one nil check per drained output batch in a nested entry.
    @usableFromInline package var onNestedOutputForTesting: (() -> Void)?

    /// Called on the actor at each mailbox check, after it reads its watermark and before
    /// its first removal, so a test can post there. Observe-only, apart from `post`.
    @usableFromInline package var onMailboxCheckForTesting: (() -> Void)?

    /// Called on the actor at the start of each mailbox wake's synchronous entry
    /// (`mailboxWoke`), after the job's charge and any yield (`ownJob`, #1076), before its mailbox
    /// take; a test sees the wake boundaries with it. Observe-only.
    @usableFromInline package var onMailboxWakeForTesting: (() -> Void)?

    /// Called on the actor when the epilogue schedules a remainder wake (for mail a spent
    /// budget left, or that a closing check found, #1093), so a test counts it as it is
    /// scheduled. The closure it returns is awaited at the start of that wake's task, before it
    /// hops onto the actor, so a test can hold the wake.
    @usableFromInline package var onRemainderWakeForTesting: (() -> @Sendable () async -> Void)?

    /// Called on the actor at an entry's boundary (`entryBoundary`), after its mailbox take
    /// and ordinal and before its own work, so a test can post there: a completion, a deadline, a
    /// timer, a gate's return, a cancellation and a withdrawn release's refusal (none for a stale
    /// arrival, which takes no ordinal). Observe-only, apart from `post`.
    @usableFromInline package var onEntryBoundaryForTesting: (() -> Void)?

    /// Called on the actor right before a published reply resumes its caller (the
    /// drain's replies phase, a barrier caller's released answer, a plain withdraw), so a check
    /// sees the order of resumes against flushes and steps from inside the segment. Observe-only.
    @usableFromInline package var onResumeForTesting: ((InputID) -> Void)?

    #if DEBUG
    /// Counts creation, not the later execution observed by onContinuationJobForTesting.
    @usableFromInline package var onContinuationLaunchForTesting: (() -> Void)?
    /// Called in a deadline's entry right after it closed `request` with `.deadline`,
    /// before its `handleAbandoned` steps, so a test can post mail that steps in between (#954
    /// step 1, MF-2).
    @usableFromInline package var onDeadlineClosedForTesting: ((RequestID) -> Void)?
    #endif

    @inlinable init() {}
}
