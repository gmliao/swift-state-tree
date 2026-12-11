# P8-reply-fixed-gap (#1154)

The test SettleR1ProbeTests.replyFixedGap: the call's task is held right after `keeper.join` returns, before it marks itself ended; a settle runs there.

The prototype and commands are in `P5-settle-outcome-in-one-check.md`.
