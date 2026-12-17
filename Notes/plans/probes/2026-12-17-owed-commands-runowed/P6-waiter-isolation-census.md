# P6 — which waiters on host APIs can resume before an entry's hand-off

A source census at the header's commit (PR B's head), no execution, done for Review's request on rev 0.2. The question: does any waiter on a host API (TurnActor, LiveLandTurns, TransportAdapter) have a continuation created OUTSIDE the host's isolation and resumed from inside an entry? Such a waiter resumes on its own executor while the hook still waits (P3 case 2's class). The census lists every continuation site and every `Task` value await in those files, with its enclosing declaration, and then the keeper's join-intake signal.

Commands (`R` = the header's commit): `git show $R:<file>` with an awk that prints each listed line and the nearest enclosing `func` or `Task {`; `git show $R:…/KeeperJoinTypes.swift | grep …`; `git grep "waitForIntake()" $R -- Sources Tests`.

Answers:
- **Inside the host's isolation (P3 case 1):** every continuation site in `TurnActor` and `TransportAdapter` is created inside an actor-isolated method, or inside a `Task {}` that inherits the adapter's isolation (TA-adapter:3226, the join's completion). A resumed waiter there runs on the host's executor after the entry ends:
  - `sendAndWait`;
  - `waitForQuiescence`;
  - `awaitJoined`;
  - the adapter's idle and at-rest waiters;
  - the join completion's answer continuation.
- **Created outside, but resumed only downstream of an isolated continuation:** these still run after the hook.
  - `TransportAdapter.completes(by:)` is a `static` helper whose child task resumes it after an adapter barrier wait returns.
  - `admitJoin`'s `completion.value`, and `KeeperJoinHandle.outcome()`: a `Task` whose body awaits the keeper core's `sendAndWait`.
  - `LiveLandTurns`' `task.value` awaits are in `@concurrent` workers or test teardown, which is P3 case 2 already.
- **The one exception found:** `KeeperJoinIntake` (KeeperJoinTypes.swift:112–151). Its continuation is created in nonisolated `wait()`, and it is resumed by `call.intake?.fire()` INSIDE the keeper's `.join` step (KeeperMachine.swift:3932). A `KeeperJoinHandle.waitForIntake()` awaiter therefore resumes on its own executor mid-entry. It belongs in P3 case 2's class. In `Sources`, the API is only defined (KeeperJoinTypes.swift) and mentioned in a doc comment (LandKeeper.swift); its awaiters are all in tests. The keeper's core owes nothing (`Owed == Never`), so no hook runs there today.
