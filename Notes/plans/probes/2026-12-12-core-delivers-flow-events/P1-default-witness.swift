// P1: a default in a refining protocol's extension (FlowHost: TurnMachine, with a
// same-type constraint on an associated type) is the witness for the base protocol's
// requirement, when the core calls it through a generic `M: TurnMachine`. Cases: the
// conformances declared together, declared in separate extensions (as a macro emits them),
// and a host that implements it itself.

struct FlowWait<W> {}

protocol TurnMachine {
    associatedtype Input
    associatedtype BarrierPayload
    mutating func routeEngineInput(_ input: Input) -> Bool
    mutating func handle(_ input: Input)
}
extension TurnMachine {
    mutating func routeEngineInput(_ input: Input) -> Bool { false }
}

protocol FlowHost: TurnMachine where BarrierPayload == FlowWait<HostWait> {
    associatedtype HostWait
    static func flowEvent(of input: Input) -> Int?
    mutating func flowDeliver(_ event: Int)
}
extension FlowHost {
    mutating func routeEngineInput(_ input: Input) -> Bool {
        guard let event = Self.flowEvent(of: input) else { return false }
        flowDeliver(event)
        return true
    }
    mutating func flowDeliver(_ event: Int) { print("  default flowDeliver(\(event))") }
}

final class Core<M: TurnMachine> {
    var machine: M
    init(_ m: M) { machine = m }
    func step(_ input: M.Input) {
        if machine.routeEngineInput(input) { return }
        machine.handle(input)
    }
}

enum In { case flow(Int), host(String) }

struct Together: FlowHost {
    typealias BarrierPayload = FlowWait<Void>
    typealias HostWait = Void
    static func flowEvent(of input: In) -> Int? { if case let .flow(e) = input { e } else { nil } }
    mutating func handle(_ input: In) { print("  handle(\(input))") }
}

struct Split {}
extension Split: TurnMachine {
    typealias BarrierPayload = FlowWait<Void>
    mutating func handle(_ input: In) { print("  handle(\(input))") }
}
extension Split: FlowHost {
    typealias HostWait = Void
    static func flowEvent(of input: In) -> Int? { if case let .flow(e) = input { e } else { nil } }
}

struct Framed: FlowHost {
    typealias BarrierPayload = FlowWait<Void>
    typealias HostWait = Void
    static func flowEvent(of input: In) -> Int? { if case let .flow(e) = input { e } else { nil } }
    mutating func flowDeliver(_ event: Int) { print("  framed flowDeliver(\(event))") }
    mutating func handle(_ input: In) { print("  handle(\(input))") }
}

struct Plain: TurnMachine {
    typealias BarrierPayload = Void
    mutating func handle(_ input: In) { print("  handle(\(input))") }
}

for (name, run) in [
    ("Together", { let c = Core(Together()); c.step(.flow(1)); c.step(.host("a")) }),
    ("Split", { let c = Core(Split()); c.step(.flow(2)); c.step(.host("b")) }),
    ("Framed", { let c = Core(Framed()); c.step(.flow(3)); c.step(.host("c")) }),
    ("Plain", { let c = Core(Plain()); c.step(.flow(4)); c.step(.host("d")) }),
] as [(String, () -> Void)] {
    print(name); run()
}
