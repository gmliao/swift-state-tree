import Foundation

// The entries' resolvers (#769 R1, #1097).
//
// An action, OnInitialize or OnFinalize declares its resolvers in its chain's prepare stage
// (LandDSL+Chain.swift): a closure that builds `Resolver` values. It runs at the point that admits
// the input, reads the State, the input and a read-only context, and returns one optional value
// per resolver (`nil`: nothing is fetched). Each value's `Dependencies` is the land's `Services`,
// so a resolver that needs a capability the land's services lack doesn't compile. validate and
// apply get the outputs as a typed parameter, after the input: one output, or a tuple of them in
// declaration order.
//
// CanJoin, OnJoin and OnLeave keep `ContextResolver` metatypes until #769 R3, and get their
// outputs as typed parameters too.

/// An entry with resolvers, typed by the land's services: the land body's builder takes it only
/// where `Services` is the land's, so a resolver's `Dependencies` is checked at the declaration.
public struct ResolvingNode<Node: Sendable, Services: Sendable>: Sendable {
    package let node: Node

    package init(_ node: Node) {
        self.node = node
    }
}

/// The output of a `ContextResolver` (CanJoin, OnJoin, OnLeave, until #769 R3).
func contextResolverOutput<R: ContextResolver>(_ type: R.Type, in ctx: LandContext) -> R.Output? {
    ctx.resolverOutput(
        R.Output.self,
        named: ResolverExecutor.convertResolverTypeToPropertyName(String(describing: R.self))
    )
}


/// Registers a handler called when a player joins, with a resolver. Its output arrives as a
/// typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnJoin<State: StateNodeProtocol, R1: ContextResolver>(
    resolvers: R1.Type,
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, R1.Output?, LandContext) -> Void
) -> OnJoinNode<State> {
    OnJoinNode(
        handler: { state, ctx in body(&state, contextResolverOutput(R1.self, in: ctx), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self)]
    )
}

/// Registers a handler called when a player leaves, with a resolver. Its output arrives as
/// a typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnLeave<State: StateNodeProtocol, R1: ContextResolver>(
    resolvers: R1.Type,
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, R1.Output?, LandContext) -> Void
) -> OnLeaveNode<State> {
    OnLeaveNode(
        handler: { state, ctx in body(&state, contextResolverOutput(R1.self, in: ctx), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self)]
    )
}

/// Registers a join check with a resolver. Its output arrives as a typed parameter
/// (#769). `ContextResolver` metatypes stay here until #769 R3.
public func CanJoin<State: StateNodeProtocol, R1: ContextResolver>(
    resolvers: R1.Type,
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (State, PlayerSession, R1.Output?, LandContext) throws -> JoinDecision
) -> CanJoinNode<State> {
    CanJoinNode(
        handler: { state, session, ctx in try body(state, session, contextResolverOutput(R1.self, in: ctx), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self)]
    )
}

/// Registers a handler called when a player joins, with 2 resolvers. Its outputs arrive as a
/// typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnJoin<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver>(
    resolvers: (R1.Type, R2.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), LandContext) -> Void
) -> OnJoinNode<State> {
    OnJoinNode(
        handler: { state, ctx in body(&state, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self)]
    )
}

/// Registers a handler called when a player leaves, with 2 resolvers. Its outputs arrive as
/// a typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnLeave<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver>(
    resolvers: (R1.Type, R2.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, (R1.Output?, R2.Output?), LandContext) -> Void
) -> OnLeaveNode<State> {
    OnLeaveNode(
        handler: { state, ctx in body(&state, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self)]
    )
}

/// Registers a join check with 2 resolvers. Its outputs arrive as a typed parameter
/// (#769). `ContextResolver` metatypes stay here until #769 R3.
public func CanJoin<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver>(
    resolvers: (R1.Type, R2.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (State, PlayerSession, (R1.Output?, R2.Output?), LandContext) throws -> JoinDecision
) -> CanJoinNode<State> {
    CanJoinNode(
        handler: { state, session, ctx in try body(state, session, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self)]
    )
}

/// Registers a handler called when a player joins, with 3 resolvers. Its outputs arrive as a
/// typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnJoin<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver, R3: ContextResolver>(
    resolvers: (R1.Type, R2.Type, R3.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void
) -> OnJoinNode<State> {
    OnJoinNode(
        handler: { state, ctx in body(&state, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx), contextResolverOutput(R3.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self), ResolverExecutor.createExecutor(for: R3.self)]
    )
}

/// Registers a handler called when a player leaves, with 3 resolvers. Its outputs arrive as
/// a typed parameter (#769). `ContextResolver` metatypes stay here until #769 R3.
public func OnLeave<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver, R3: ContextResolver>(
    resolvers: (R1.Type, R2.Type, R3.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void
) -> OnLeaveNode<State> {
    OnLeaveNode(
        handler: { state, ctx in body(&state, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx), contextResolverOutput(R3.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self), ResolverExecutor.createExecutor(for: R3.self)]
    )
}

/// Registers a join check with 3 resolvers. Its outputs arrive as a typed parameter
/// (#769). `ContextResolver` metatypes stay here until #769 R3.
public func CanJoin<State: StateNodeProtocol, R1: ContextResolver, R2: ContextResolver, R3: ContextResolver>(
    resolvers: (R1.Type, R2.Type, R3.Type),
    fileID: String = #fileID,
    line: Int = #line,
    _ body: @escaping @Sendable (State, PlayerSession, (R1.Output?, R2.Output?, R3.Output?), LandContext) throws -> JoinDecision
) -> CanJoinNode<State> {
    CanJoinNode(
        handler: { state, session, ctx in try body(state, session, (contextResolverOutput(R1.self, in: ctx), contextResolverOutput(R2.self, in: ctx), contextResolverOutput(R3.self, in: ctx)), ctx) },
        site: "\(fileID):\(line)",
        resolverExecutors: [ResolverExecutor.createExecutor(for: R1.self), ResolverExecutor.createExecutor(for: R2.self), ResolverExecutor.createExecutor(for: R3.self)]
    )
}
