// #954 P3 (plan 2026-12-05-chain-api.md): a flow engine written outside the core, on Turn's public API, generic over the
// machine, with each instance's record held as plain data in the model. Typechecked against
// SwiftStateTurns built at fa3ffa1d (main 3c728337 + #1094), with its macro plugin.
import SwiftStateTurns

/// What crosses a seam: plain data, so the instance record stays `@PlainData` (D1, D2).
public protocol FlowValue: PlainData, Sendable {}

/// An instance's ticket: its key and the generation it began under (D1). The core already
/// abandons a superseded or ended key's requests and steps their results as late (stale).
@PlainData
public struct FlowTicket<Key: Hashable & Sendable & PlainData>: Hashable, Sendable {
    public let key: Key
    public let generation: Generation
    @inlinable public init(key: Key, generation: Generation) { self.key = key; self.generation = generation }
}

public enum FlowConflict: Sendable { case reject, supersede }

extension Turn where M.Key: PlainData {
    /// Begins an instance under `key`: `.reject` refuses while one runs; `.supersede` starts the
    /// key again, which abandons the old instance's requests, timer and follow-ups.
    @inlinable
    public mutating func beginFlow(_ key: M.Key, _ conflict: FlowConflict) -> (FlowTicket<M.Key>, superseded: Bool)? {
        if conflict == .reject, isLive(key) { return nil }
        let superseded = start(key)
        guard let generation = generation(of: key) else { return nil }   // the core has ended
        return (FlowTicket(key: key, generation: generation), superseded)
    }

    /// The seam check every link's re-entry runs first.
    @inlinable
    public func isCurrent(_ ticket: FlowTicket<M.Key>) -> Bool { generation(of: ticket.key) == ticket.generation }
}

// A machine that adopts it: an instance table keyed by the flow key, its phase an enum.
@PlainData enum JoinLink: String, Sendable { case canJoin, decide, slot, insert, append }
@PlainData struct Outputs: FlowValue { var ok: Bool }
@PlainData enum Key: Hashable, Sendable { case join(Int) }

@PlainData
struct JoinRecord: Sendable {
    var ticket: FlowTicket<Key>
    var phase: JoinLink
    var carried: (any FlowValue)?
}

@PlainData
struct ProbeMachine: TurnMachine {
    enum Input: Sendable { case join(Int), resolved(FlowTicket<Key>, Outputs) }
    enum Effect: Sendable { case canJoin(FlowTicket<Key>, Int) }
    enum Output: Sendable {}
    typealias Reply = Bool
    var flows: [Key: JoinRecord] = [:]

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .join(let player):
            guard let (ticket, _) = turn.beginFlow(.join(player), .supersede) else { return }
            flows[.join(player)] = JoinRecord(ticket: ticket, phase: .canJoin, carried: nil)
            _ = turn.request(.canJoin(ticket, player), for: ticket.key)
        case .resolved(let ticket, let outputs):
            guard turn.isCurrent(ticket), var record = flows[ticket.key], record.phase == .canJoin else { return }
            record.phase = .decide
            record.carried = outputs
            flows[ticket.key] = record
        }
    }
}
