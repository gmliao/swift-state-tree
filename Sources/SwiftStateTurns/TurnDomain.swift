// The execution domain: actors that share one serial executor (#1533,
// Notes/plans/2026-12-14-turn-execution-domain.md).

/// One serial executor, owned by the domain and shared by its members.
///
/// A land's keeper, its turn core and its transport adapter run on one serial executor so that
/// code can cross between them synchronously (`assumeIsolated`) inside one turn. The domain is
/// that executor's owner: the actor that drains deferred batches. The
/// members hold it. A member takes its `unownedExecutor` from the conformance, never from a
/// declaration of its own (`DomainMember`), so which executor a member runs on is its domain's,
/// said once where the member is built. Public because a public actor (the keeper) conforms: the
/// witness of `Actor.unownedExecutor` must be as visible as the conformance.
public actor TurnDomain {
    @usableFromInline nonisolated let delivery: DomainDelivery

    public init() { delivery = DomainDelivery(limit: 64) }

    package init(batchLimit: Int) {
        precondition(batchLimit > 0)
        delivery = DomainDelivery(limit: batchLimit)
    }

    package var deferredWork: (count: Int, generation: UInt64) {
        (delivery.pending, delivery.generation)
    }

    package func waitForDelivery() async {
        guard delivery.pending != 0 else { return }
        await withCheckedContinuation { delivery.waiters.append($0) }
    }

    #if DEBUG
    /// Hold after removing a batch from the FIFO, before publishing any product.
    package func holdNextDequeueForTesting(_ hold: @escaping @Sendable () async -> Void) {
        delivery.hold = hold
    }
    #endif

    @usableFromInline func continueDelivery() async {
        #if DEBUG
        if let hold = delivery.hold, let batch = delivery.held {
            delivery.hold = nil
            await hold()
            batch()
            delivery.generation &+= 1
            delivery.held = nil
        }
        #endif
        delivery.scheduled = false
        delivery.drain(on: self)
    }
}

/// The domain's executor is the sole owner of this state. Members keep a reference
/// to it so entering a step needs neither an actor hop nor a stack allocation.
/// Binding never mutates shared state. Access begins on the checked executor.
@usableFromInline
final class DomainDelivery: @unchecked Sendable {
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var top: ObjectIdentifier?
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var scheduled = false
    /// A member's `runOwed` is running (#546 B3-1c 0a C5): an entry into any member of the
    /// domain from a command stops. Read in debug builds only; it doesn't use `top`, which is
    /// nil while a drain's batch hands off.
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var runningOwed = false
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var draining = false
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var generation: UInt64 = 0
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var queue = FIFO<() -> Void>()
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    var waiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
    var appendCount = 0
    #endif
    #if DEBUG
    var hold: (@Sendable () async -> Void)?
    #endif
    #if DEBUG
    var held: (() -> Void)?
    #endif
    let limit: Int
    init(limit: Int) { self.limit = limit }

    var pending: Int {
        #if DEBUG
        if held != nil { return queue.count + 1 }
        #endif
        return queue.count + (draining ? 1 : 0)
    }

    @usableFromInline func append(at position: Int? = nil, _ batch: @escaping () -> Void) {
        #if DEBUG
        appendCount += 1
        #endif
        generation &+= 1
        if let position, position < queue.items.count {
            // Only nested products can have arrived since the root pushed.
            // No pop or compaction runs across a synchronous write borrow.
            queue.items.insert(batch, at: position)
        } else {
            queue.push(batch)
        }
    }

