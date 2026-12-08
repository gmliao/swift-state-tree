// #954 P7 (plan 2026-12-05-chain-api.md, rev 0.2), module A: is `@inlinable package` usable across the modules of one package? Run in the plan's Probes section.
@usableFromInline package protocol FlowHostP { associatedtype Key: Hashable }
@usableFromInline package struct Flow<M: FlowHostP> {
    @usableFromInline package var links: [String]
    @inlinable package init() { links = [] }
    @inlinable package func then(_ name: String) -> Flow { var f = self; f.links.append(name); return f }
}
@inlinable package func resumeFlow<M: FlowHostP>(_ f: Flow<M>, _ m: M.Type) -> Int { f.links.count }
