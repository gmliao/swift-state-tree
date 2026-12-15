# P7: the terminal record's order and its hashes (#1568 rev 0.4, Review shoulds 3 and 4)

A source excerpt at #1568's head (`.out`), no run: the order is the source order of one
synchronous segment, which nothing can interleave.

- The terminal entry is enqueued first (`LandKeeper.swift:5557`), then, inline in the same
  failing segment and before any flush, the pending inputs are dropped (`:5558`), the action
  jobs cancelled (`:5559`) and the players and membership cleared (`:5564–5567`). So a terminal
  snapshot taken "in the failing step's flush" would see the cleared state; it must be taken
  where the terminal entry is, before `:5558`.
- The terminal entry carries no `stateHash`: `ReevaluationTickRecord(tickId:landFailure:)`
  leaves the init's `stateHash: String? = nil` (`ActionRecorder.swift:581–583`). The keeper's
  state hashes come from the tick body (`LandKeeper.swift:6700`) and the initialization record
  (`:7549`), and only when `enableLiveStateHashRecording` is on.
