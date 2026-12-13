# D0: credited mail in `TurnMailbox` — a post that a reservation made can't be refused (#546, before B3-3d)

Rev 1.1 (§9: Review's ruling on the credit's lifetime and Codex's shoulds on rev 1, folded with PR 0's code). Rev 1, plan only. Rev 0 (af23cea3) got NOT GO from Review (2 must, 3 should) and Codex (4 must, ~8 should), folded in §8. **The scope narrows to the primitive**: the mailbox's credits and their API. Its adopters — the keeper's land-failure observation, the join's coalesced void wake, and the adapter's `.joinAnswered` — each have a protocol of their own (Codex M1–M3, Review must 2), and they move to B3-3d (#1454 rev 5), which names each one's receiving mailbox, its limit and its rows. D0 promises them a credit that holds a slot and posts once.

Split out of `2026-12-13-b3-3d-one-join-chain.md` rev 4's D0 (Main's and Review's call on #1454), so it lands first as PR 0, and B3-3d cites its contract.

- **Base:** main at ad3d1659. P1 and P2 are standalone `swiftc` probes (output under Probes).
- **Inputs:** #1454 rev 4 §R4 D0; Codex on rev 4 (MF1–MF3, shoulds); Review on rev 4 (shoulds 1, 4); Review and Codex on rev 0 (§8); prior art (§2, cited by public source).

## 1. The problem

B3-3d's owed command carries an obligation that must reach a core's step: a join's answer the router waits for. Today's `post` can be refused when the mailbox is full (`TurnMailbox.append` returns nil at `count >= capacity`; the first pending mail wins). An obligation mail that can be refused can lose its answer. Credited mail is a slot reserved before the work that will post, so the post itself can't fail. Codex's findings on rev 4 that D0 answers:

- **MF1, no bound.** Credits had no limit.
- **MF2, accounting.** The ring infers the head's sequence number from `count` and keeps no per-mail class, so the storage needs a class per slot, three counts, and a spend that moves a reservation to a queued mail in one critical section.

MF3 (the void wake and the failure wake) is an adopter protocol: B3-3d's.

## 2. Prior art

- **Tokio's bounded `mpsc`** (`Sender::reserve`, `Permit::send`; tokio docs, `tokio::sync::mpsc`): a permit is taken from the same semaphore that bounds the queue, so it never passes a full channel; `Permit::send` moves the reserved slot onto the message; dropping an unused `Permit` releases it. Reserve, spend, drop.
- **Akka's system messages** (Akka docs, "Mailboxes"): lifecycle messages bypass the bounded mailbox in a separate queue, bounded only by their closed set of kinds, and run strictly before ordinary mail.
- **Swift's noncopyable types** (SE-0390, SE-0427): a `~Copyable` struct with a `consuming` method ending in `discard self` and a releasing `deinit` is the Swift form of an affine permit. P1 shows why D0 can't use it.

D0 keeps credited mail FIFO with ordinary mail, which neither source does (§3.3).

## 3. Decisions

### 3.1 The bound (MF1)

- `TurnMailbox` gets a second budget fixed at init: `creditLimit` (≥ 0; default 0, so every existing core is unchanged).
- `reserve()` answers nil when `reservedUnspent + creditedQueued == creditLimit`. A credit counts against the limit from its reservation until its mail is taken from the ring (Codex d10), not until its spend. The refusal is an ordinary answer at the reservation, before any work.
- **Storage is `capacity + creditLimit` physical slots**, allocated at init; a spend never allocates.

### 3.2 Accounting (MF2), all under the mailbox's lock

Three counts: `ordinaryQueued`, `reservedUnspent`, `creditedQueued`. **Every mutation of them — reserve, spend, an unspent credit's release, `removeHead` and `removeAll` — happens under the mailbox's one lock** (Codex should, locking), so `reserveMail` is safe from any thread against a concurrent take (Main's question).
- `append` (ordinary `post`) is refused when `ordinaryQueued >= capacity`; a credited mail in the ring takes no ordinary slot.
- `reserve`: `reservedUnspent += 1`. No ring entry.
- spend, in one critical section: check the credit's spent flag and set it, `reservedUnspent -= 1`, `creditedQueued += 1`, append to the ring with the next sequence number. Never refused (a valid unspent credit always has its slot).
- an unspent credit's release (its `deinit`, from any thread): under the lock, if the flag is clear, `reservedUnspent -= 1`.
- `removeHead` and `removeAll` read the slot's class (`slots: [(mail: Mail, credited: Bool)?]`) and decrement that class's count; mail is still moved out under the lock and released after it (a mail's `deinit` may post).
- `count` stays the ring's total (`ordinaryQueued + creditedQueued`), so the head's sequence number is still `lastSequence &- count &+ 1`.
- **The ring's modulus is the physical slot count** (`slots.count`, `capacity + creditLimit`) in every index computation: today's `% capacity` in `append`, `removeHead` and `removeAll` (TurnMailbox:59–62, 91–95, 125–130) would, with `capacity` now the ordinary quota, write a credited mail over live mail (Codex's C=2, K=1 case). Row d11.

### 3.3 Order, budget and replay

- **Order.** A credited mail takes the next sequence number at its spend: FIFO with ordinary mail by post order. A reservation holds no place; an accepted ordinary post can't be overtaken.
- **Budget (Review should 2, Codex's wording).** The per-entry budget stays `capacity`, the ordinary quota, shared across the entry's checks. Credited mail beyond it is stepped FIFO over as many fresh-budget entries as needed, unless an in-step take consumes it first, on a live actor, as ordinary overflow is today: the remainder wake (#1093) schedules the next entry. Rev 0 raised the budget to `capacity + creditLimit`, which would have roughly doubled an adapter's per-entry mail; nothing needs it, because a credit's promise is that its mail is stored, not that it steps in the current entry. Rev 0's "the 1025th mail" case is row d4: the credited mail steps at the next entry, never lost; row d4b is rev 0's refill case, an in-step take consuming it.
- **Replay keys don't change.** `MailRecordKey` is `.before(step: nextOrdinal, index)`, counting hand-outs since the last dispatch across checks, or `.inside(step: currentOrdinal, take: takeIndex)`, keying a whole `takeMail()`; an empty in-step take still advances the take index (TurnMailbox:169–192, 207–219). A credited mail records and replays like any other: its key is where it was handed out, not its sequence number or class (Main's question). Row d5.
- **During a replay** (Codex should f): a credited post from replayed work is stored, not stepped, as an ordinary one: a replay core hands out its record, never physical mail (`mailboxWoke` returns while `mailReplay` is set). Reservations stay physical and the counts move as live. A replay core never turns live (`finishReplay` reports leftover record entries; nothing clears `mailReplay`, TurnCore:627), so physical mail of both classes stays stored to the core's end, and a stored credited mail keeps counting against the limit. Row f.

### 3.4 The credit: structural, one mailbox (Review must 1, Codex M4; P1, P2)

Review's Q1 call: a credit that can only post where it was reserved, by construction. **`public final class MailCredit<Mail: Sendable>: Sendable`** holds its mailbox strongly and posts there:
- `credit.post(_ mail: Mail)`: the spend of §3.2. A credit reserved on mailbox A can't reach mailbox B: there is no API that takes a credit and a mailbox. `TurnActor.post(_:spending:)` is dropped. Same machine type, different land: still A's mailbox, because the credit holds A's instance. P2 shows the generic shape compiles.
- **The wake** (Codex should e): the spend reads the ordinary post's predicate, `count == 0 && !checking`, under the mailbox's lock before the credited append, and runs the wake after the lock is dropped. The closure says where to wake (the actor's `ownJob(.edgeWake)`), never whether. Row e: empty, non-empty, a span checking, after the close.
- **The actor's lifetime (Review's ruling, strong while outstanding).** An unspent credit holds its actor strongly through the wake closure it owns, the shape of today's edge task (TurnActor:177), as Tokio's `Permit<'_, T>` borrows its channel: a credit exists so its post can't be lost, and a weak capture would strand the mail with no core to step it. The mailbox never stores an actor-capturing closure. The spend takes the closure from the credit under the lock and hands it to the edge task; an unspent drop releases the slot and the closure; a spent or dropped credit retains only its mailbox and its flag. The one cycle, an actor storing its own unspent credit, is the adopter's to break in teardown (#1454 rev 5 defines it for the keeper's failure entitlement and the void wake). Rows d13, d13b.
- **A second spend is a precondition failure** (`fatalError`, so the message prints in release; row d8, cloud). The spent flag is read and set under the mailbox's lock.
- **Release vs spend can't race** (Review): `deinit` runs only after the last reference is gone, so it happens-after any spend through that reference; it reads the flag under the lock and releases only an unspent credit. Two credits spent and dropped concurrently move their own counts under the lock (row d12).
- `deinit` reclaims the slot, but it can't discharge the obligation the credit was for (a router answer, a mapping settlement): that is the adopter's, in B3-3d's ownership table (Codex should f).
- Why not `~Copyable` (P1): an escaping `Task` closure can't consume a noncopyable value, captured plainly or with `[c = consume c]`; an `async` function can carry one across an `await`, but the owed command runs in a `Task`; and `discard self` needs trivially-destroyed stored properties, so a credit holding its mailbox strongly can't `discard`.

### 3.5 Adopters (moved to B3-3d)

For #1454 rev 5, which owns them (Review must 2, Codex M1–M3 and shoulds c, f):
- each obligation names its receiving mailbox and that mailbox's `creditLimit`: the adapter's for `.joinAnswered` (sized to the intake's live-attempt bound, Review should 1), the keeper's for its first land failure;
- the refusal at `reserveMail` comes before any attempt mark or mapping;
- the join's coalesced void wake is not a one-shot credit (Codex M2: a second void after the scan passed needs a re-armed entitlement); B3-3d defines it, with the clear-first rule in both consumers and the saturated re-arm row;
- the land-failure note and its submission are distinct effects (Codex M3): B3-3d guarantees the first submission, or makes the credited note carry both, with a row that the land actually fails with no unrelated step;
- the owed join answer's ownership table, with a cancel-after-mapping row.

## 4. Public API (SwiftStateTurns; additive; Main's call at the code PR)

```swift
public final class MailCredit<Mail: Sendable>: Sendable {
    /// Posts `mail` into the slot this credit reserved, on the mailbox it was reserved from.
    /// Never refused; a second call traps.
    public func post(_ mail: Mail)
}

extension TurnActor {
    /// A reservation of one mail slot past the ordinary capacity; nil when the mailbox's
    /// `creditLimit` credits are outstanding (reserved, or posted and not yet taken).
    public nonisolated func reserveMail() -> MailCredit<M.Mail>?
}

// TurnCore.init gains `mailCreditLimit: Int = 0`.
```

`TurnMailbox` changes are `package`. `post(_:spending:)` is gone.

## 5. Rows

- d1: with `creditLimit` k, the (k+1)-th `reserve` answers nil; after one credit is dropped unspent, it succeeds.
- d2: ordinary mail fills `capacity`; a credit still posts and its mail is stepped; an ordinary post still refuses.
- d3: order: ordinary A, credited X spent, ordinary C → stepped A, X, C with consecutive sequence numbers; reserve X, post A, spend X, post C → A, X, C.
- d4: the budget: `capacity` ordinary mails then a credited one in one entry → the credited mail steps at the next entry, scheduled by the remainder wake.
- d5: record and replay (Codex should e, Review should 3): a credited mail posted while the ordinary slots are full; a wrapped ring; a credit across the budget boundary; several checks before one dispatch; an empty then a non-empty in-step take. Keys and grouped payloads match; no divergence.
- d8: a second `post` on one credit: precondition failure, on the cloud (an exit test).
- d9: a credit dropped unspent (its task cancelled before the post) gives its slot back.
- d10: a spent credit still counts against the limit until its mail is taken.
- d11: the wrapped mixed ring (C=2, K=1): A, B in; take A; spend X; post C → B, X, C, through `removeHead` and `removeAll`.
- d12: two credits, one spent and one dropped concurrently, from two threads: the counts are (0, 0, 1), and after the take (0, 0, 0).
- d4b: an in-step take consumes a credited mail past the entry's budget.
- e: the spend's wake predicate: a post into an empty mailbox owns the wake; into a non-empty one, or while a span owes its closing check, it doesn't; after the close it does again.
- f: during a replay, a credited post is stored, not stepped, and stays counted after `finishReplay`.
- d13: the actor's external owner lets go with a credit outstanding; the credit's post is stepped (the actor lived until the hand-off).
- d13b: the same, the credit dropped unspent: its slot is reclaimed and the actor freed.
- Two actors: a credit posts to the mailbox it was reserved from; the other's counts and reservations are untouched (replaces a foreign-credit trap row, which has no call to make).

## 6. Mutants

- M-D0a: `reserve` without the limit → d1 red.
- M-D0b: a spent mail counted as ordinary → d2 red.
- M-D0c: credited mail in a side queue stepped first (Akka's order) → d3 red.
- M-D0d: the limit released at the spend, not the take → d10 red.
- M-D0e: `% capacity` left in one index → d11 red.
- M-D0f: the unspent release outside the lock → d12 red (run under TSan, on the cloud).
- M-D0g: the spend's wake predicate without `!checking` → e red.
- M-D0h: the wake captures the actor weakly → d13 red.
- M-D0i: an unspent drop doesn't release → d1, d9 red.

## 7. Questions

- Q1 (Main, answered by Review's Q1 call): the structural credit, `MailCredit<Mail>.post(_:)`.

## 8. Rev 0 review, folded in rev 1

- **Review must 1 / Codex M4 (a credit spent on another mailbox):** structural (§3.4), P2.
- **Review must 2 / Codex M1–M2 (the void wake):** moved to B3-3d explicitly (§3.5).
- **Codex M3 (note ≠ submission):** moved to B3-3d (§3.5).
- **Review should 1 / Codex should c (per-adopter limits):** B3-3d (§3.5).
- **Review should 2 / Codex should d (budget):** the budget stays `capacity` (§3.3), d4.
- **Review should 3 / Codex should e (replay):** d5 expanded.
- **Codex should a (ring modulus):** §3.2, d11, M-D0e.
- **Codex should b (locking):** §3.2, d12, M-D0f.
- **Codex should f (ownership table):** B3-3d (§3.5).
- **Main's questions:** foreign spend (structural, §3.4); `deinit` from any thread (§3.2, §3.4); `reserveMail` vs a concurrent take (§3.2); the replay key (§3.3).

## 9. Rev 1.1: Review's ruling and Codex's shoulds on rev 1

- **The credit's lifetime:** strong while outstanding (§3.4), Review's ruling over its own weak-capture should, after Codex's must on rev 1 (a weak capture strands an owed answer). Rows d13, d13b; mutant M-D0h.
- **Codex should d (budget wording):** FIFO over as many fresh-budget entries as needed, unless an in-step take consumes it (§3.3); row d4b.
- **Codex should e (the spend's wake):** the ordinary predicate under the lock, the wake after it (§3.4); row e, mutant M-D0g.
- **Codex should f (replay):** a credited post from replayed work is stored, not stepped; a replay core never turns live, so it stays counted (§3.3); row f. Review's row asked that it not count against the next live reservation "once replay ends": no replay core goes live, so the row checks the opposite, which is what the code does.
- **Nit d12:** (0, 0, 1) before the take, (0, 0, 0) after.
- **The foreign-credit row:** replaced by the positive two-actor row.

## Pull requests

- PR 0 (this plan's code): `TurnMailbox`'s classes, counts, credit storage and physical modulus; `MailCredit<Mail>`; `TurnActor.reserveMail`; `TurnCore`'s `mailCreditLimit`; rows d1–d12, mutants M-D0a–f. B3-3d (#1454 rev 5) depends on it.

## Probes

Probes: none — rev 1.1 states Review's ruling and Codex's shoulds; each claim is a row in PR 0's code (its round comment quotes their output), and the replay claim cites TurnCore:627 and `finishReplay`.

Probes: P2 — `Notes/plans/probes/2026-12-13-d0-credited-mail/P2-generic-credit.sh` (sources `P2-generic-credit.swift`, `P2-generic-credit-mismatch.swift`), output `P2-generic-credit.out`, `swiftc -emit-sil` on the dev Mac: a generic final-class `MailCredit<Mail>` holding its mailbox, posted from an escaping `Task`, compiles; a credit takes only its own mail type (P2b fails to compile); no API takes a credit and a mailbox, so same-type misuse has no call to make (§3.4; rev 1).

Probes: P1 — `Notes/plans/probes/2026-12-13-d0-credited-mail/P1-noncopyable-credit.sh` (sources `P1a-task-capture.swift`, `P1b-async-carry.swift`, `P1c-capture-list.swift`, `P1d-class-credit.swift`, `P1e-discard-strong-ref.swift`), output `P1-noncopyable-credit.out`, `swiftc -emit-sil` on the dev Mac: an escaping `Task` can't consume a `~Copyable` credit; an async function can carry one; `discard` needs trivially-destroyed storage; the class credit with an atomic flag compiles (§3.4; rev 0).
