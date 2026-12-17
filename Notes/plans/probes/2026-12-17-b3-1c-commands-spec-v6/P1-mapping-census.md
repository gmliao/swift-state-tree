# P1 — who reads the transport's player mapping, and the writer's order (P-a)

A source census at the header's commit, no execution. It answers:
- whether any non-test code sends `.player` to the transport (none: the adapter and the event pipeline expand `.player` through the adapter's membership, and only `.session` frames reach the transport);
- where transport-level `.player` routing starts (at the join end's mapping commit);
- that the outbound writer has one consumer task performing elements in FIFO order, frames before closes.

Commands (`R` = the header's commit): the `git grep`/`git show | grep` lines in the output's `$` lines' subjects.
