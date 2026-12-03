// Probes for Notes/plans/2026-12-03-handler-service-markers.md (#855). Not built by the package.
// P1: model.swift is compiled as module Land, once per variant (-DNOBOTH, -DPARENT, -DFALLBACK, or none for A):
//   swiftc -swift-version 6 [-D<variant>] -parse-as-library -emit-module -emit-library -static -module-name Land -package-name sst model.swift -emit-module-path out/Land.swiftmodule -o out/libLand.a
//   swiftc -swift-version 6 -I out -L out -lLand main.swift -o out/ok && out/ok
//   swiftc -swift-version 6 -typecheck -I out -package-name client bad-<case>.swift
// P2: swiftc -swift-version 6 sinkfilter.swift && ./sinkfilter
// P3: model.swift with -DFALLBACK -DBOTHUNAVAILABLE; validate-model.swift as module V, with and without -DVALIDATEBOTH

// ===== model.swift (rev 2: adds BOTHUNAVAILABLE)
/*
// A standalone model of the #855 API: LandServices as today, the two markers, and the handler's view.
public struct LandServices: Sendable {
    private var services: [ObjectIdentifier: any Sendable] = [:]
    public init() {}
    public mutating func register<S: Sendable>(_ s: S, as type: S.Type) { services[ObjectIdentifier(type)] = s }
    public func get<S: Sendable>(_ type: S.Type) -> S? { services[ObjectIdentifier(type)] as? S }
}
#if PARENT
public protocol _LandStepService: Sendable {}
public protocol PureLandService: _LandStepService {}
public protocol LandSinkService: _LandStepService {}
#else
public protocol PureLandService: Sendable {}
public protocol LandSinkService: Sendable {}
#endif
@available(*, unavailable, renamed: "PureLandService")
public typealias ReadOnlyLandService = PureLandService

#if PARENT
/// Variant B: one parent marker.
public struct HandlerServices: Sendable {
    let base: LandServices
    public func get<S: _LandStepService>(_ type: S.Type) -> S? { base.get(type) }
}
#else
/// Variant A: two overloads, and one for a type with both markers.
public struct HandlerServices: Sendable {
    let base: LandServices
    public func get<S: PureLandService>(_ type: S.Type) -> S? { base.get(type) }
    public func get<S: LandSinkService>(_ type: S.Type) -> S? { base.get(type) }
    #if FALLBACK
    @available(*, unavailable, message: "a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver")
    public func get<S>(_ type: S.Type) -> S? { nil }
    #endif
    #if BOTHUNAVAILABLE
    @available(*, unavailable, message: "a service is either pure or a sink; split it into two")
    public func get<S: PureLandService & LandSinkService>(_ type: S.Type) -> S? { nil }
    #elseif !NOBOTH
    public func get<S: PureLandService & LandSinkService>(_ type: S.Type) -> S? { base.get(type) }
    #endif
}
#endif
public struct LandContext: Sendable {
    package let allServices: LandServices
    public var services: HandlerServices { HandlerServices(base: allServices) }
    public init(_ s: LandServices) { allServices = s }
}
*/

// ===== main.swift
/*
import Land
struct Config: PureLandService { let damage = 3 }
final class Stats: LandSinkService, @unchecked Sendable { func note() {} }
struct Both: PureLandService, LandSinkService {}
protocol ConfigP: PureLandService { var damage: Int { get } }
struct ConfigImpl: ConfigP { let damage = 5 }
func handler(_ ctx: LandContext) -> Int {
    ctx.services.get(Stats.self)?.note()
    _ = ctx.services.get(Both.self)
    return (ctx.services.get(Config.self)?.damage ?? 0) + (ctx.services.get(ConfigImpl.self)?.damage ?? 0)
}
var s = LandServices()
s.register(Config(), as: Config.self); s.register(Stats(), as: Stats.self); s.register(Both(), as: Both.self); s.register(ConfigImpl(), as: ConfigImpl.self)
print("ok:", handler(LandContext(s)))
*/

// ===== bad-unmarked.swift
/*
import Land
final class Clock: @unchecked Sendable { func now() -> Int { 0 } }
func handler(_ ctx: LandContext) -> Int { ctx.services.get(Clock.self)?.now() ?? 0 }
*/

// ===== bad-existential.swift
/*
import Land
protocol ConfigP: PureLandService { var damage: Int { get } }
func handler(_ ctx: LandContext) -> Int { ctx.services.get((any ConfigP).self)?.damage ?? 0 }
*/

// ===== bad-oldname.swift
/*
import Land
struct Legacy: ReadOnlyLandService {}
*/

// ===== bad-generic.swift
/*
import Land
// A generic helper that forwards an unconstrained type.
func fetch<S: Sendable>(_ ctx: LandContext, _ t: S.Type) -> S? { ctx.services.get(t) }
*/

// ===== bad-package.swift
/*
import Land
// A client in another package reaching the unrestricted bag.
final class Clock: @unchecked Sendable {}
func handler(_ ctx: LandContext) -> Bool { ctx.allServices.get(Clock.self) != nil }
*/

// ===== sinkfilter.swift
/*
// Can a services bag drop every sink by protocol, as a replay keeper's init would?
protocol LandSinkService: Sendable {}
protocol PureLandService: Sendable {}
final class Stats: LandSinkService, @unchecked Sendable {}
struct Config: PureLandService {}
struct Both: PureLandService, LandSinkService {}
let bag: [ObjectIdentifier: any Sendable] = [ObjectIdentifier(Stats.self): Stats(), ObjectIdentifier(Config.self): Config(), ObjectIdentifier(Both.self): Both()]
let kept = bag.filter { !($0.value is any LandSinkService) }
print("kept:", kept.values.map { String(describing: type(of: $0)) }.sorted())
*/

// ===== ok-split.swift (P3, rev 2)
/*
import Land
struct Config: PureLandService { let damage = 3 }
final class Stats: LandSinkService, @unchecked Sendable { func note() {} }
protocol ConfigP: PureLandService { var damage: Int { get } }
struct ConfigImpl: ConfigP { let damage = 5 }
func handler(_ ctx: LandContext) -> Int {
    ctx.services.get(Stats.self)?.note()
    return (ctx.services.get(Config.self)?.damage ?? 0) + (ctx.services.get(ConfigImpl.self)?.damage ?? 0)
}
*/

// ===== bad-both.swift (P3, rev 2)
/*
import Land
struct Both: PureLandService, LandSinkService {}
func handler(_ ctx: LandContext) -> Bool { ctx.services.get(Both.self) != nil }
*/

// ===== validate-model.swift (P3, rev 2)
/*
// validate's view: one pure overload, plus (VALIDATEBOTH) an unavailable both-markers overload.
public protocol PureLandService: Sendable {}
public protocol LandSinkService: Sendable {}
public struct PureLandServices: Sendable {
    public init() {}
    public func get<S: PureLandService>(_ type: S.Type) -> S? { nil }
    #if VALIDATEBOTH
    @available(*, unavailable, message: "a service is either pure or a sink; split it into two")
    public func get<S: PureLandService & LandSinkService>(_ type: S.Type) -> S? { nil }
    #endif
}
*/

// ===== validate-both.swift (P3, rev 2)
/*
import V
struct Both: PureLandService, LandSinkService {}
struct Config: PureLandService {}
func validate(_ s: PureLandServices) -> Bool { s.get(Both.self) != nil && s.get(Config.self) == nil }
*/
