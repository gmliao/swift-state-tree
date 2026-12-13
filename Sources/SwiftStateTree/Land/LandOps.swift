import Foundation

// The land's operations, non-generic (#1097 step 3, plan §4.4).
//
// `LandOps` is built once per keeper, in `LandKeeper.init`, from the land's typed
// `LandDefinition<State>`. It holds each handler's entry as the DSL built it (the erasure point is
// the entry, not this table: nothing here wraps one), and the definition's facts the keeper reads
// that don't need `State`: the registration check's results and the server inputs' identities and
// decoders. Its methods take the state generically; the keeper calls them on its model's state, an
// `any StateNodeProtocol` opened at the call.

/// A land's operations, built once from its definition. Immutable.
package final class LandOps: Sendable {
    /// One action handler: its type and its entry. At the position its handler has in
    /// `LandDefinition.actionHandlers`, which `ActionHandlerIndex` names.
    package struct Action: Sendable {
        package let actionType: Any.Type
        package let entry: any StagedEntry

        /// Validates and, on an accept, applies; returns the response. Throws the refusal, before
        /// anything is written, or `LandError.invalidActionType` for a value of another type.
        package func run<T: StateNodeProtocol>(_ state: inout T, _ action: any Sendable, _ ctx: LandContext) throws -> any ResponsePayload {
            switch entry.validateApply(&state, action, ctx) {
            case .applied(let response?): return response
            case .applied(nil): preconditionFailure("an action's entry returned no response")
            case .refused(let error): throw error
            case .wrongType: throw LandError.invalidActionType
            }
        }
    }

    /// One client event handler.
    package struct ClientEvent: Sendable {
        package let eventType: Any.Type
        package let entry: any StagedEntry

        /// Validates and, on an accept, applies. Throws the refusal, before anything is written.
        /// Returns false, having run nothing, for a value of another type: the caller skips and
        /// logs it.
        package func run<T: StateNodeProtocol>(_ state: inout T, _ event: any ClientEventPayload, _ ctx: LandContext) throws -> Bool {
            switch entry.validateApply(&state, event, ctx) {
            case .applied: return true
            case .refused(let error): throw error
            case .wrongType: return false
            }
        }
    }

    /// One server input handler: its type's identity, its record decoder and its entry.
    package struct ServerInput: Sendable {
        package let inputType: Any.Type
        package let entry: any StagedEntry
        let decodePayload: @Sendable (Data) throws -> any ServerInputPayload

        /// Whether `type` is this handler's type, by identity: a same-named type from another
        /// module or scope isn't.
        package func declares(_ type: Any.Type) -> Bool {
            ObjectIdentifier(inputType) == ObjectIdentifier(type)
        }

        /// Decodes a payload's record bytes as this handler's type (`AnyServerInputHandler.decode`).
        package func decode(_ bytes: Data) throws -> any ServerInputPayload {
            try decodePayload(bytes)
        }

        /// Validates and, on an accept, applies. Throws the refusal, before anything is written.
        package func run<T: StateNodeProtocol>(_ state: inout T, _ input: any ServerInputPayload, _ ctx: LandContext) throws {
            switch entry.validateApply(&state, input, ctx) {
            case .applied: return
            case .refused(let error): throw error
            case .wrongType:
                // The value came from this handler's decoder, after the identity check.
                preconditionFailure("server input \(type(of: input)) applied by the handler for \(inputType)")
            }
        }
    }

    /// What the registration check reads (#535 §4, #586, #769, #771, #794, #796), taken from the
    /// definition and the state type when the table is built.
    package struct Registration: Sendable {
        package let syncProblems: [SyncRegistrationError.Problem]
        package let duplicateHandlers: [DuplicateHandlerDeclaration]
        package let clientEventMismatches: [String]
        package let unrecognizedNodes: [String]
        package let resolverDeclarationProblems: [String]
        /// The loop intervals under one nanosecond (`LandDefinition.loopIntervalProblems`, Review
        /// on #1445): the registration's row and the keeper's backstop read this one check.
        package let loopIntervalProblems: [String]
        /// The declared services type; nil for a land that declares none.
        package let servicesType: Any.Type?
        /// Whether a value is the declared services type; nil for a land that declares none.
        package let acceptsServices: (@Sendable (any Sendable) -> Bool)?

        /// Whether any check failed (services aside, which depend on the keeper's value).
        package var hasProblems: Bool {
            !syncProblems.isEmpty || !duplicateHandlers.isEmpty || !clientEventMismatches.isEmpty
                || !unrecognizedNodes.isEmpty || !resolverDeclarationProblems.isEmpty
                || !loopIntervalProblems.isEmpty
        }
    }

    package let landID: String
    package let stateType: any StateNodeProtocol.Type
    /// In `LandDefinition.actionHandlers`' order.
    package let actions: [Action]
    /// In `LandDefinition.eventHandlers`' order.
    package let clientEvents: [ClientEvent]
    /// By recorded type identifier (`String(describing: I.self)`).
    package let serverInputs: [String: ServerInput]
    /// OnInitialize's stages; nil when the land declares none.
    package let initialize: (any StagedEntry)?
    package let onFinalize: (any StagedEntry)?
    /// The tick handler, as a lifecycle entry; nil on a tickless land (#1097 step 4).
    package let tick: (any StagedEntry)?
    /// The sync handler, which reads the state (#1097 step 4).
    package let sync: (any StateReadEntry)?
    /// AfterFinalize, erased on the state (#1097 step 4, plan §3.1): the snapshot is cast to an
    /// owned `State` before the handler awaits, since a pointer rebind gives no borrow that lives
    /// across an `await`.
    package let afterFinalize: (@Sendable (any StateNodeProtocol, LandContext) async -> Void)?
    /// OnDestroyWhenEmpty's body, as a lifecycle entry (#1097 step 4).
    package let onDestroyWhenEmpty: (any StagedEntry)?
    package let onJoin: (any StagedEntry)?
    package let onLeave: (any StagedEntry)?
    /// OnLeaveFailed (#1326): runs instead of OnLeave when its resolvers failed.
    package let onLeaveFailed: (any StagedEntry)?
    package let canJoin: (any CanJoinEntry)?
    package let registration: Registration
    /// The land's configuration and the lifetime's data that isn't a handler (#1097 step 4): the
    /// machine reads these instead of the typed definition.
    package let config: LandConfig
    package let clientEventRegistry: EventRegistry<AnyClientEvent>
    package let tickInterval: Duration?
    package let syncInterval: Duration?
    package let canJoinResolverExecutors: [any AnyResolverExecutor]
    package let onJoinResolverExecutors: [any AnyResolverExecutor]
    package let onLeaveResolverExecutors: [any AnyResolverExecutor]
    package let onDestroyWhenEmptyResolverExecutors: [any AnyResolverExecutor]
    package let onInitializeResolverFailure: InitializeResolverFailure

    package init<State: StateNodeProtocol>(_ definition: LandDefinition<State>) {
        landID = definition.id
        stateType = State.self
        actions = definition.actionHandlers.map { Action(actionType: $0.getActionType(), entry: $0.entry) }
        clientEvents = definition.eventHandlers.map { ClientEvent(eventType: $0.handledType, entry: $0.entry) }
        serverInputs = definition.serverInputHandlers.mapValues { handler in
            ServerInput(inputType: handler.inputType, entry: handler.entry, decodePayload: { try handler.decode($0) })
        }
        let handlers = definition.lifetimeHandlers
        config = definition.config
        clientEventRegistry = definition.clientEventRegistry
        tickInterval = handlers.tickInterval
        syncInterval = handlers.syncInterval
        canJoinResolverExecutors = handlers.canJoinResolverExecutors
        onJoinResolverExecutors = handlers.onJoinResolverExecutors
        onLeaveResolverExecutors = handlers.onLeaveResolverExecutors
        onDestroyWhenEmptyResolverExecutors = handlers.onDestroyWhenEmptyResolverExecutors
        onInitializeResolverFailure = handlers.onInitializeResolverFailure
        initialize = handlers.onInitialize?.entry
        onFinalize = handlers.onFinalizeEntry
        tick = handlers.tickHandler.map { TypedEntry<State, NoEntryInput, Void, Void, Void>(lifecycle: $0) }
        sync = handlers.syncHandler.map { TypedStateRead<State>($0) }
        if let handler = handlers.afterFinalize {
            afterFinalize = { @Sendable (snapshot: any StateNodeProtocol, ctx: LandContext) async -> Void in
                // The snapshot is this land's state: an owned copy, taken before the await.
                let state = snapshot as! State
                await handler(state, ctx)
            }
        } else {
            afterFinalize = nil
        }
        onDestroyWhenEmpty = handlers.onDestroyWhenEmpty.map { TypedEntry<State, NoEntryInput, Void, Void, Void>(lifecycle: $0) }
        onJoin = handlers.onJoinEntry
        onLeave = handlers.onLeaveEntry
        onLeaveFailed = handlers.onLeaveFailedEntry
        canJoin = handlers.canJoinEntry
        registration = Registration(
            syncProblems: SyncRegistration.cachedProblems(State.self),
            duplicateHandlers: definition.duplicateHandlers,
            clientEventMismatches: definition.clientEventMismatches,
            unrecognizedNodes: definition.unrecognizedNodes,
            resolverDeclarationProblems: definition.resolverDeclarationProblems,
            loopIntervalProblems: definition.loopIntervalProblems(),
            servicesType: definition.servicesType,
            acceptsServices: definition.acceptsServices
        )
    }

    /// The destroy handler a drain step of `kind` runs in its turn: nil for AfterFinalize, which
    /// runs outside a turn, and for a handler the land doesn't declare.
    func destroyEntry(_ kind: KeeperDestroyHandlerKind) -> (any StagedEntry)? {
        switch kind {
        case .onDestroyWhenEmpty: return onDestroyWhenEmpty
        case .onFinalize: return onFinalize
        case .afterFinalize: return nil
        }
    }

    /// The action handler for `type`, by identity.
    package func action(for type: Any.Type) -> Action? {
        actions.first { $0.actionType == type }
    }

    /// The client event handler for `type`, by identity (one per type, #586).
    package func clientEvent(for type: Any.Type) -> ClientEvent? {
        clientEvents.first { $0.eventType == type }
    }

    /// The server input handler for a submitted value's type: declared under its name and by
    /// identity.
    package func serverInput(declaring type: Any.Type) -> ServerInput? {
        serverInput(named: String(describing: type), declaring: type)
    }

    /// `serverInput(declaring:)` for a caller that already holds the type's name, so the name
    /// is built once per input.
    package func serverInput(named identifier: String, declaring type: Any.Type) -> ServerInput? {
        guard let handler = serverInputs[identifier], handler.declares(type) else { return nil }
        return handler
    }
}
