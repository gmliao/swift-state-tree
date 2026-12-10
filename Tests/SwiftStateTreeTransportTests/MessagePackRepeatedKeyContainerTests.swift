// Tests/SwiftStateTreeTransportTests/MessagePackRepeatedKeyContainerTests.swift
//
// #1046: two containers opened on one key, or on one encoder, overwrote each other in
// MessagePackValueEncoder; the slot kept only the last writer's fields. Foundation's JSONEncoder
// merges them (it reuses the object or array already at the key, and an encoder's existing
// container), and the maintainer decided MessagePack does the same (2026-12-04). Each case checks
// the JSON Foundation writes and the MessagePack value that stands for it.
//
// Where JSONEncoder doesn't merge, these cases pin that MessagePack doesn't either: a
// `superEncoder(forKey:)` and a scalar written on a key replace what was there.

import Foundation
import Testing
@testable import SwiftStateTreeMessagePack

private struct RKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// The issue's snippet: two keyed containers nested on one key, both written after both opened.
private struct KeyedNestedTwice: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        var a = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        var b = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        try a.encode(1, forKey: RKey("x"))
        try b.encode(2, forKey: RKey("y"))
    }
}

/// Two helpers that each write part of one sub-object, in turn.
private struct KeyedNestedTwiceInTurn: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        try root.encode(0, forKey: RKey("id"))
        try Self.writeX(into: &root)
        try Self.writeY(into: &root)
    }
    private static func writeX(into root: inout KeyedEncodingContainer<RKey>) throws {
        var part = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        try part.encode(1, forKey: RKey("x"))
    }
    private static func writeY(into root: inout KeyedEncodingContainer<RKey>) throws {
        var part = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        try part.encode(2, forKey: RKey("y"))
    }
}

/// Two unkeyed containers nested on one key: their elements go into one array, in write order.
private struct UnkeyedNestedTwice: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        var a = root.nestedUnkeyedContainer(forKey: RKey("n"))
        var b = root.nestedUnkeyedContainer(forKey: RKey("n"))
        try a.encode(1)
        try b.encode(2)
        try a.encode(3)
    }
}

/// Two keyed containers on the encoder itself, as a subclass's `encode(to:)` does after
/// `super.encode(to: encoder)`.
private class RepeatedBase: Encodable, @unchecked Sendable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: RKey.self)
        try container.encode(1, forKey: RKey("base"))
    }
}

private final class RepeatedDerived: RepeatedBase {
    override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: RKey.self)
        try container.encode(2, forKey: RKey("derived"))
    }
}

/// Two unkeyed containers on the encoder itself.
private struct RootUnkeyedTwice: Encodable {
    func encode(to encoder: Encoder) throws {
        var a = encoder.unkeyedContainer()
        var b = encoder.unkeyedContainer()
        try a.encode(1)
        try b.encode(2)
    }
}

/// Two keyed containers on the encoder a `superEncoder(forKey:)` returned.
private struct SuperEncoderContainerTwice: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        let base = root.superEncoder(forKey: RKey("n"))
        var a = base.container(keyedBy: RKey.self)
        var b = base.container(keyedBy: RKey.self)
        try a.encode(1, forKey: RKey("x"))
        try b.encode(2, forKey: RKey("y"))
    }
}

/// A keyed container nested on a key, then nested again under that container's own key: the
/// second level merges too.
private struct KeyedNestedTwiceTwoLevels: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        var a = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        var a2 = a.nestedContainer(keyedBy: RKey.self, forKey: RKey("m"))
        var b = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        var b2 = b.nestedContainer(keyedBy: RKey.self, forKey: RKey("m"))
        try a2.encode(1, forKey: RKey("x"))
        try b2.encode(2, forKey: RKey("y"))
        try b.encode(3, forKey: RKey("z"))
    }
}

/// Not a merge in JSONEncoder: a `superEncoder(forKey:)` on a key a nested container wrote
/// replaces the nested map.
private struct NestedThenSuperEncoder: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        var a = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        try a.encode(1, forKey: RKey("x"))
        var b = root.superEncoder(forKey: RKey("n")).container(keyedBy: RKey.self)
        try b.encode(2, forKey: RKey("y"))
    }
}

/// Not a merge in JSONEncoder: a scalar on a key a nested container wrote replaces the map.
private struct NestedThenScalar: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RKey.self)
        var a = root.nestedContainer(keyedBy: RKey.self, forKey: RKey("n"))
        try a.encode(1, forKey: RKey("x"))
        try root.encode(5, forKey: RKey("n"))
    }
}

private func map(_ pairs: [(String, MessagePackValue)]) -> MessagePackValue {
    .map(Dictionary(uniqueKeysWithValues: pairs.map { (MessagePackValue.string($0.0), $0.1) }))
}

/// Each case: the value, the JSON Foundation writes, and the MessagePack value it stands for.
private let repeatedKeyCases: [(name: String, value: any Encodable & Sendable, json: String, expected: MessagePackValue)] = [
    ("keyed nestedContainer twice on one key (the issue's snippet)", KeyedNestedTwice(),
     #"{"n":{"x":1,"y":2}}"#, map([("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("keyed nestedContainer twice on one key, from two helpers in turn", KeyedNestedTwiceInTurn(),
     #"{"id":0,"n":{"x":1,"y":2}}"#, map([("id", .int(0)), ("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("nestedUnkeyedContainer twice on one key", UnkeyedNestedTwice(),
     #"{"n":[1,2,3]}"#, map([("n", .array([.int(1), .int(2), .int(3)]))])),
    ("container(keyedBy:) twice on one encoder (a subclass after super.encode(to:))", RepeatedDerived(),
     #"{"base":1,"derived":2}"#, map([("base", .int(1)), ("derived", .int(2))])),
    ("unkeyedContainer() twice on one encoder", RootUnkeyedTwice(),
     #"[1,2]"#, .array([.int(1), .int(2)])),
    ("container(keyedBy:) twice on a superEncoder(forKey:)", SuperEncoderContainerTwice(),
     #"{"n":{"x":1,"y":2}}"#, map([("n", map([("x", .int(1)), ("y", .int(2))]))])),
    ("keyed nestedContainer twice on one key, two levels deep", KeyedNestedTwiceTwoLevels(),
     #"{"n":{"m":{"x":1,"y":2},"z":3}}"#, map([("n", map([("m", map([("x", .int(1)), ("y", .int(2))])), ("z", .int(3))]))])),
    ("not a merge: superEncoder(forKey:) on a nested container's key replaces it", NestedThenSuperEncoder(),
     #"{"n":{"y":2}}"#, map([("n", map([("y", .int(2))]))])),
    ("not a merge: a scalar on a nested container's key replaces it", NestedThenScalar(),
     #"{"n":5}"#, map([("n", .int(5))])),
]

@Suite("MessagePack merges containers opened twice on one key or one encoder, as JSONEncoder does (#1046)")
struct MessagePackRepeatedKeyContainerTests {
    @Test("Each repeated container writes what JSONEncoder writes", arguments: repeatedKeyCases.indices)
    func repeatedContainersWriteWhatJSONWrites(_ index: Int) throws {
        let entry = repeatedKeyCases[index]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(entry.value), as: UTF8.self)
        #expect(json == entry.json, "\(entry.name): Foundation wrote \(json)")
        let value = try MessagePackValueEncoder().encode(entry.value)
        #expect(value == entry.expected, "\(entry.name): \(value)")
    }
}
