// The machine: the state a turn changes, and the four steps that change it.

/// A value type whose steps are synchronous. Every stored field is plain data (`@PlainData`), so
/// a machine holds nothing it can call through or that changes behind it.
///
/// A machine is changed only inside a step, and a step can't await: work it needs done is a
/// request, and the request's result comes back as an input.
///
/// A machine is non-generic: an app's own types are erased at its edge (a table of operations,
/// or `any P` with `P: PlainData` for values). A generic machine's `handle` compiled in a library
/// runs as generic code under any actor, several times slower per step (see `TurnDiagnostics`).
public protocol TurnMachine: Sendable {
    /// Normal inputs and effect results alike.
    associatedtype Input: Sendable
    /// Asynchronous work, as data; the adopter's `perform` does it.
    associatedtype Effect: Sendable
    /// What a step leaves for the adopter's synchronous `flush`.
    associatedtype Output
    /// A key's `==` and `hash` are `@TurnKey`'s, structural at every depth (`TurnKey`, #1169).
    associatedtype Key: TurnKey
    associatedtype Reply: Sendable
    /// A synchronous collaborator's questions, answered as a step (`TurnActor.query`).
    associatedtype Query = Never
    associatedtype Answer = Never
    /// Names a key's coalesced follow-ups apart (`Turn.followUp`): one pending per key and slot.
    /// Default: none. A `TurnKey` (#1169): the core hashes it with the key in its follow-up table.
    associatedtype FollowUpSlot: TurnKey = Never
    /// What another thread tells the machine through the core's mailbox (`TurnActor.post`), taken
    /// before the next step. Default: none, and the mailbox's paths fold away.
    associatedtype Mail: Sendable = Never
    /// What the machine does, as distinct from what it holds: functions and fixed configuration
    /// (handlers, resolver lists, limits) that every step reads through `Turn.behavior` and
    /// `MailTurn.behavior`. It is given once, to `TurnCore.init(machine:behavior:…)`, and no step
    /// can write it. A behavior is fixed for the machine's lifetime; every change goes to the
    /// model (there is no `become`). Its functions run inside a step, so they are synchronous,
    /// touch nothing outside the model, and are deterministic: anything that waits or does I/O
    /// goes out as an effect, and its result comes back as an input. Only the first rule is
    /// checked by the compiler, and it doesn't stop a behavior from holding a reference with
    /// mutable state (a `Sendable` class, such as one that owns a `Mutex`): keep it to values and
    /// functions over them. It isn't recorded: a replay builds the same behavior from the same
    /// definition and config, and a different behavior replays a different machine; nothing in
    /// the record shows it. Default: none (`Void`).
    associatedtype Behavior: Sendable = Void
    /// The keys a caller waits on (`Turn.wait`). Default: none, and the barrier paths fold away.
    associatedtype BarrierKey: TurnKey = Never
    /// What a waiting caller holds; handed back to the machine however its wait ends.
    associatedtype BarrierPayload: Sendable = Never
    /// A command a committed step owes its host (#546 B3-1c step 0a): staged with `Turn.owe`,
    /// handed to the host's `TurnActor.runOwed` once at the end of the entry that committed it,
    /// in commit order. A command performs what its step decided; it decides nothing. Default:
    /// none, and the hand-off folds away.
    associatedtype Owed: PlainData & Sendable = Never

