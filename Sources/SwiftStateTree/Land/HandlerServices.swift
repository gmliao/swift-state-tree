import Foundation

// MARK: - Service markers (#586, #855)

/// A service a handler may read: it only reads, and the same inputs give the same answer.
///
/// This is a contract the compiler can't check. Replay runs a land's handlers and `validate`
/// again on the recorded inputs, so a service that answers differently the second time (a
/// clock, a remote call, a random source) makes replay diverge. Load such data in a resolver
/// instead: its output is recorded, and the handler reads it from its context.
///
/// A service is pure or a sink, never both: split one that does both into two services. A
/// handler's fetch of a type with both markers is ambiguous and doesn't compile. A generic
/// constrained to one marker still reaches such a type, and so does `validate`, which reads it
/// as pure: replay keeps it, and its sink side then runs again on replay. Replay drops a service
/// when its registered type or its stored value is a sink and not pure, so a pure subclass
/// registered under a sink class is dropped too.
public protocol PureLandService: Sendable {}

/// A service a handler may write to and never read from: a metrics counter, a stats recorder,
/// an audit log.
///
/// The contract, which the compiler can't check:
/// - its methods are synchronous and don't block: they enqueue, and the I/O runs elsewhere (a
///   task, a writer thread), never in the handler's step;
/// - nothing they return reaches the state;
/// - they never call back into the land.
///
/// A replaying keeper drops sinks: `get` returns nil there, so a handler's
/// `ctx.services.get(Stats.self)?.note()` does nothing on replay, and a sink's call is never
/// repeated. A service is pure or a sink, never both (`PureLandService`).
///
/// Never branch on whether a sink is present: `guard let stats = ctx.services.get(Stats.self)
/// else { return }` returns early on replay only, so every write after it happens live and not
/// on replay. Call a sink through optional chaining, and keep an `if let` body to the sink's own
/// calls.
public protocol LandSinkService: Sendable {}

/// `ReadOnlyLandService` was renamed `PureLandService` (#855).
@available(*, unavailable, renamed: "PureLandService")
public typealias ReadOnlyLandService = PureLandService

/// `ReadOnlyLandServices` was renamed `PureLandServices` (#855).
@available(*, unavailable, renamed: "PureLandServices")
public typealias ReadOnlyLandServices = PureLandServices

/// The land's services as a handler sees them (`LandContext.services`): only `PureLandService`
/// and `LandSinkService` types can be fetched.
///
/// A handler runs in the land's step, and replay runs it again. A service that is neither
/// marker could answer differently on replay, or repeat a write, so it can't be fetched here:
/// read it in a resolver, whose output is recorded. A service registered under an existential
/// type (`register(x, as: (any P).self)`) can't be fetched either, because an existential
/// doesn't conform to the marker. Register it under its concrete type.
///
/// The markers are a typed guard, not a sandbox: `Mirror(reflecting:)` still shows the stored
/// bag.
public struct HandlerServices: Sendable {
    /// Every registered service; `LandContext.allServices` reads it.
    let base: LandServices

    init(_ base: LandServices) {
        self.base = base
    }

    /// The registered pure service of type `type`, or nil.
    public func get<Service: PureLandService>(_ type: Service.Type) -> Service? {
        base.get(type)
    }

    /// The registered sink of type `type`, or nil (always nil on a replaying keeper).
    public func get<Service: LandSinkService>(_ type: Service.Type) -> Service? {
        base.get(type)
    }

    /// Refused: a handler can fetch only a marked service.
    @available(*, unavailable, message: "a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver")
    public func get<Service>(_ type: Service.Type) -> Service? {
        fatalError("unavailable")
    }
}

/// The land's services as `validate` sees them (`ValidateContext.services`): only
/// `PureLandService` types can be fetched. `validate` decides whether an input may happen, so it
/// has no place for a write, and a sink call from it would repeat for a refused input.
///
/// A service registered under an existential type can't be fetched here; register it under its
/// concrete type.
public struct PureLandServices: Sendable {
    private let base: LandServices

    init(_ base: LandServices) {
        self.base = base
    }

    /// The registered pure service of type `type`, or nil.
    public func get<Service: PureLandService>(_ type: Service.Type) -> Service? {
        base.get(type)
    }
}
