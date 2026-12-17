# P4 — source facts behind Review's S1–S3 on spec v6

A source census at the header's commit, no execution. It establishes:
- **S1:** only WebSocketTransport implements the connection ledger; every other transport, the test ones included, keeps the default (`nil`, not known).
- **S2:** a flow round's apply gets the model and the frame, but no `Turn`. The lag end and the inbound end are model-only. The actions end retires awaiting actions by ending their keys. A mail step can end a key.
- **S3:** the keeper has no nonisolated post for a sync request (only the entry relist). The adapter's `requestSyncTurn` task path exists. The lag epoch is model state, and its change ends the lag syncs.

Commands (`R` = the header's commit): the `git grep`/`git show | grep` lines in the output's `$` lines' subjects.
