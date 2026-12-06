import Foundation

// The four stages' chain spelling (#1097, plan §4.2–§4.3).
//
// A handler's stages are a one-link chain. The entry's call starts it (`HandleAction(X.self)`,
// `OnInitialize()`), and one method call, named after the first stage present, takes every stage
// as a trailing closure:
//
// ```swift
// HandleAction(Buy.self).prepare { state, action, ctx in
//     Price(itemID: action.itemID)
// } validate: { state, action, price, ctx -> Verdict<Int> in
//     guard let price else { return .refuse(ShopError.notFound) }
//     return .accept(price.amount)
// } apply: { state, action, price, amount, ctx in
//     state.gold -= amount
//     return BuyResponse(ok: true)
// }
// ```
//
// - prepare reads the State, the input and a read-only context, and returns the resolvers to run
//   (one optional value per resolver; `nil`: nothing is fetched). It can't fail.
// - resolve runs them off the actor; it is the only stage that throws.
// - validate reads the **current** State, the input and the outputs, and returns a `Verdict`:
//   `.accept(plan)` or `.refuse(error)`. It can't throw.
// - apply writes, with the plan; it can't fail.
//
// validate and apply run back to back in one turn segment: the framework never awaits between
// them (`Notes/design/handler-principles.md`, rule 2). A stage left out takes the default: no
// prepare, nothing is resolved; no validate, the input is accepted with no plan. The closure-only
// call, `HandleAction(X.self) { state, action, ctx in ... }`, is apply alone.
//
// A validate that refuses before it accepts writes its type: `-> Verdict<Plan> in`. Swift infers
// a closure's result from its statements in order, so a `.refuse` first leaves `Plan` unknown.
// `Verdict { ... }` turns throwing guards into a verdict. A client event has no prepare stage:
// events are notifications, and work that needs a resolver uses an action.

/// What `validate` decides (#1097): the input happens with this plan, or it is refused with
/// nothing written.
public enum Verdict<Plan> {
    /// The input happens: `apply` runs with the plan, in the same call.
    case accept(Plan)
    /// The input is refused before anything is written; the caller gets the error.
    case refuse(any Error)
}

extension Verdict: Sendable where Plan: Sendable {}

extension Verdict where Plan == Void {
    /// `.accept` with nothing to pass to `apply`.
    public static var accept: Verdict<Void> { .accept(()) }
}

extension Verdict {
    /// A plan computed by code that throws: a throw becomes the refusal, before the write, as
    /// every refusal is.
    public init(catching body: () throws -> Plan) {
        do {
            self = .accept(try body())
        } catch {
            self = .refuse(error)
        }
    }

    /// The plan, or the refusal thrown: today's nodes run a throwing validate.
    func planOrThrow() throws -> Plan {
        switch self {
        case .accept(let plan): return plan
        case .refuse(let error): throw error
        }
    }
}


// MARK: - HandleAction

/// The start of an action handler's chain: `HandleAction(X.self)`, followed by `.validate`,
/// `.prepare`, or nothing but a trailing closure (the apply-only shorthand).
public struct ActionChain<A: ActionPayload>: Sendable {
    let site: String
}

/// Starts an action handler's chain (#1097). Follow it with `.validate { } apply: { }`,
/// `.prepare { } apply: { }` or `.prepare { } validate: { } apply: { }`.
///
/// One handler per action type: a second `HandleAction` for the same type, in any form, is
/// refused at registration (`LandRegistrationError.duplicateHandlers`).
public func HandleAction<A: ActionPayload>(
    _ type: A.Type,
    fileID: String = #fileID,
    line: Int = #line
) -> ActionChain<A> {
    ActionChain(site: "\(fileID):\(line)")
}

extension ActionChain {
    /// validate, then apply with the plan it returned.
    public func validate<State: StateNodeProtocol, Plan>(
        _ validate: @escaping @Sendable (State, A, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, A, Plan, LandContext) -> A.Response
    ) -> AnyActionHandler<State> {
        makeActionHandler(A.self, site: site, resolvers: nil) { state, action, ctx in
            let plan = try validate(state, action, ValidateContext(ctx)).planOrThrow()
            return apply(&state, action, plan, ctx)
        }
    }

    /// validate with no plan, then apply.
    public func validate<State: StateNodeProtocol>(
        _ validate: @escaping @Sendable (State, A, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, A, LandContext) -> A.Response
    ) -> AnyActionHandler<State> {
        makeActionHandler(A.self, site: site, resolvers: nil) { state, action, ctx in
            try validate(state, action, ValidateContext(ctx)).planOrThrow()
            return apply(&state, action, ctx)
        }
    }


