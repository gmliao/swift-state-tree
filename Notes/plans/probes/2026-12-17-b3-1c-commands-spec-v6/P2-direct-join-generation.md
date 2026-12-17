# P2 — the connection ledger and a direct join with no generation (P-b)

A source census at the header's commit, no execution:
- the transport keeps a lock-protected ledger of live connection generations, read without awaiting it (`isLiveConnection`);
- `mapSession` with a nil generation maps whichever connection is live at the call;
- the ended-direct-start check exists.

Answer: a direct join can read the live generation from the ledger at its deciding round, through a new nonisolated read under the same lock, and pass it to the mapping element. That beats keeping the map before the commit, which after a same-ID reconnect would map the NEW connection.

Commands (`R` = the header's commit): the `git show | grep` lines in the output's `$` lines' subjects.
