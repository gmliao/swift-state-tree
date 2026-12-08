import Foundation

// MARK: - Land Definition

/// Type-erased definition built by the Land DSL.
///
/// It captures all the configuration, handlers, and metadata that the runtime (`LandKeeper`)
/// needs in order to operate a single land instance.
///
/// This structure acts as the blueprint for creating a `LandKeeper` actor. It decouples the
/// declarative DSL from the runtime execution logic.
public struct LandDefinition<State: StateNodeProtocol>: Sendable {
    /// Unique identifier for this Land definition (e.g., "battle-royale", "lobby").
    public let id: String
    /// The type of the root state node managed by this Land.
    public let stateType: State.Type
    /// Registry of registered client event types.
    ///
    /// These are collected via the `ClientEvents { Register(...) }` DSL and are used for
    /// schema generation and runtime validation (e.g., warnings for unregistered event types).
    public let clientEventRegistry: EventRegistry<AnyClientEvent>
    /// Registry of registered server event types.
    ///
    /// These are collected via the `ServerEvents { Register(...) }` DSL and are used for
    /// schema generation and runtime validation (e.g., warnings for unregistered event types).
    public let serverEventRegistry: EventRegistry<AnyServerEvent>
    /// Aggregated configuration (access control, lifetime, etc.).
    public let config: LandConfig
    /// List of registered action handlers, one per action type (#586): a later declaration for a
    /// type is kept in `duplicateHandlers`, not here.
    public let actionHandlers: [AnyActionHandler<State>]
    /// List of registered client event handlers (type-erased), one per event type (#586): a
    /// later declaration for a type is kept in `duplicateHandlers`, not here.
    public let eventHandlers: [AnyClientEventHandler<State>]
    /// Server input handlers (`HandleServerInput`), one per type identifier. Not part of the
    /// client schema.
    let serverInputHandlers: [String: AnyServerInputHandler<State>]
    /// Handlers declared for an action, client-event or server-input type that already had one
    /// (#586), and nodes a land declares once declared again (#796).
    /// Registration refuses such a land (`LandRegistrationError.duplicateHandlers`), and so does
    /// a keeper built without registration, at initialization.
    package let duplicateHandlers: [DuplicateHandlerDeclaration]
    /// Client event types registered without a `HandleEvent`, or handled without a registration
    /// (#771 §3.3), one line per type. Registration refuses such a land
    /// (`LandRegistrationError.clientEventMismatches`), and so does a keeper built without
    /// registration, at initialization.
    package let clientEventMismatches: [String]
    /// Nodes the land's builder doesn't recognize, by type (#794): another State's node, or a
    /// node type `LandBuilder` has no case for. Registration refuses such a land
    /// (`LandRegistrationError.unrecognizedNodes`), and so does a keeper built without
    /// registration, at initialization.
    package let unrecognizedNodes: [String]
    /// Resolver declarations registration refuses (#769), one line each: resolvers that depend on
    /// other services than the land's, or two resolvers of one declaration that store their
    /// outputs under one name.
    package let resolverDeclarationProblems: [String]
    /// Lifecycle handlers (join, leave, tick, initialize and finalize).
    public internal(set) var lifetimeHandlers: LifetimeHandlers<State>
    /// The services type the land declares (`Land(_:using:services:)`), nil for a land without
    /// services (`Land(_:using:)`). Read by registration and the keeper from #769 R1 on.
    package let servicesType: Any.Type?
    /// Whether a value is of the declared services type (`value is Services`), nil for a land
    /// without services. A live keeper checks the value it was given before it initializes, so an
    /// erased factory of the wrong type fails the land's creation, not its first resolving input.
    package let acceptsServices: (@Sendable (any Sendable) -> Bool)?
    /// This definition's record schema fingerprint, computed once (#521 D15). A copy of the
    /// definition shares it; a definition built again computes its own.
    let schemaFingerprintCache = SchemaFingerprintCache()

