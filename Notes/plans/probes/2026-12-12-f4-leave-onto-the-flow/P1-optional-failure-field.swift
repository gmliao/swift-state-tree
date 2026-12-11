// P1 (F4-0): adding `resolverFailure: ResolverFailure?` to a recorded lifecycle event with
// synthesized Codable. (a) A nil field: are the encoded bytes identical to the struct
// without it? (b) Does a record written without the field decode in the new shape?
// (c) Does a record with the field decode in the old shape (an older reader)?
// Shapes copy ReevaluationRecordedLifecycleEvent (ActionRecorder.swift:452), trimmed to
// the field kinds it has; encoder settings as ReevaluationRecorder.swift:432 and :632.
import Foundation

struct ResolverFailure: Codable, Equatable { let code: String; let description: String }

struct OldEvent: Codable {
    let kind: String; let sequence: Int64; let tickId: Int64
    let playerID: String?; let isGuest: Bool?
    let metadata: [String: String]; let resolverOutputs: [String: String]; let resolvedAtTick: Int64
}
struct NewEvent: Codable {
    let kind: String; let sequence: Int64; let tickId: Int64
    let playerID: String?; let isGuest: Bool?
    let metadata: [String: String]; let resolverOutputs: [String: String]; let resolvedAtTick: Int64
    let resolverFailure: ResolverFailure?
}

for (name, formatting) in [("pretty+sorted", JSONEncoder.OutputFormatting([.prettyPrinted, .sortedKeys])), ("sorted", [.sortedKeys])] {
    let e = JSONEncoder(); e.outputFormatting = formatting
    let old = try! e.encode(OldEvent(kind: "leave", sequence: 7, tickId: 3, playerID: "p1", isGuest: nil, metadata: [:], resolverOutputs: ["r": "x"], resolvedAtTick: 3))
    let newNil = try! e.encode(NewEvent(kind: "leave", sequence: 7, tickId: 3, playerID: "p1", isGuest: nil, metadata: [:], resolverOutputs: ["r": "x"], resolvedAtTick: 3, resolverFailure: nil))
    print("(a) \(name): nil field bytes identical: \(old == newNil)")
    let decodedNew = try? JSONDecoder().decode(NewEvent.self, from: old)
    print("(b) \(name): old record decodes as new: \(decodedNew != nil), failure nil: \(decodedNew?.resolverFailure == nil)")
    let withFailure = try! e.encode(NewEvent(kind: "leave", sequence: 7, tickId: 3, playerID: "p1", isGuest: nil, metadata: [:], resolverOutputs: [:], resolvedAtTick: 3, resolverFailure: ResolverFailure(code: "timeout", description: "deadline")))
    let decodedOld = try? JSONDecoder().decode(OldEvent.self, from: withFailure)
    print("(c) \(name): record with failure decodes as old: \(decodedOld != nil), outputs empty: \(decodedOld?.resolverOutputs.isEmpty == true)")
    if name == "sorted" { print("    \(String(decoding: withFailure, as: UTF8.self))") }
}
