# P6-held-canjoin-then-supersede (#1154)

The test SettleR1ProbeTests.heldCanJoinThenSupersede: a tickless rig. CanJoin is held; p1 joins as a and is parked; p1 joins again as b (a newer login), and its CanJoin is parked too; the owner is released; both answers are read; the land is settled again.

The prototype and commands are in `P5-settle-outcome-in-one-check.md`.