    /// This definition with `registry` as its server events, everything else kept: the replay
    /// land registers its base land's event types, names and decoders (#521 PR 1b, M5). The copy
    /// computes its own fingerprint.
    package func replacingServerEventRegistry(_ registry: EventRegistry<AnyServerEvent>) -> LandDefinition<State> {
        LandDefinition(
            id: id,
            stateType: stateType,
            clientEventRegistry: clientEventRegistry,
            serverEventRegistry: registry,
            config: config,
            actionHandlers: actionHandlers,
            eventHandlers: eventHandlers,
            serverInputHandlers: serverInputHandlers,
            duplicateHandlers: duplicateHandlers,
            clientEventMismatches: clientEventMismatches,
            unrecognizedNodes: unrecognizedNodes,
            resolverDeclarationProblems: resolverDeclarationProblems,
            lifetimeHandlers: lifetimeHandlers,
            servicesType: servicesType,
            acceptsServices: acceptsServices
        )
    }
}

// MARK: - Lifetime Handlers

/// Collection of lifecycle handlers extracted from the DSL.
///
/// These handlers define how the Land reacts to lifecycle events such as players joining/leaving,
/// periodic ticks, and system shutdown.
public struct LifetimeHandlers<State: StateNodeProtocol>: Sendable {
    /// Handler called before a player joins to validate the join request.
    ///
    /// This is called BEFORE the player is added to the state (read-only view).
    /// Can use resolvers to load validation data.
    public var canJoin: (@Sendable (State, PlayerSession, LandContext) throws -> JoinDecision)? {
        get {
            guard let entry = canJoinEntry else { return nil }
            return { (state: State, session: PlayerSession, ctx: LandContext) throws -> JoinDecision in
                try entry.decide(state, session, ctx)
            }
        }
        set { canJoinEntry = newValue.map { TypedCanJoinEntry<State>($0) } }
    }

    /// CanJoin's closure, as the keeper runs it (#1097): `canJoin` reads and writes it.
    package var canJoinEntry: (any CanJoinEntry)?
    
    /// Resolver executors for the canJoin handler (empty if no resolvers declared).
    public var canJoinResolverExecutors: [any AnyResolverExecutor]

    /// Handler called when a player successfully joins the Land.
    ///
    /// This is called after the player has been added to the authoritative state.
    /// Use this to initialize player-specific state or broadcast welcome messages.
    public var onJoin: (@Sendable (inout State, LandContext) -> Void)? {
        get { onJoinEntry.map { lifecycleBody(of: $0) } }
        set { onJoinEntry = newValue.map { TypedEntry<State, NoEntryInput, Void, Void, Void>(lifecycle: $0) } }
    }

    /// OnJoin's stages, as the keeper runs them (#1097): `onJoin` reads and writes them.
    package var onJoinEntry: (any StagedEntry)?
    
    /// Resolver executors for the onJoin handler (empty if no resolvers declared).
    public var onJoinResolverExecutors: [any AnyResolverExecutor]

    /// Handler called when a player leaves the Land.
    ///
    /// This is called just before the player is removed from the authoritative state.
    /// Use this to clean up player state or broadcast departure messages.
    public var onLeave: (@Sendable (inout State, LandContext) -> Void)? {
        get { onLeaveEntry.map { lifecycleBody(of: $0) } }
        set { onLeaveEntry = newValue.map { TypedEntry<State, NoEntryInput, Void, Void, Void>(lifecycle: $0) } }
    }

    /// OnLeave's stages, as the keeper runs them (#1097): `onLeave` reads and writes them.
    package var onLeaveEntry: (any StagedEntry)?
    
    /// Resolver executors for the onLeave handler (empty if no resolvers declared).
    public var onLeaveResolverExecutors: [any AnyResolverExecutor]

    /// The interval at which the `tickHandler` should be called.
    public var tickInterval: Duration?

    /// Handler called periodically based on `tickInterval`.
    ///
    /// **Design Note**: This handler is synchronous and is used for game gameplay logic.
    /// Use this for game state updates, physics simulation, AI logic, etc.
    /// The tick handler is the only source of state mutations for replay functionality.
    /// Network synchronization is handled separately by the `syncInterval` mechanism.
    /// For deterministic outputs, use `ctx.emitEvent(...)` and `ctx.requestSyncNow()`.
    /// Avoid performing async I/O inside handlers; use out-of-band pipelines instead.
    public var tickHandler: (@Sendable (inout State, LandContext) -> Void)?
    
    /// The interval at which network synchronization should be triggered.
    ///
    /// **Design Note**: Sync is read-only and does not modify state. It only triggers
    /// the synchronization mechanism to send state updates to connected clients.
    /// The optional callback is read-only and can be used for logging, metrics, or other read-only operations.
    public var syncInterval: Duration?
    
