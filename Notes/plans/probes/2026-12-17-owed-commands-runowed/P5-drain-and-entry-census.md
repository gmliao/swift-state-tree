# P5 — the drain, the order class, timerWoke's take, sendAndWait's continuation, the exclusivity guard

A source census at the header's commit (PR B's head), no execution. It checks Review's rulings on rev 0.1:
- `DomainDelivery.drain` starts only with `top == nil` and sets `draining`;
- `DomainBinding.nested` reads `top`;
- `defersDelivery` includes `draining`;
- `drainProducts` defers on `defersDelivery`;
- the batch closure reruns a segment (TA:1358);
- `timerWoke`'s take is the first due deadline's (`takenFor`), which `fireDeadline(taken:)` continues;
- `sendAndWait` makes its continuation inside the actor-isolated method;
- `TurnCore`'s stored vars carry the `TURNS_EXCLUSIVITY_CHECKED` guard.

Commands (`R` = the header's commit): `git show $R:<file> | grep -n -E <pattern>` for each block, with the patterns quoted in the output's `$` lines' subjects.

Answers:
- During a drain, `nested` is false and `defersDelivery` is true. So C8's order class is `defersDelivery`, and a `top`-based check can't see a drain.
- Entries are not functions: `timerWoke` opens the entry that `fireDeadline(taken: true)` ends.
- A `sendAndWait` caller resumes through the actor.