    /// prepare (1 resolver), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> R1?,
        apply: @escaping @Sendable (inout State, A, R1.Output?, LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name], services: Services.self, site: site) { state, action, ctx in
                r1.executors(prepare(state, action, ctx))
            },
            invoke: { state, action, ctx in
                apply(&state, action, r1.output(in: ctx), ctx)
            }
        ))
    }

    /// prepare (1 resolver), validate, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> R1?,
        validate: @escaping @Sendable (State, A, R1.Output?, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, A, R1.Output?, Plan, LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name], services: Services.self, site: site) { state, action, ctx in
                r1.executors(prepare(state, action, ctx))
            },
            invoke: { state, action, ctx in
                let outputs = r1.output(in: ctx)
                let plan = try validate(state, action, outputs, ValidateContext(ctx)).planOrThrow()
                return apply(&state, action, outputs, plan, ctx)
            }
        ))
    }

    /// prepare (1 resolver), validate with no plan, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> R1?,
        validate: @escaping @Sendable (State, A, R1.Output?, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, A, R1.Output?, LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name], services: Services.self, site: site) { state, action, ctx in
                r1.executors(prepare(state, action, ctx))
            },
            invoke: { state, action, ctx in
                let outputs = r1.output(in: ctx)
                try validate(state, action, outputs, ValidateContext(ctx)).planOrThrow()
                return apply(&state, action, outputs, ctx)
            }
        ))
    }

    /// prepare (2 resolvers), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> (R1?, R2?),
        apply: @escaping @Sendable (inout State, A, (R1.Output?, R2.Output?), LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name, r2.name], services: Services.self, site: site) { state, action, ctx in
                let value = prepare(state, action, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            invoke: { state, action, ctx in
                apply(&state, action, (r1.output(in: ctx), r2.output(in: ctx)), ctx)
            }
        ))
    }

    /// prepare (2 resolvers), validate, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> (R1?, R2?),
        validate: @escaping @Sendable (State, A, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, A, (R1.Output?, R2.Output?), Plan, LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name, r2.name], services: Services.self, site: site) { state, action, ctx in
                let value = prepare(state, action, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            invoke: { state, action, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx))
                let plan = try validate(state, action, outputs, ValidateContext(ctx)).planOrThrow()
                return apply(&state, action, outputs, plan, ctx)
            }
        ))
    }

    /// prepare (2 resolvers), validate with no plan, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> (R1?, R2?),
        validate: @escaping @Sendable (State, A, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, A, (R1.Output?, R2.Output?), LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(makeActionHandler(
            A.self,
            site: site,
            resolvers: actionResolvers(A.self, names: [r1.name, r2.name], services: Services.self, site: site) { state, action, ctx in
                let value = prepare(state, action, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            invoke: { state, action, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx))
                try validate(state, action, outputs, ValidateContext(ctx)).planOrThrow()
                return apply(&state, action, outputs, ctx)
            }
        ))
    }
}

// MARK: - HandleEvent

/// The start of an event handler's chain.
public struct EventChain<E: ClientEventPayload>: Sendable {
    let site: String
}

/// Starts an event handler's chain (#1097). Follow it with `.validate { } apply: { }`. An event has
/// no prepare stage: events are notifications, and work that needs a resolver uses an action.
public func HandleEvent<E: ClientEventPayload>(
    _ type: E.Type,
    fileID: String = #fileID,
    line: Int = #line
) -> EventChain<E> {
    EventChain(site: "\(fileID):\(line)")
}

extension EventChain {
    /// validate, then apply with the plan it returned.
    public func validate<State: StateNodeProtocol, Plan>(
        _ validate: @escaping @Sendable (State, E, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, E, Plan, LandContext) -> Void
    ) -> AnyClientEventHandler<State> {
        AnyClientEventHandler(eventType: E.self, site: site, invoke: { state, input, ctx in
            let plan = try validate(state, input, ValidateContext(ctx)).planOrThrow()
            apply(&state, input, plan, ctx)
        })
    }

    /// validate with no plan, then apply.
    public func validate<State: StateNodeProtocol>(
        _ validate: @escaping @Sendable (State, E, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, E, LandContext) -> Void
    ) -> AnyClientEventHandler<State> {
        AnyClientEventHandler(eventType: E.self, site: site, invoke: { state, input, ctx in
            try validate(state, input, ValidateContext(ctx)).planOrThrow()
            apply(&state, input, ctx)
        })
    }
}

// MARK: - HandleServerInput

/// The start of a server input handler's chain.
public struct ServerInputChain<I: ServerInputPayload>: Sendable {
    let site: String
}

/// Starts a server input handler's chain (#1097). Follow it with `.validate { } apply: { }`.
public func HandleServerInput<I: ServerInputPayload>(
    _ type: I.Type,
    fileID: String = #fileID,
    line: Int = #line
) -> ServerInputChain<I> {
    ServerInputChain(site: "\(fileID):\(line)")
}

