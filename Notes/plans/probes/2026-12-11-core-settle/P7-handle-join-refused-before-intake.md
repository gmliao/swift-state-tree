# P7-handle-join-refused-before-intake (#1154)

The test SettleR1ProbeTests.handleJoinRefusedBeforeIntake: `rigInitLand(fails: true)`. A join through `LandKeeper.makeJoin`; its `waitForIntake` (bounded), its outcome, then the settle.

The prototype and commands are in `P5-settle-outcome-in-one-check.md`.