    /// Optional read-only callback executed during sync operations.
    ///
    /// **Design Note**: This callback is read-only and should NOT modify state.
    /// The `State` parameter is passed as a value (not `inout`) to emphasize its read-only nature.
    /// Use this callback for logging, metrics collection, or other read-only operations during sync.
    public var syncHandler: (@Sendable (State, LandContext) -> Void)?

    /// Duration to wait before destroying the Land when it becomes empty.
    public var destroyWhenEmptyAfter: Duration?
    
    /// Handler called when the Land is being destroyed due to being empty.
    ///
    /// This is called specifically when the Land is destroyed because it became empty
    /// (after the `destroyWhenEmptyAfter` delay). It is executed before `OnFinalize`.
    /// Use this to perform cleanup actions specific to empty-room destruction.
    public var onDestroyWhenEmpty: (@Sendable (inout State, LandContext) -> Void)?
    
    /// Resolver executors for the onDestroyWhenEmpty handler (empty if no resolvers declared).
    public var onDestroyWhenEmptyResolverExecutors: [any AnyResolverExecutor]

    /// Interval at which to persist the state snapshot.
    public var persistInterval: Duration?

    /// Handler called when the Land is initialized (on creation).
    ///
    /// This is called once when the Land is created, before any players join.
    /// It can use resolvers to load initial configuration or setup data. It can't throw after
    /// it writes (#593): a refusal is `InitializeHandler`'s `validate`, before anything is written.
    public var onInitialize: InitializeHandler<State>?
    
    /// The onInitialize handler's resolvers (#769), built when the land initializes. `nil` when it
    /// declares none.
    package var onInitializeResolvers: ResolverDeclaration<State>?

    /// What a throwing OnInitialize resolver does (#238); `.failLand` by default.
    public var onInitializeResolverFailure: InitializeResolverFailure
    
    /// Handler called when the Land is finalizing (before shutdown).
    ///
    /// This is called before the Land is destroyed, while state is still mutable.
    /// It can use resolvers to save final state or perform cleanup.
    public var onFinalize: (@Sendable (inout State, LandContext) -> Void)? {
        get { onFinalizeEntry.map { lifecycleBody(of: $0) } }
        set { onFinalizeEntry = newValue.map { TypedEntry<State, NoEntryInput, Void, Void, Void>(lifecycle: $0) } }
    }

    /// OnFinalize's stages, as the keeper runs them (#1097): `onFinalize` reads and writes them.
    package var onFinalizeEntry: (any StagedEntry)?
    
    /// The onFinalize handler's resolvers (#769), built when the land finalizes through its
    /// entry's prepare. `nil` when it declares none.
    package var onFinalizeResolvers: ResolverDeclaration<State>?
    
    /// Handler called after the Land is completely finalized (async cleanup).
    ///
    /// This is called after OnFinalize, when state is no longer mutable.
    /// Use this for async cleanup operations (e.g., closing database connections, sending metrics).
    public var afterFinalize: (@Sendable (State, LandContext) async -> Void)?