extension ServerInputChain {
    /// validate, then apply with the plan it returned.
    public func validate<State: StateNodeProtocol, Plan>(
        _ validate: @escaping @Sendable (State, I, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, I, Plan, LandContext) -> Void
    ) -> AnyServerInputHandler<State> {
        AnyServerInputHandler(inputType: I.self, site: site, invoke: { state, input, ctx in
            let plan = try validate(state, input, ValidateContext(ctx)).planOrThrow()
            apply(&state, input, plan, ctx)
        })
    }

    /// validate with no plan, then apply.
    public func validate<State: StateNodeProtocol>(
        _ validate: @escaping @Sendable (State, I, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, I, LandContext) -> Void
    ) -> AnyServerInputHandler<State> {
        AnyServerInputHandler(inputType: I.self, site: site, invoke: { state, input, ctx in
            try validate(state, input, ValidateContext(ctx)).planOrThrow()
            apply(&state, input, ctx)
        })
    }
}

// MARK: - OnInitialize

/// The start of OnInitialize's chain, with what the land does when a resolver throws.
public struct InitializeChain: Sendable {
    let site: String
    let onResolverFailure: InitializeResolverFailure
}

/// Starts OnInitialize's chain (#1097). Follow it with `.validate { } apply: { }`,
/// `.prepare { } apply: { }` or `.prepare { } validate: { } apply: { }`. A refusal fails the
/// initialization, as an OnInitialize resolver that throws with `.failLand` does: nothing is
/// written, the land is torn down without its destroy handlers, and a waiting join gets the
/// retryable `JOIN_DENIED`.
///
/// - Parameter onResolverFailure: What the land does when a resolver throws (`.failLand`, the
///   default, or `.continue`: the handler runs with no outputs).
public func OnInitialize(
    onResolverFailure: InitializeResolverFailure = .failLand,
    fileID: String = #fileID,
    line: Int = #line
) -> InitializeChain {
    InitializeChain(site: "\(fileID):\(line)", onResolverFailure: onResolverFailure)
}

extension InitializeChain {
    /// validate, then apply with the plan it returned.
    public func validate<State: StateNodeProtocol, Plan>(
        _ validate: @escaping @Sendable (State, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, Plan, LandContext) -> Void
    ) -> LifetimeDirective<State> {
        initializeDirective(site: site, InitializeHandler(invoke: { state, ctx in
            let plan = try validate(state, ValidateContext(ctx)).planOrThrow()
            apply(&state, plan, ctx)
        }), resolvers: nil, onResolverFailure: onResolverFailure)
    }

    /// validate with no plan, then apply.
    public func validate<State: StateNodeProtocol>(
        _ validate: @escaping @Sendable (State, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, LandContext) -> Void
    ) -> LifetimeDirective<State> {
        initializeDirective(site: site, InitializeHandler(invoke: { state, ctx in
            try validate(state, ValidateContext(ctx)).planOrThrow()
            apply(&state, ctx)
        }), resolvers: nil, onResolverFailure: onResolverFailure)
    }


    /// prepare (1 resolver), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> R1?,
        apply: @escaping @Sendable (inout State, R1.Output?, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                apply(&state, r1.output(in: ctx), ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name], servicesType: Services.self, site: site) { state, ctx in
                r1.executors(prepare(state, ctx))
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (1 resolver), validate, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> R1?,
        validate: @escaping @Sendable (State, R1.Output?, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, R1.Output?, Plan, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = r1.output(in: ctx)
                let plan = try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, plan, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name], servicesType: Services.self, site: site) { state, ctx in
                r1.executors(prepare(state, ctx))
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (1 resolver), validate with no plan, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> R1?,
        validate: @escaping @Sendable (State, R1.Output?, ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, R1.Output?, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services {
        let r1 = ResolverSlot(R1.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = r1.output(in: ctx)
                try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name], servicesType: Services.self, site: site) { state, ctx in
                r1.executors(prepare(state, ctx))
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (2 resolvers), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?),
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                apply(&state, (r1.output(in: ctx), r2.output(in: ctx)), ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (2 resolvers), validate, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?),
        validate: @escaping @Sendable (State, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), Plan, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx))
                let plan = try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, plan, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (2 resolvers), validate with no plan, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?),
        validate: @escaping @Sendable (State, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx))
                try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(2)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (3 resolvers), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, R3: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?, R3?),
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self), r3 = ResolverSlot(R3.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                apply(&state, (r1.output(in: ctx), r2.output(in: ctx), r3.output(in: ctx)), ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name, r3.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(3)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                r3.append(value.2, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (3 resolvers), validate, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, R3: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?, R3?),
        validate: @escaping @Sendable (State, (R1.Output?, R2.Output?, R3.Output?), ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), Plan, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self), r3 = ResolverSlot(R3.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx), r3.output(in: ctx))
                let plan = try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, plan, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name, r3.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(3)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                r3.append(value.2, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }

    /// prepare (3 resolvers), validate with no plan, then apply.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, R3: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?, R3?),
        validate: @escaping @Sendable (State, (R1.Output?, R2.Output?, R3.Output?), ValidateContext) -> Verdict<Void>,
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self), r3 = ResolverSlot(R3.self)
        return ResolvingNode(initializeDirective(
            site: site,
            InitializeHandler(invoke: { state, ctx in
                let outputs = (r1.output(in: ctx), r2.output(in: ctx), r3.output(in: ctx))
                try validate(state, outputs, ValidateContext(ctx)).planOrThrow()
                apply(&state, outputs, ctx)
            }),
            resolvers: ResolverDeclaration(names: [r1.name, r2.name, r3.name], servicesType: Services.self, site: site) { state, ctx in
                let value = prepare(state, ctx)
                var executors: [any AnyResolverExecutor] = []
                executors.reserveCapacity(3)
                r1.append(value.0, to: &executors)
                r2.append(value.1, to: &executors)
                r3.append(value.2, to: &executors)
                return executors
            },
            onResolverFailure: onResolverFailure
        ))
    }
}