    /// A callback appends behind every batch already encountered. Keep the
    /// delivering batch counted across the pop, even if it was the last item.
    @usableFromInline func drain(on domain: TurnDomain) {
        guard top == nil, !draining, !scheduled else { return }
        draining = true
        var remaining = limit
        // Strict FIFO. The adapter's action replies rely on it: an old connection's answer
        // flushes before the admission of the next one on its session ID (#1312).
        while remaining > 0, let batch = queue.pop() {
            #if DEBUG
            if hold != nil {
                held = batch
                break
            }
            #endif
            batch()
            generation &+= 1
            remaining -= 1
        }
        // A callback chain can keep a tail alive indefinitely. Release the
        // consumed prefix once it is at least as large as the remaining work.
        if queue.head > 0 && queue.head >= queue.count {
            queue.items.removeFirst(queue.head)
            queue.head = 0
        }
        draining = false
        if pending > 0 {
            scheduled = true
            Task { await domain.continueDelivery() }
        } else if !waiters.isEmpty {
            let ready = waiters
            waiters.removeAll()
            for waiter in ready { waiter.resume() }
        }
    }
}

/// One stack link per bound member, allocated once at binding. A second push
/// of that same link is already excluded by the core's write-borrow check.
/// Thus the maximum stack size is the number of members, including late binds.
@usableFromInline
final class DomainBinding {
    @usableFromInline let domain: TurnDomain
    @usableFromInline let delivery: DomainDelivery
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var previous: ObjectIdentifier?
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var ownsDrain = false
    /// In a callback or backlog, reserve the root's place ahead of its children.
    /// The ordinary empty-queue path stores no placeholder and allocates nothing.
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var rootPosition: Int?
    #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED
    @exclusivity(unchecked)
    #endif
    @usableFromInline var recordingInvalid = false

    init(_ domain: TurnDomain) {
        self.domain = domain
        delivery = domain.delivery
    }

    @inlinable var nested: Bool {
        if let top = delivery.top { return top != ObjectIdentifier(self) }
        return false
    }

    @inlinable var defersDelivery: Bool {
        delivery.top != nil || delivery.draining || delivery.scheduled || (!ownsDrain && !delivery.queue.isEmpty)
    }

    @inlinable func push() {
        previous = delivery.top
        ownsDrain = previous == nil && !delivery.draining && !delivery.scheduled && delivery.queue.isEmpty
        rootPosition = previous == nil && !ownsDrain ? delivery.queue.items.count : nil
        delivery.top = ObjectIdentifier(self)
    }

    @inlinable func pop() {
        assert(delivery.top == ObjectIdentifier(self))
        delivery.top = previous
        previous = nil
    }

    @inlinable func finish() {
        rootPosition = nil
        if ownsDrain {
            ownsDrain = false
            if !delivery.queue.isEmpty { delivery.drain(on: domain) }
        }
    }
}

/// An actor that runs on its domain's executor.
///
/// The conformance supplies `unownedExecutor`: a member declares `let domain` (a stored `let`,
/// bound at construction) and nothing else about its executor, on its own declaration. This
/// repository's lint checks it (`scripts/lint-turns.sh` and `TurnRulesLintTests`, the `domain`
/// rule: a stored `let domain` outside any `#if`, no `var` or computed `domain` anywhere, no
/// `unownedExecutor` of its own, no conformance in an extension), because the compiler can't: a
/// member that declared its own executor, or whose `domain` could change, would still say it is
/// in the domain and run on another executor, trapping at its first synchronous call.
///
/// **Conformance is not proof of a shared executor.** The lint reads this package only. Another
/// module's actor can conform, retroactively or with a computed `domain`, and the lint sees
/// neither; it doesn't see a refinement through a `where Self: DomainMember` clause or a
/// conformance through a typealias; and an actor can return the right stored `domain` and still
/// declare an executor of its own. So nothing may trust conformance alone: a call that crosses
/// between members checks its callee's `domain` against its caller's, and the callee's executor
/// itself, before it is made, and a mismatch stops the process there (the handles of the plan's
/// PR 4), instead of a later trap in `assumeIsolated` or, worse, none.
public protocol DomainMember: Actor {
    /// A stored `let` (a lint checks it).
    nonisolated var domain: TurnDomain { get }
}

extension DomainMember {
    /// The domain's executor, the same value its own default actor executor gives.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
}
