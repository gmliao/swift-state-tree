# D0: credited mail in `TurnMailbox` — a post that a reservation made can't be refused (#546, before B3-3d)

Rev 0, plan only. Split out of `2026-12-13-b3-3d-one-join-chain.md` rev 4's D0 (Main's and Review's call on #1454), so it lands first as PR 0, and B3-3d cites its contract: `reserve`, `post(_:spending:)`, the bound and the refusal. It folds the findings on rev 4's D0: Codex MF1–MF3 and its shoulds on the 1025th mail, replay keys and credit ownership; Review's should (1) on the coalesced wake and (4) on a `~Copyable` credit.

- **Base:** main at ad3d1659. P1 is a standalone `swiftc` probe (output under Probes).
- **Inputs:** #1454 rev 4 §R4 D0; Codex on rev 4 (MF1–MF3, shoulds); Review on rev 4 (shoulds 1, 4); prior art (cited below by its public sources).

## 1. The problem

B3-3d's owed command carries an obligation that must reach the keeper's step: a join's answer the router waits for. Today's `post` can be refused when the mailbox is full (`TurnMailbox.append` returns nil at `count >= capacity`; the first pending mail wins). An obligation mail that can be refused can lose its answer. Rev 4 asked for credited mail: a slot reserved before the work that will post, so the post itself can't fail. Codex found three gaps in rev 4's shape:

- **MF1, no bound.** Credits were granted with no limit, before `mapSession`, so 1025 starts could each reserve while their maps were delayed. `queueFull` checks parked inputs only.
- **MF2, accounting.** The ring infers the head's sequence number from `count` and keeps no per-mail class, so "storage = capacity + outstanding credits" needs a class per slot and three counts, and a spend must move a reservation to a queued mail in the same critical section as the enqueue.
- **MF3, the wake.** The keeper's coalesced void wake has two consumers (`handleMail` and an in-step `takeFailureMail`); one taking without clearing leaves the bit stuck, and its ordinary post can be refused once later failures fill the keeper's slots.

## 2. Prior art

- **Tokio's bounded `mpsc`** (`Sender::reserve`, `Permit::send`; tokio docs, `tokio::sync::mpsc`): a permit is taken from the same semaphore that bounds the queue, so a permit never passes a full channel; `Permit::send` moves the reserved slot onto the message; dropping an unused `Permit` releases it. The three operations are reserve, spend, drop.
- **Akka's system messages** (Akka docs, "Mailboxes"; the dispatcher's `systemQueue`): lifecycle messages bypass the bounded mailbox in a separate queue, unbounded in code and bounded only by their closed set of kinds, and run strictly before ordinary mail. The mailbox's scheduling flag is cleared, then `hasMessages`/`hasSystemMessages` is re-read, so a message posted between the two isn't stranded.
- **Tokio's `Notify`** (`notify_one` stores at most one permit): a coalesced wake is one bit; a waiter clears it and then checks the condition.
- **Swift's noncopyable types** (SE-0390, SE-0427): a `~Copyable` struct with a `consuming` method that ends in `discard self` and a `deinit` that releases is the Swift form of Tokio's affine `Permit`: spent or released exactly once.

None of them puts obligation mail in FIFO order with ordinary mail. D0 does (§3.3), and says so.

## 3. Decisions

### 3.1 The bound (MF1)

- `TurnMailbox` gets a second, fixed budget at init: `creditLimit` (≥ 0; 0 for every machine that doesn't reserve, so today's mailboxes are unchanged).
- `reserve() -> MailCredit?` answers nil when `reservedUnspent + creditedQueued == creditLimit`: the refusal is an ordinary answer at the reservation, before any work, never a trap at the post. B3-3d reserves at the join's start, where a refusal answers the join `queueFull` (rev 4's place, now with a bound that holds).
- Storage is `capacity + creditLimit` slots, allocated at init, so a spend never allocates.

### 3.2 Accounting (MF2)