    /// How `input` is admitted. Default: normal, with no hold and no scope.
    ///
    /// Whether it is `.control` or `.normal` must depend on the input alone, never on the
    /// machine's state: `sendAndWait(.cancelsCall)` reads it before the entry takes the mailbox, so
    /// a mail stepped in between must not change it (debug builds check). A `.normal` case's
    /// hold, scope and token may depend on state; they are read after the mailbox.
    func inputPolicy(for input: Input) -> InputPolicy<Key>
    /// What the core stamps on `input` when it admits it (#1266): read before the admission's
    /// policy branch, on every path (stepped at once, parked, or later out of the deferred
    /// queue), and kept with a parked input, so the input's step sees the value from its
    /// admission (`Turn.admission`), not from its step. Synchronous, pure and model-only.
    /// Default: nil. A flow host's default is built from `flowBeginTarget(for:)`.
    ///
    /// What "admitted" means: the core reads the stamp where it decides the input's path, after
    /// the hop onto the actor. A send made while the machine is borrowed (inside a step or a
    /// segment) waits in the deferred queue unread and is stamped when the batch admits it; a
    /// mail and an input a step queues behind a key (`Turn.queue`) aren't admitted at all, so
    /// they carry no stamp, and a begin in their step reads the value then.
    ///
    /// Two orders that follow from "admitted before the bump": a deferred send is stamped when the
    /// batch admits it, and a mail posted after it still steps first (the mailbox before each
    /// step), so the send is admitted after that mail: a bump by that mail is in its stamp, and
    /// its begin runs. A send
    /// made inside a step is stamped at the batch's admission, then parks behind its key; a
    /// later bump ends it when it steps.
    ///
    /// A flow host's stamp is the input's own begin's: the step's first begin of the stamped
    /// definition takes it, once, and a later begin of that definition in the step reads the
    /// source then. A first begin that ends at once (a drain, a cancel, a mismatch) has used it
    /// too: the input's begin is over, and a later begin is a new decision of the step.
    func admissionStamp(for input: Input, _ behavior: Behavior) -> AdmissionStamp?
    mutating func handle(_ input: Input, _ turn: inout Turn<Self>)
    /// A request closed without its completion. Default: nothing.
    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>)
    /// The result of a request that had already closed: its worker has returned. Default: nothing.
    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<Self>)
    mutating func answer(_ query: Query, _ turn: inout Turn<Self>) -> Answer
    /// A mail from the mailbox, stepped as a control input: holds, `close`, the queue limit and
    /// withdrawal don't apply, and it has no caller to reply to. Its `MailTurn` can't arm
    /// `.afterBatch` work (plan §3.9).
    mutating func handleMail(_ mail: Mail, _ turn: inout MailTurn<Self>)
    /// A registered barrier wait ended without a release (`WaitEnd`): its entry and timer are
    /// gone, and `ended.payload` is the machine's to clean up. Stepped after the step or entry
    /// that ended it, before the caller's answer leaves the core (after this step's outputs). For
    /// `.timedOut` and `.ended` the machine answers the caller, unless another reply was published
    /// for it first, which is then its answer; for `.withdrawn` and `.answered` the caller has its
    /// answer, and a reply from here is dropped. Default: answers `.failure(error)` when
    /// `why.error` has one.
    mutating func handleWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>)
    /// Written by `@TurnMachine`, never called (#954 step 2, plan §5.2): a machine's conformance
    /// comes from the macro, which checked where it is declared that it is a non-generic value type.
    /// A conformance without the macro doesn't compile. It can still be written by hand, as
    /// `_plainDataCheck` can; `TurnDiagnostics` stays the runtime backstop for that case.
    static func _turnMachineCheck()
}

extension TurnMachine {
    @inlinable public func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }
    @inlinable public func admissionStamp(for input: Input, _ behavior: Behavior) -> AdmissionStamp? { nil }
    @inlinable public mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) {}
    @inlinable public mutating func handleLateResult(_ input: Input, _ turn: inout Turn<Self>) {}
}

extension TurnMachine {
    @inlinable public mutating func handleWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) {
        if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
    }
}

extension TurnMachine where Query == Never, Answer == Never {
    @inlinable public mutating func answer(_ query: Never, _ turn: inout Turn<Self>) -> Never {
        switch query {}
    }
}

extension TurnMachine where Mail == Never {
    @inlinable public mutating func handleMail(_ mail: Never, _ turn: inout MailTurn<Self>) {
        switch mail {}
    }
}

/// Writes a machine's `TurnMachine` conformance where it is declared, and refuses a generic one
/// at compile time (#954 step 2, plan §5.2): a struct or an enum, with no generic clause of its
/// own and none in its context (an enclosing generic type or function, or an extension, whose
/// type the macro can't see). `instantiatedInModule: true` opts out, for a generic machine used
/// only in the module that declares it: there its step path is specialized.
@attached(extension, conformances: TurnMachine, names: named(_turnMachineCheck))
public macro TurnMachine(instantiatedInModule: Bool = false) = #externalMacro(module: "SwiftStateTurnsMacros", type: "TurnMachineMacro")

/// A value the core read from the machine when it admitted an input (#1266): `tag` names what it
/// belongs to (for a flow host, the definition the input begins), `value` the machine's value then.
public struct AdmissionStamp: Sendable, Hashable {
    public let tag: Int
    public let value: UInt64
    @inlinable public init(tag: Int, value: UInt64) {
        self.tag = tag
        self.value = value
    }
}
