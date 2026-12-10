// Tests/SwiftStateTreeTransportTests/MessagePackContainerParityTests.swift
//
// #1243: the remaining JSONEncoder parity gaps in MessagePackValueEncoder after #1046.
//
// - A replaced child: once a key's slot is replaced (a scalar, nil, an encoded value or a
//   superEncoder), a nested container opened on it before is stale, and its later writes are
//   dropped, as in JSONEncoder, where they go to an object no longer in the tree. They used to
//   bring the old map back.
// - A same-shape value at the key: a nested keyed container on a key that holds a map (an
//   encoded struct or dictionary, a finished superEncoder) continues that map, and an encoder's
//   keyed container continues the map its single-value container wrote, as in JSONEncoder.
//   It used to start empty and drop what was there.
//
// Where JSONEncoder traps (a precondition on a mismatched shape), MessagePack doesn't: a nested
// container continues a value of its own shape at the key (an encoded array included, which
// JSONEncoder refuses) and replaces any other value. Those cases have no JSON column and pin
// that rule. Each case was probed against JSONEncoder in swift:6.4.3-noble, one process per case.

import Foundation
import Testing
@testable import SwiftStateTreeMessagePack

private struct PKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private struct OneX: Encodable { let x = 1 }
private struct OneZ: Encodable { let z = 3 }

/// One case: what `encode(to:)` does, written once for both encoders.
private struct Body: Encodable, @unchecked Sendable {
    let run: (Encoder) throws -> Void
    func encode(to encoder: Encoder) throws { try run(encoder) }
}

private func k(_ s: String) -> PKey { PKey(s) }

private func map(_ pairs: [(String, MessagePackValue)]) -> MessagePackValue {
    .map(Dictionary(uniqueKeysWithValues: pairs.map { (MessagePackValue.string($0.0), $0.1) }))
}

private let n5 = map([("n", .int(5))])