    public init(
        canJoin: (@Sendable (State, PlayerSession, LandContext) throws -> JoinDecision)? = nil,
        canJoinResolverExecutors: [any AnyResolverExecutor] = [],
        onJoin: (@Sendable (inout State, LandContext) -> Void)? = nil,
        onJoinResolverExecutors: [any AnyResolverExecutor] = [],
        onLeave: (@Sendable (inout State, LandContext) -> Void)? = nil,
        onLeaveResolverExecutors: [any AnyResolverExecutor] = [],
        tickInterval: Duration? = nil,
        tickHandler: (@Sendable (inout State, LandContext) -> Void)? = nil,
        syncInterval: Duration? = nil,
        syncHandler: (@Sendable (State, LandContext) -> Void)? = nil,
        destroyWhenEmptyAfter: Duration? = nil,
        onDestroyWhenEmpty: (@Sendable (inout State, LandContext) -> Void)? = nil,
        onDestroyWhenEmptyResolverExecutors: [any AnyResolverExecutor] = [],
        persistInterval: Duration? = nil,
        onInitialize: InitializeHandler<State>? = nil,
        onInitializeResolverFailure: InitializeResolverFailure = .failLand,
        onFinalize: (@Sendable (inout State, LandContext) -> Void)? = nil,
        afterFinalize: (@Sendable (State, LandContext) async -> Void)? = nil
    ) {
        self.canJoinResolverExecutors = canJoinResolverExecutors
        self.onJoinResolverExecutors = onJoinResolverExecutors
        self.onLeaveResolverExecutors = onLeaveResolverExecutors
        self.tickInterval = tickInterval
        self.tickHandler = tickHandler
        self.syncInterval = syncInterval
        self.syncHandler = syncHandler
        self.destroyWhenEmptyAfter = destroyWhenEmptyAfter
        self.onDestroyWhenEmpty = onDestroyWhenEmpty
        self.onDestroyWhenEmptyResolverExecutors = onDestroyWhenEmptyResolverExecutors
        self.persistInterval = persistInterval
        self.onInitialize = onInitialize
        self.onInitializeResolverFailure = onInitializeResolverFailure
        self.afterFinalize = afterFinalize
        // The closures are stored as entries: set once every stored property is.
        self.canJoin = canJoin
        self.onJoin = onJoin
        self.onLeave = onLeave
        self.onFinalize = onFinalize
    }
}

// MARK: - OnInitialize Handler

/// OnInitialize's handler (#593, #1097): its stages, built by `OnInitialize`'s forms.
///
/// `validate` reads the state (a constant) and the resolver outputs and returns a `Verdict`;
/// `apply` writes and can't fail. They run back to back, in one call. A refusal fails the land's
/// initialization, as an OnInitialize resolver that throws with `.failLand` does, with nothing
/// written. It is built by the DSL only.
public struct InitializeHandler<State: StateNodeProtocol>: Sendable {
    /// The stages, erased.
    package let entry: any StagedEntry

    package init(entry: some StagedEntry) {
        self.entry = entry
    }

    /// Validates and, on an accept, applies. Throws the refusal, before anything is written.
    package func run(_ state: inout State, _ ctx: LandContext) throws {
        switch entry.validateApply(&state, NoEntryInput(), ctx) {
        case .applied: return
        case .refused(let error): throw error
        case .wrongType: preconditionFailure("OnInitialize's entry refused its own input")
        }
    }
}

// MARK: - Action Handler Type Erasure

/// Type-erased action handler collected from the DSL.
///
/// Wraps a strongly-typed action handler into a generic form that can be stored and invoked
/// by the runtime. The runtime uses `canHandle` to check if this handler supports a specific
/// action type.
public struct AnyActionHandler<State: StateNodeProtocol>: LandNode {
    private let type: Any.Type
    private let responseType: Any.Type?
    /// Where the handler was declared (`HandleAction`'s `fileID:line`), for the duplicate check.
    package let site: String?
    /// The handler's stages (#1097): prepare builds its resolvers when the action is admitted,
    /// validate and apply run in one call.
    package let entry: any StagedEntry

    /// The DSL's form: every `HandleAction` builds its node through here.
    package init(
        type: Any.Type,
        responseType: Any.Type?,
        site: String? = nil,
        entry: some StagedEntry
    ) {
        self.type = type
        self.responseType = responseType
        self.site = site
        self.entry = entry
    }

    /// The action type, for the one-handler-per-type check.
    package var handledType: Any.Type { type }

    public func canHandle(_ actionType: Any.Type) -> Bool {
        actionType == type
    }

    /// The number of resolvers declared for this handler (0 when none).
    public var resolverCount: Int { entry.declaration?.names.count ?? 0 }

    /// Get the action type that this handler can handle.
    ///
    /// This is useful for schema generation and introspection.
    public func getActionType() -> Any.Type {
        return type
    }

    /// Get the response type for this action handler.
    ///
    /// This is useful for schema generation.
    public func getResponseType() -> Any.Type? {
        return responseType
    }

    /// Validates and, on an accept, applies; returns the response as the handler returned it.
    /// Throws only before it writes: the refusal, or `LandError.invalidActionType` for a payload
    /// of another type.
    package func run(_ state: inout State, action: any Sendable, ctx: LandContext) throws -> any ResponsePayload {
        switch entry.validateApply(&state, action, ctx) {
        case .applied(let response?): return response
        case .applied(nil): preconditionFailure("an action's entry returned no response")
        case .refused(let error): throw error
        case .wrongType: throw LandError.invalidActionType
        }
    }
}

