---
title: "A silent no-op that serves legitimate stale calls can hide a lost call: count it by reason, and warn only on the reason that is never legitimate"
module: SwiftStateTree
date: 2026-12-15
problem_type: observability_gap
component: keeper-leave
symptoms:
  - "an entry outlives the session it was left for, with no log above debug"
  - "the keeper's leave returns `.done` for a takeover's stale leave and for a lost leave alike"
root_cause: one_silent_guard_for_stale_and_lost_calls
resolution_type: diagnostic_counter
severity: medium
tags:
  - observability
  - keeper
  - leave
  - stale-calls
related:
  - "#1586"
  - "#1592"
---

**Problem.** `LandKeeper.leaveBegin` drops a leave that doesn't match its entry (no entry, a replaced generation, another client, another session) with a debug log at most. Most of those are legitimate: a stale leave after a takeover, a reconnect, a kick or an earlier leave. #1586 was the other kind: the adapter's disconnect named the entry's own session with a client ID the transport had assigned, not the join's, so the leave was dropped and the entry outlived its connection. Nothing reported it; a test found it.

**Fix.** Count every drop by its reason (`LandKeeper.leaveDrops`, keeper bookkeeping in `KeeperMembership`, outside the state hash), and split the client mismatch by what the leave names: another session (stale, after a takeover), no session (the host's two-argument leave, ambiguous), or the entry's own session. A session ID names one connection (#652), so the last is never a stale leave: it alone logs a warning. A host that reuses session IDs sees this warning on stale leaves (another client rejoined under the same ID, then the first client's stale leave arrives); the adapter's generation check (#911) keeps that case out of its own leaves. An entry with no recorded session counts a client mismatch as another session's. No assert: the other reasons happen in correct runs.

**Prevention.** When a guard returns early for "nothing to do", list who reaches it and probe each: if one caller's reason is a lost operation rather than a stale one, give that reason its own count and a log above debug. One silent branch serving both kinds hides the lost kind.
