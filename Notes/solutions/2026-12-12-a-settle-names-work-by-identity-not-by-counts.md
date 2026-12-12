---
title: "A test settle names each join and each held worker by its own identity, never by a count of all of them"
module: SwiftStateTreeTesting
date: 2026-12-12
problem_type: testing_practice
component: keeper-test-harness
symptoms:
  - "a join the test made directly stands in for one of the harness's own in \"the begun joins arrived\""
  - "a held run released by a superseded request leaves the held count one off, and the land never settles"
  - "reply(of:) steps one more tick: the settle answered after the keeper replied but before the call's task ended"
root_cause: count_keyed_settle_cannot_tell_calls_apart
resolution_type: design_rule
severity: medium
tags:
  - settle
  - harness
  - identity
  - join
related:
  - "#1154"
  - "#1319"
---

**Problem.** The keeper harness's settle compared counts: joins begun with joins arrived, joins finished with calls ended, and effects in flight less runs held. A count can't say *which* call it counted. A direct join stood in for a begun one. A superseded request's held run made the scalar credit wrong. And "the keeper finished N joins" didn't tell a call whose reply was fixed from one whose task hadn't ended yet (P8 in `Notes/plans/2026-12-11-core-settle.md`).

**Root cause.** A count is shared by every caller, so it answers "how many", never "this one". Any interleaving that moves one caller's count past another's turns into an extra tick, a false refusal, or a hang.

**Fix (#1154 PR 2).**
- The settle is the turn core's check (`KeeperModel.harnessSettle`), in one read.
- A held worker parks by identity: its flow filing, or the harness's own ticket for an untracked run (`TurnParkKey`). It is credited only while parked.
- A join is marked by its session in the keeper's own segments: `KeeperHarnessSeams.joinTaken` at intake (or at the refusal before it), and `joinReplied` in the step that fixes the reply.
- The session works as the identity because the harness never reuses one. For the same reason it works for the adapter-attached form, where the harness holds no keeper handle.

**Prevention.**
- When a test driver waits for "its" calls, key the wait by the call's identity (a session, a filing, a handle), set in the segment that acts, and never by a global count.
- Pin it with a row that holds one call's task past the keeper's answer (`replyFixedInTheKeepersStep`), and one that makes a call the driver didn't begin (`foreignJoinIsRefused`, now "waited for, not refused").