// MARK: - Client Event Handler Type Erasure

/// Type-erased client event handler collected from the DSL.
///
/// Wraps a strongly-typed event handler. Unlike actions, event handlers are typically
/// invoked for all matching events (or specific enum cases if using the generated helpers).
public struct AnyClientEventHandler<State: StateNodeProtocol>: LandNode {
    private let eventType: Any.Type
    /// Where the handler was declared (`HandleEvent`'s `fileID:line`), for the duplicate check.
    package let site: String?
    /// The handler's stages (#1097): validate and apply, in one call. An event has no prepare.
    package let entry: any StagedEntry

    /// The DSL's form: every `HandleEvent` builds its node through here.
    package init<E: ClientEventPayload>(
        eventType: E.Type,
        site: String?,
        entry: some StagedEntry
    ) {
        self.eventType = eventType
        self.site = site
        self.entry = entry
    }

    /// The event type this handler handles.
    package var handledType: Any.Type { eventType }

    public func canHandle(_ eventType: Any.Type) -> Bool {
        self.eventType == eventType
    }

    /// Runs the handler on a value decoded at intake. Returns false, having run nothing, when the
    /// value isn't of this handler's type: a hand-built handler whose type differs from its
    /// descriptor's. That event is skipped, as when it was decoded here (A7 waits for A8).
    /// Throws the refusal, before anything is written.
    package func run(_ state: inout State, event: any ClientEventPayload, ctx: LandContext) throws -> Bool {
        switch entry.validateApply(&state, event, ctx) {
        case .applied: return true
        case .refused(let error): throw error
        case .wrongType: return false
        }
    }
}

// MARK: - Duplicate handlers (#586)

/// A handler declared for an action, client-event or server-input type that already had one
/// (#586), or a type whose wire name another type of the same kind already has (#599). An input
/// runs exactly one `validate` and one `apply`, and is dispatched by name, so a land declares one
/// handler per type and gives each type its own name.
public struct DuplicateHandlerDeclaration: Sendable, Equatable, CustomStringConvertible {
    /// `"action"`, `"client event"`, `"server input"` or `"server event"` (a registered server
    /// event type, named on the wire like a client event); or `"node"`, a node a land declares
    /// once, declared again (#796), with the node's name in `typeName`.
    public let kind: String
    /// The type's name: the duplicate's, or for a shared wire name the second type's.
    public let typeName: String
    /// For a shared wire name: the first type that has it.
    public let firstTypeName: String?
    /// For a shared wire name: the name both types are matched by (#599); nil for one type
    /// declared twice.
    public let wireName: String?
    /// Where the kept handler and the duplicate were declared (`fileID:line`), when known.
    public let firstSite: String?
    public let duplicateSite: String?

    package init(
        kind: String,
        typeName: String,
        firstSite: String?,
        duplicateSite: String?,
        firstTypeName: String? = nil,
        wireName: String? = nil
    ) {
        self.kind = kind
        self.typeName = typeName
        self.firstTypeName = firstTypeName
        self.wireName = wireName
        self.firstSite = firstSite
        self.duplicateSite = duplicateSite
    }

    /// A node a land declares once, declared again (#796): `AccessControl`, `CanJoin`,
    /// `OnJoin`, `OnLeave`, or a `Lifetime` setting such as `Tick`.
    package init(node: String, firstSite: String?, duplicateSite: String?) {
        self.init(kind: "node", typeName: node, firstSite: firstSite, duplicateSite: duplicateSite)
    }

    public var description: String {
        let sites = "at \(firstSite ?? "unknown") and \(duplicateSite ?? "unknown")"
        if kind == "node" {
            return "\(typeName) is declared twice (\(sites)); a land declares it once"
        }
        if let wireName {
            // Event registrations carry no declaration site.
            let located = firstSite == nil && duplicateSite == nil ? "" : " (\(sites))"
            return "\(kind) types \(firstTypeName ?? "unknown") and \(typeName) are both matched by the name \(wireName)\(located); give each type its own name"
        }
        return "\(kind) \(typeName) has two handlers (\(sites)); declare one handler per type"
    }
}