Three counts under the lock: `ordinaryQueued`, `reservedUnspent`, `creditedQueued`.
- `append` (ordinary `post`) is refused when `ordinaryQueued >= capacity`; a credited mail in the ring doesn't take an ordinary slot.
- `reserve` moves nothing into the ring: `reservedUnspent += 1`.
- `post(_:spending:)` in one critical section: `reservedUnspent -= 1`, `creditedQueued += 1`, append to the ring with the next sequence number. Never refused.
- Dropping an unspent credit: `reservedUnspent -= 1` (the credit's `deinit`).
- `removeHead` and `removeAll` read the slot's class (stored with the mail: `slots: [(mail: Mail, credited: Bool)?]`) and decrement that class's count. `count` stays the ring's total (`ordinaryQueued + creditedQueued`), so the head's sequence number is still `lastSequence - count + 1`.

### 3.3 Order and replay (Codex's shoulds)

- A credited mail takes the next sequence number at its spend and sits in the same ring: FIFO with ordinary mail by post order. Its reservation doesn't hold a place in the order; the spend does.
- Replay keys don't change: `MailRecordKey` names a mail by the dispatch ordinal of the step it was handed out before or inside, and the mail's position among that check's hand-outs, not by its sequence number. A credited mail records and replays like any other.
- The per-entry budget (`capacity` mails per entry today) becomes `capacity + creditLimit`, so every mail at or below a check's watermark is stepped in that entry, the credited 1025th included; rev 4 left it for the next boundary.

### 3.4 The credit's ownership (Review's should 4; P1)

Review asked for a `~Copyable` credit with a `consuming` spend. P1 (Swift 6.4.2, `-emit-sil`) says it doesn't fit the owed command:
- **An escaping `Task` closure can't consume a `~Copyable` value**, captured plainly (P1a) or with `[c = consume c]` (P1c): "noncopyable 'c' cannot be consumed when captured by an escaping closure or borrowed by a non-Escapable type". The owed command runs in a `Task`, so the credit couldn't get into it.
- An `async` function can carry one across an `await` and consume it there (P1b), but something must still hand it to that function, from outside the task.
- `discard self` needs trivially-destroyed stored properties: a credit that holds its mailbox by a strong reference can't `discard` (P1e: "can only 'discard' type 'Credit' if it contains trivially-destroyed stored properties at this time"); P1a–c hold an `Unmanaged` reference to get past it, which a real credit can't afford (it would outlive or not keep its mailbox alive).

So **`MailCredit` is a `final class`, `Sendable`, holding its mailbox strongly and an `Atomic<Bool>` spent flag** (P1d compiles, captured by an escaping `Task`):
- `post(_:spending:)` sets the flag by compare-and-exchange; a second spend is a precondition failure (`fatalError`, so the message prints in release; row d8, cloud).
- `deinit` releases an unspent credit (`reservedUnspent -= 1`): a dropped credit, including one whose task was cancelled before it posted, gives its slot back. Spent-or-released exactly once is the flag's job, not the type system's.
- Retaining the mailbox keeps the count it releases into alive; the credit holds no actor, so no cycle.

### 3.5 The keeper's failure wake (MF3; Review's should 1)

- The keeper reserves one **standing credit** for its first failure at start, so the failure's wake mail can't be refused after later failures fill the ordinary slots.
- First failure is an atomic first-claim (a compare-and-set on the failure cell); only the first claimer spends the standing credit. Later failures are recorded on the cell and coalesce.
- Every consumer of the failure mail (the step's `handleMail`, the in-step `takeFailureMail`) **clears the bit first, then reads the cell**, as Akka and `Notify` do; a failure posted between the two re-sets the bit and is seen by the next consumer. Rev 4's take-then-clear lost that one.
- `.landFailureSubmitted` and `.landFailure` stay distinct: the reserved observation is the immediate first-failure one.

## 4. Public API (SwiftStateTurns; additive, Main's call)

```swift
public final class MailCredit: Sendable { /* opaque: its mailbox and a spent flag */ }

extension TurnActor {
    /// A reservation of one mail slot past the ordinary capacity; nil at `creditLimit`.
    public nonisolated func reserveMail() -> MailCredit?
    /// Posts `mail` into the slot `credit` reserved. Never refused.
    public nonisolated func post(_ mail: M.Mail, spending credit: MailCredit)
}

// TurnCore.init gains `mailCreditLimit: Int = 0`.
```

`TurnMailbox` changes are `package`.

## 5. Rows

- d1: with `creditLimit` k, the (k+1)-th `reserve` answers nil; after one credit is dropped, it succeeds.
- d2: ordinary mail fills `capacity`; a spent credit still posts and is stepped; an ordinary post still refuses.
- d3: order: ordinary A, credited B spent, ordinary C → stepped A, B, C with consecutive sequence numbers.
- d4: a check's entry steps `capacity + creditLimit` mails (the 1025th case).
- d5: record and replay with a credited mail in the middle: no divergence.
- d6: the failure wake: a second failure posted between a consumer's clear and its read is seen by the next consumer (forced with a hold between the two).
- d7: failures after the ordinary slots fill still wake the keeper (the standing credit).
- d8: a second spend of one credit: precondition failure, on the cloud (an exit test).
- d9: a credit dropped unspent (its task cancelled before the post) gives its slot back: the next `reserve` at the limit succeeds.

## 6. Mutants

- M-D0a: `reserve` without the limit → d1 red.
- M-D0b: a spent mail counted as ordinary → d2 red (the next ordinary post refuses early) .
- M-D0c: credited mail in a side queue stepped first (Akka's order) → d3 red.
- M-D0d: per-entry budget left at `capacity` → d4 red.
- M-D0e: take-then-clear in a consumer → d6 red.
- M-D0f: the failure wake as an ordinary post → d7 red.

## 7. Questions

- Q1 (Main): the public signatures in §4.
- Q2: `creditLimit` for the keeper: one standing failure credit plus the adapter's bound on live join attempts (B3-3d names it).

## Pull requests

- PR 0 (this plan's code): `TurnMailbox`'s classes, counts and credit storage; `MailCredit`; `TurnActor.reserveMail` and `post(_:spending:)`; `TurnCore`'s `mailCreditLimit` and the per-entry budget; the keeper's standing failure credit and the clear-first consumers; rows d1–d9, mutants M-D0a–f. B3-3d (#1454 rev 5) depends on it.

## Probes

Probes: P1 — `Notes/plans/probes/2026-12-13-d0-credited-mail/P1-noncopyable-credit.sh` (sources `P1a-task-capture.swift`, `P1b-async-carry.swift`, `P1c-capture-list.swift`, `P1d-class-credit.swift`, `P1e-discard-strong-ref.swift`), output `P1-noncopyable-credit.out`, `swiftc -emit-sil` on the dev Mac: an escaping `Task` can't consume a `~Copyable` credit; an async function can carry one; `discard` needs trivially-destroyed storage; the class credit with an atomic flag compiles (§3.4).
