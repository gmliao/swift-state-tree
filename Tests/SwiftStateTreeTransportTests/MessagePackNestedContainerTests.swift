// Tests/SwiftStateTreeTransportTests/MessagePackNestedContainerTests.swift
//
// #1044: MessagePackValueEncoder's nested containers and superEncoders wrote back to their
// parent through a weak reference, so a write after the parent container was released was
// dropped without an error. Every case writes through a container whose parent is gone (a
// reassigned variable, or a helper that returns the child), and checks the value Foundation's
// JSONEncoder writes for the same encode.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeMessagePack
@testable import SwiftStateTreeTransport

private struct NestKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Control: three keyed levels, every parent kept in scope while its child writes.
private struct ScopedKeyed: Encodable {
    func encode(to encoder: Encoder) throws {
        var a = encoder.container(keyedBy: NestKey.self)
        var b = a.nestedContainer(keyedBy: NestKey.self, forKey: NestKey("n"))
        var c = b.nestedContainer(keyedBy: NestKey.self, forKey: NestKey("n"))
        try c.encode(1, forKey: NestKey("v"))
        _ = (a, b)
    }
}

/// Keyed `nestedContainer(keyedBy:forKey:)`: three levels by reassigning one variable.
private struct KeyedNestedReassigned: Encodable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: NestKey.self)
        for _ in 0..<2 {
            container = container.nestedContainer(keyedBy: NestKey.self, forKey: NestKey("n"))
        }
        try container.encode(1, forKey: NestKey("v"))
    }
}

/// Keyed `nestedUnkeyedContainer(forKey:)`, returned by a helper.
private struct KeyedNestedUnkeyedReturned: Encodable {
    func encode(to encoder: Encoder) throws {
        var list = Self.list(in: encoder)
        try list.encode(1)
        try list.encode(2)
    }
    private static func list(in encoder: Encoder) -> UnkeyedEncodingContainer {
        var root = encoder.container(keyedBy: NestKey.self)
        return root.nestedUnkeyedContainer(forKey: NestKey("xs"))
    }
}

/// Keyed `superEncoder(forKey:)`, returned by a helper.
private struct KeyedSuperForKeyReturned: Encodable {
    func encode(to encoder: Encoder) throws {
        var single = Self.base(in: encoder).singleValueContainer()
        try single.encode(7)
    }
    private static func base(in encoder: Encoder) -> Encoder {
        var root = encoder.container(keyedBy: NestKey.self)
        return root.superEncoder(forKey: NestKey("base"))
    }
}

/// Keyed `superEncoder()` on a `CodingKeys` enum without a "super" case, parent in scope.
private struct KeyedSuperWithoutSuperKey: Encodable {
    enum CodingKeys: String, CodingKey { case hp }
    func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: CodingKeys.self)
        try root.encode(3, forKey: .hp)
        var single = root.superEncoder().singleValueContainer()
        try single.encode(7)
    }
}

/// Unkeyed `nestedContainer(keyedBy:)`, returned by a helper.
private struct UnkeyedNestedKeyedReturned: Encodable {
    func encode(to encoder: Encoder) throws {
        var element = Self.element(in: encoder)
        try element.encode(1, forKey: NestKey("v"))
    }
    private static func element(in encoder: Encoder) -> KeyedEncodingContainer<NestKey> {
        var root = encoder.unkeyedContainer()
        return root.nestedContainer(keyedBy: NestKey.self)
    }
}

/// Unkeyed `nestedUnkeyedContainer()`, returned by a helper.
private struct UnkeyedNestedUnkeyedReturned: Encodable {
    func encode(to encoder: Encoder) throws {
        var list = Self.list(in: encoder)
        try list.encode(1)
        try list.encode(2)
    }
    private static func list(in encoder: Encoder) -> UnkeyedEncodingContainer {
        var root = encoder.unkeyedContainer()
        return root.nestedUnkeyedContainer()
    }
}

/// Unkeyed `superEncoder()`, returned by a helper.
private struct UnkeyedSuperReturned: Encodable {
    func encode(to encoder: Encoder) throws {
        var single = Self.element(in: encoder).singleValueContainer()
        try single.encode(7)
    }
    private static func element(in encoder: Encoder) -> Encoder {
        var root = encoder.unkeyedContainer()
        return root.superEncoder()
    }
}

private func map(_ pairs: [(String, MessagePackValue)]) -> MessagePackValue {
    .map(Dictionary(uniqueKeysWithValues: pairs.map { (MessagePackValue.string($0.0), $0.1) }))
}

private let threeLevels = map([("n", map([("n", map([("v", .int(1))]))]))])

/// Each case: the value, the JSON Foundation writes, and the MessagePack value it stands for.
private let cases: [(name: String, value: any Encodable & Sendable, json: String, expected: MessagePackValue)] = [
    ("control: keyed levels in scope", ScopedKeyed(), #"{"n":{"n":{"v":1}}}"#, threeLevels),
    ("keyed nestedContainer, reassigned", KeyedNestedReassigned(), #"{"n":{"n":{"v":1}}}"#, threeLevels),
    ("keyed nestedUnkeyedContainer, returned", KeyedNestedUnkeyedReturned(), #"{"xs":[1,2]}"#, map([("xs", .array([.int(1), .int(2)]))])),
    ("keyed superEncoder(forKey:), returned", KeyedSuperForKeyReturned(), #"{"base":7}"#, map([("base", .int(7))])),
    ("keyed superEncoder() without a super key", KeyedSuperWithoutSuperKey(), #"{"hp":3,"super":7}"#, map([("hp", .int(3)), ("super", .int(7))])),
    ("unkeyed nestedContainer, returned", UnkeyedNestedKeyedReturned(), #"[{"v":1}]"#, .array([map([("v", .int(1))])])),
    ("unkeyed nestedUnkeyedContainer, returned", UnkeyedNestedUnkeyedReturned(), #"[[1,2]]"#, .array([.array([.int(1), .int(2)])])),
    ("unkeyed superEncoder, returned", UnkeyedSuperReturned(), #"[7]"#, .array([.int(7)])),
]

/// Whether `value` holds `target` anywhere (frames here are a few levels deep).
private func contains(_ value: MessagePackValue, _ target: MessagePackValue) -> Bool {
    if value == target { return true }
    switch value {
    case .array(let items): return items.contains { contains($0, target) }
    case .map(let entries): return entries.values.contains { contains($0, target) }
    default: return false
    }
}

@Suite("MessagePack keeps what a nested container or superEncoder writes after its parent is released (#1044)")
struct MessagePackNestedContainerTests {
    @Test("Each container kind writes what JSONEncoder writes", arguments: cases.indices)
    func eachKindKeepsItsWrites(_ index: Int) throws {
        let entry = cases[index]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(entry.value), as: UTF8.self)
        #expect(json == entry.json, "\(entry.name): Foundation wrote \(json)")
        let value = try MessagePackValueEncoder().encode(entry.value)
        #expect(value == entry.expected, "\(entry.name): \(value)")
    }

    @Test("An event whose payload writes through a reassigned nested container round trips through the MessagePack message encoder")
    func eventRoundTrips() throws {
        let event = AnyServerEvent(type: "NestedEvent", payload: AnyCodable(KeyedNestedReassigned()), rawBody: nil)
        let frame = try MessagePackTransportMessageEncoder().encode(.event(event: .fromServer(event: event)))
        let unpacked = try unpack(frame)
        #expect(contains(unpacked, threeLevels), "\(unpacked)")
    }
}