// MARK: - OnFinalize

/// The start of OnFinalize's chain.
public struct FinalizeChain: Sendable {
    let site: String
}

/// Starts OnFinalize's chain (#1097). Follow it with `.prepare { } apply: { }`. OnFinalize has no
/// validate: the land is ending, so a refusal would have nothing to act on. A resolver that
/// throws skips apply; the teardown goes on.
public func OnFinalize(
    fileID: String = #fileID,
    line: Int = #line
) -> FinalizeChain {
    FinalizeChain(site: "\(fileID):\(line)")
}

extension FinalizeChain {
    /// prepare (1 resolver), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> R1?,
        apply: @escaping @Sendable (inout State, R1.Output?, LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services {
        let site = self.site
        let r1 = ResolverSlot(R1.self)
        let declaration = ResolverDeclaration<State>(names: [r1.name], servicesType: Services.self, site: site) { state, ctx in
            r1.executors(prepare(state, ctx))
        }
        return ResolvingNode { config in
            guard config.claim(.onFinalize, at: site) else { return }
            config.onFinalize = { state, ctx in apply(&state, r1.output(in: ctx), ctx) }
            config.onFinalizeResolvers = declaration
        }
    }

    /// prepare (2 resolvers), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?),
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
        let site = self.site
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self)
        let declaration = ResolverDeclaration<State>(names: [r1.name, r2.name], servicesType: Services.self, site: site) { state, ctx in
            let value = prepare(state, ctx)
            var executors: [any AnyResolverExecutor] = []
            executors.reserveCapacity(2)
            r1.append(value.0, to: &executors)
            r2.append(value.1, to: &executors)
            return executors
        }
        return ResolvingNode { config in
            guard config.claim(.onFinalize, at: site) else { return }
            config.onFinalize = { state, ctx in apply(&state, (r1.output(in: ctx), r2.output(in: ctx)), ctx) }
            config.onFinalizeResolvers = declaration
        }
    }

    /// prepare (3 resolvers), then apply with the outputs.
    public func prepare<State: StateNodeProtocol, Services: Sendable, R1: Resolver, R2: Resolver, R3: Resolver>(
        _ prepare: @escaping @Sendable (State, ValidateContext) -> (R1?, R2?, R3?),
        apply: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void
    ) -> ResolvingNode<LifetimeDirective<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
        let site = self.site
        let r1 = ResolverSlot(R1.self), r2 = ResolverSlot(R2.self), r3 = ResolverSlot(R3.self)
        let declaration = ResolverDeclaration<State>(names: [r1.name, r2.name, r3.name], servicesType: Services.self, site: site) { state, ctx in
            let value = prepare(state, ctx)
            var executors: [any AnyResolverExecutor] = []
            executors.reserveCapacity(3)
            r1.append(value.0, to: &executors)
            r2.append(value.1, to: &executors)
            r3.append(value.2, to: &executors)
            return executors
        }
        return ResolvingNode { config in
            guard config.claim(.onFinalize, at: site) else { return }
            config.onFinalize = { state, ctx in apply(&state, (r1.output(in: ctx), r2.output(in: ctx), r3.output(in: ctx)), ctx) }
            config.onFinalizeResolvers = declaration
        }
    }

}
