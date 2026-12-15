# P2: review counterexamples against rev 0.1 (Codex on #1568)

A throwaway Swift Testing suite, `Tests/SwiftStateTurnsTests/TurnJournalReviewTests.swift`, opt-in
through `JOURNAL_REVIEW=1`, copied into the tree for one run and removed (not committed). Run on
#1568's head after `swift build --build-tests`:

    JOURNAL_REVIEW=1 swift test --skip-build --filter TurnJournalReviewTests

Its four tests:

- `uniqueOrdinal`: two boundary mails then an input, recorded through `MailReplayTests.liveThenReplay`;
  expects two distinct `MailRecordKey` step ordinals among the records. Red: the two mail steps
  share the ordinal of the step they precede (`TurnActor.swift:293-302`).
- `missingTake`: a mid-step take of a posted mail, replayed with the take removed from the record;
  expects a replay divergence. Red: the output changes (`took R` to `took`) and nothing diverges
  (`TurnCore.swift:662-666`).
- `activeFlow`: a flow parked on a five-second `.after` link, then completed; expects
  `FlowHarness.violations(after: parked)` to be empty. Red: the parked instance is reported.
- `fieldFallback`: expects `FlowTable<FlowProbeMachine>` to be `Equatable` or `Hashable`. Red: neither.