/// Cases with a JSONEncoder result: the JSON Foundation writes and the MessagePack value that
/// stands for it.
private let parityCases: [(name: String, value: Body, json: String, expected: MessagePackValue)] = [
    ("stale keyed child after a scalar replaced its key (the issue's case)", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(1, forKey: k("x"))
        try c.encode(5, forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":5}"#, n5),
    ("stale unkeyed child after a scalar replaced its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedUnkeyedContainer(forKey: k("n"))
        try n.encode(1)
        try c.encode(5, forKey: k("n"))
        try n.encode(2)
    }, #"{"n":5}"#, n5),
    ("stale keyed child after an encoded struct replaced its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(1, forKey: k("x"))
        try c.encode(OneZ(), forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":{"z":3}}"#, map([("n", map([("z", .int(3))]))])),
    ("stale keyed child after nil replaced its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(1, forKey: k("x"))
        try c.encodeNil(forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":null}"#, map([("n", .nil)])),
    ("stale grandchild after a scalar replaced its grandparent's key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        var m = n.nestedContainer(keyedBy: PKey.self, forKey: k("m"))
        try m.encode(1, forKey: k("x"))
        try c.encode(5, forKey: k("n"))
        try m.encode(2, forKey: k("y"))
    }, #"{"n":5}"#, n5),
    ("stale keyed child after a superEncoder replaced its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(1, forKey: k("x"))
        do {
            var s = c.superEncoder(forKey: k("n")).container(keyedBy: PKey.self)
            try s.encode(2, forKey: k("y"))
        }
        try n.encode(3, forKey: k("z"))
    }, #"{"n":{"y":2}}"#, map([("n", map([("y", .int(2))]))])),
    ("nested keyed container continues an encoded struct at its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(OneX(), forKey: k("n"))
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":{"x":1,"y":2}}"#, map([("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("nested keyed container continues an encoded dictionary at its key", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(["x": 1], forKey: k("n"))
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":{"x":1,"y":2}}"#, map([("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("nested keyed container continues a finished superEncoder's map", Body { e in
        var c = e.container(keyedBy: PKey.self)
        do {
            var s = c.superEncoder(forKey: k("n")).container(keyedBy: PKey.self)
            try s.encode(1, forKey: k("x"))
        }
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try n.encode(2, forKey: k("y"))
    }, #"{"n":{"x":1,"y":2}}"#, map([("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("a nested container two levels down continues the encoded value there", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(["m": ["x": 1]], forKey: k("n"))
        var n = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        var m = n.nestedContainer(keyedBy: PKey.self, forKey: k("m"))
        try m.encode(2, forKey: k("y"))
    }, #"{"n":{"m":{"x":1,"y":2}}}"#, map([("n", map([("m", map([("x", .int(1)), ("y", .int(2))]))]))])),
    ("superEncoder(forKey:) after an encoded struct replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(OneX(), forKey: k("n"))
        var s = c.superEncoder(forKey: k("n")).container(keyedBy: PKey.self)
        try s.encode(2, forKey: k("y"))
    }, #"{"n":{"y":2}}"#, map([("n", map([("y", .int(2))]))])),
    ("an encoder's keyed container continues the struct its single-value container wrote", Body { e in
        var single = e.singleValueContainer()
        try single.encode(OneX())
        var c = e.container(keyedBy: PKey.self)
        try c.encode(2, forKey: k("y"))
    }, #"{"x":1,"y":2}"#, map([("x", .int(1)), ("y", .int(2))])),
]

/// Cases where JSONEncoder traps (a precondition on a mismatched shape; probed, exit 132): the
/// MessagePack rule is that a nested container continues a value of its own shape and replaces
/// any other.
private let trapCases: [(name: String, value: Body, expected: MessagePackValue)] = [
    ("nested unkeyed container after an encoded array continues it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode([1], forKey: k("n"))
        var n = c.nestedUnkeyedContainer(forKey: k("n"))
        try n.encode(2)
    }, map([("n", .array([.int(1), .int(2)]))])),
    ("nested unkeyed container after an empty encoded array continues it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode([Int](), forKey: k("n"))
        var n = c.nestedUnkeyedContainer(forKey: k("n"))
        try n.encode(2)
    }, map([("n", .array([.int(2)]))])),
    ("nested unkeyed container after a nested keyed one on the key replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        var a = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try a.encode(1, forKey: k("x"))
        var b = c.nestedUnkeyedContainer(forKey: k("n"))
        try b.encode(2)
        try a.encode(3, forKey: k("z"))
    }, map([("n", .array([.int(2)]))])),
    ("nested unkeyed container after an encoded struct replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(OneX(), forKey: k("n"))
        var b = c.nestedUnkeyedContainer(forKey: k("n"))
        try b.encode(2)
    }, map([("n", .array([.int(2)]))])),
    ("nested keyed container after an encoded array replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode([1], forKey: k("n"))
        var b = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try b.encode(2, forKey: k("y"))
    }, map([("n", map([("y", .int(2))]))])),
    ("nested keyed container after a scalar replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encode(5, forKey: k("n"))
        var b = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try b.encode(2, forKey: k("y"))
    }, map([("n", map([("y", .int(2))]))])),
    ("nested keyed container after nil replaces it", Body { e in
        var c = e.container(keyedBy: PKey.self)
        try c.encodeNil(forKey: k("n"))
        var b = c.nestedContainer(keyedBy: PKey.self, forKey: k("n"))
        try b.encode(2, forKey: k("y"))
    }, map([("n", map([("y", .int(2))]))])),
    ("an encoder's unkeyed container after its keyed one replaces it", Body { e in
        var a = e.container(keyedBy: PKey.self)
        try a.encode(1, forKey: k("x"))
        var b = e.unkeyedContainer()
        try b.encode(2)
    }, .array([.int(2)])),
]

@Suite("MessagePack matches JSONEncoder on replaced children and same-shape values at a key (#1243)")
struct MessagePackContainerParityTests {
    @Test("Each case writes what JSONEncoder writes", arguments: parityCases.indices)
    func matchesJSONEncoder(_ index: Int) throws {
        let entry = parityCases[index]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(entry.value), as: UTF8.self)
        #expect(json == entry.json, "\(entry.name): Foundation wrote \(json)")
        let value = try MessagePackValueEncoder().encode(entry.value)
        #expect(value == entry.expected, "\(entry.name): \(value)")
    }

    @Test("Where JSONEncoder traps, a nested container continues its own shape and replaces any other", arguments: trapCases.indices)
    func pinsTheRuleWhereJSONTraps(_ index: Int) throws {
        let entry = trapCases[index]
        let value = try MessagePackValueEncoder().encode(entry.value)
        #expect(value == entry.expected, "\(entry.name): \(value)")
    }
}
