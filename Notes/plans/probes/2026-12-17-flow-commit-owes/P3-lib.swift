// P3: a mirror of the builder's apply/validate overload set, framed and frameless, plain and
// commit, with or without the owing commit twins (OWING defined), for type-check timing.
public protocol FlowValue: Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}
public struct FlowOwing<Next: FlowValue, Owed: Sendable>: Sendable {
    public let next: Next
    public let owes: [Owed]
    public init(_ next: Next, owes: [Owed]) { self.next = next; self.owes = owes }
}
public enum FlowVerdict<Plan> { case accept(Plan), refuse(String) }
public struct Model { public var log: [String] = []; public init() {} }
public struct Frame { public var n = 0; public init() {} }
public enum FlowCommit { case cancelContract }
public struct Chain<Carried: FlowValue> {
    public var links: [String] = []
    public init() {}
    func add<N: FlowValue>(_ s: String) -> Chain<N> { var c = Chain<N>(); c.links = links + [s]; return c }
    // framed
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, _ b: @escaping (inout Model, inout Frame, Carried) -> N) -> Chain<N> { add("\(l):plain") }
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ b: @escaping (inout Model, inout Frame, Carried) -> N) -> Chain<N> { add("\(l):commit") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, _ v: @escaping (Model, Frame, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, inout Frame, Carried, P) -> N) -> Chain<N> { add("\(l):plain") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ v: @escaping (Model, Frame, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, inout Frame, Carried, P) -> N) -> Chain<N> { add("\(l):commit") }
    // frameless
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, _ b: @escaping (inout Model, Carried) -> N) -> Chain<N> { add("\(l):plain0") }
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ b: @escaping (inout Model, Carried) -> N) -> Chain<N> { add("\(l):commit0") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, _ v: @escaping (Model, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, Carried, P) -> N) -> Chain<N> { add("\(l):plain0") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ v: @escaping (Model, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, Carried, P) -> N) -> Chain<N> { add("\(l):commit0") }
#if OWING
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ b: @escaping (inout Model, inout Frame, Carried) -> FlowOwing<N, String>) -> Chain<N> { add("\(l):owing") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ v: @escaping (Model, Frame, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, inout Frame, Carried, P) -> FlowOwing<N, String>) -> Chain<N> { add("\(l):owing") }
    public func apply<N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ b: @escaping (inout Model, Carried) -> FlowOwing<N, String>) -> Chain<N> { add("\(l):owing0") }
    public func validate<P, N: FlowValue>(_ l: String, yields: N.Type, commits: FlowCommit, _ v: @escaping (Model, Carried) -> FlowVerdict<P>, apply: @escaping (inout Model, Carried, P) -> FlowOwing<N, String>) -> Chain<N> { add("\(l):owing0") }
#endif
}
