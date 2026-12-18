// A mirror of the flow builder's apply overloads (not the real module): the plain apply, the
// plain commit apply, and the owing commit apply, told apart by the closure's return type.
public protocol FlowValue: Sendable {}
extension Int: FlowValue {}
/// What an owing commit apply returns. Not a FlowValue, so no plain overload can yield it.
public struct FlowOwing<Next: FlowValue, Owed: Sendable>: Sendable {
    public let next: Next
    public let owes: [Owed]
    public init(_ next: Next, owes: [Owed]) { self.next = next; self.owes = owes }
}
public struct Model { public var log: [String] = []; public init() {} }
public enum FlowCommit { case cancelContract }
public struct Chain<Carried: FlowValue> {
    public var links: [String] = []
    public init() {}
    public func apply<Next: FlowValue>(_ label: String, yields: Next.Type, _ body: @escaping (inout Model, Carried) -> Next) -> Chain<Next> {
        var c = Chain<Next>(); c.links = links + ["\(label):plain"]; return c
    }
    public func apply<Next: FlowValue>(_ label: String, yields: Next.Type, commits: FlowCommit, _ body: @escaping (inout Model, Carried) -> Next) -> Chain<Next> {
        var c = Chain<Next>(); c.links = links + ["\(label):commit"]; return c
    }
    public func apply<Next: FlowValue>(_ label: String, yields: Next.Type, commits: FlowCommit, _ body: @escaping (inout Model, Carried) -> FlowOwing<Next, String>) -> Chain<Next> {
        var c = Chain<Next>(); c.links = links + ["\(label):commitOwing"]; return c
    }
}
