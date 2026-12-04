// Tests/SwiftStateTreeTransportTests/MessagePackNestedContainerTests.swift
//
// #1044: MessagePackValueEncoder's nested containers and superEncoders wrote back to their
// parent through a weak reference, so a write after the parent container was released was
// dropped without an error. Every case in `cases` but the control writes through a container
// whose parent is gone (a reassigned variable, or a helper that returns the child), and checks the
// value Foundation's JSONEncoder writes for the same encode.
//
// Follow-ups (#1045's review): an unkeyed child keeps the index it was opened at when a sibling is
// appended behind it; superEncoder()/superDecoder() round trip, keyed and unkeyed; and the event
// payload is decoded from its place in the frame.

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

/// Unkeyed: a child slot opened, a plain sibling appended after it, and only then the child's
/// write. Each child writes back to the index captured when it was opened, not the last one.
private struct UnkeyedChildWritesAfterSibling: Encodable {
    func encode(to encoder: Encoder) throws {
        var root = encoder.unkeyedContainer()
        var keyed = root.nestedContainer(keyedBy: NestKey.self)
        try root.encode(10)
        var list = root.nestedUnkeyedContainer()
        try root.encode(11)
        let base = root.superEncoder()
        try root.encode(12)
        try keyed.encode(1, forKey: NestKey("v"))
        try list.encode(2)
        var single = base.singleValueContainer()
        try single.encode(3)
    }
}

/// A base type written through `superEncoder()`, as a subclass writes its superclass.
private struct SuperBase: Codable, Equatable {
    var id: Int
    var tag: String
}

/// Keyed `superEncoder()`/`superDecoder()` with a `CodingKeys` enum that has no "super" case.
private struct KeyedSuperRoundTrip: Codable, Equatable {
    enum CodingKeys: String, CodingKey { case hp }
    var hp: Int
    var base: SuperBase
    init(hp: Int, base: SuperBase) { (self.hp, self.base) = (hp, base) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hp, forKey: .hp)
        try base.encode(to: container.superEncoder())
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hp = try container.decode(Int.self, forKey: .hp)
        base = try SuperBase(from: container.superDecoder())
    }
}

/// Keyed `superEncoder()`/`superDecoder()` with a `CodingKeys` enum that has a "super" case, and
/// `superEncoder(forKey:)`/`superDecoder(forKey:)` beside it.
private struct KeyedSuperKeyRoundTrip: Codable, Equatable {
    enum CodingKeys: String, CodingKey { case hp, `super`, extra }
    var hp: Int
    var base: SuperBase
    var extra: SuperBase
    init(hp: Int, base: SuperBase, extra: SuperBase) { (self.hp, self.base, self.extra) = (hp, base, extra) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hp, forKey: .hp)
        try base.encode(to: container.superEncoder())
        try extra.encode(to: container.superEncoder(forKey: .extra))
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hp = try container.decode(Int.self, forKey: .hp)
        base = try SuperBase(from: container.superDecoder())
        extra = try SuperBase(from: container.superDecoder(forKey: .extra))
    }
}

/// Unkeyed `superEncoder()`/`superDecoder()` between two plain elements.
private struct UnkeyedSuperRoundTrip: Codable, Equatable {
    var first: Int
    var base: SuperBase
    var last: Int
    init(first: Int, base: SuperBase, last: Int) { (self.first, self.base, self.last) = (first, base, last) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(first)
        try base.encode(to: container.superEncoder())
        try container.encode(last)
    }
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        first = try container.decode(Int.self)
        base = try SuperBase(from: container.superDecoder())
        last = try container.decode(Int.self)
    }
}

/// The three levels `KeyedNestedReassigned` writes, read back.
private struct ThreeLevels: Decodable, Equatable {
    struct Middle: Decodable, Equatable { var n: Inner }
    struct Inner: Decodable, Equatable { var v: Int }
    var n: Middle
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
        // A server event's frame: [opcode 103 (event), 1 (from the server), type, payload].
        let unpacked = try unpack(frame)
        guard case .array(let fields) = unpacked, fields.count == 4 else {
            Issue.record("not a four-field event frame: \(unpacked)")
            return
        }
        #expect(fields[0] == .int(103), "\(unpacked)")
        #expect(fields[1] == .int(1), "\(unpacked)")
        #expect(fields[2] == .string("NestedEvent"), "\(unpacked)")
        #expect(fields[3] == threeLevels, "the payload isn't the frame's fourth field: \(unpacked)")
        #expect(try MessagePackValueDecoder().decode(ThreeLevels.self, from: fields[3])
            == ThreeLevels(n: .init(n: .init(v: 1))))
    }

    @Test("An unkeyed child writes to its own index after a sibling is appended behind it")
    func unkeyedChildKeepsItsIndex() throws {
        let value = UnkeyedChildWritesAfterSibling()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(value), as: UTF8.self)
        #expect(json == #"[{"v":1},10,[2],11,3,12]"#, "Foundation wrote \(json)")
        let packed = try MessagePackValueEncoder().encode(value)
        #expect(packed == .array([map([("v", .int(1))]), .int(10), .array([.int(2)]), .int(11), .int(3), .int(12)]),
                "\(packed)")
    }

    @Test("superEncoder() and superDecoder() round trip through MessagePack: keyed with and without a super key, and unkeyed")
    func superEncoderRoundTrips() throws {
        let serializer = MessagePackSerializer()
        let keyed = KeyedSuperRoundTrip(hp: 3, base: SuperBase(id: 1, tag: "a"))
        #expect(try serializer.decode(KeyedSuperRoundTrip.self, from: serializer.encode(keyed)) == keyed)
        let withKey = KeyedSuperKeyRoundTrip(hp: 4, base: SuperBase(id: 2, tag: "b"), extra: SuperBase(id: 5, tag: "e"))
        #expect(try serializer.decode(KeyedSuperKeyRoundTrip.self, from: serializer.encode(withKey)) == withKey)
        let unkeyed = UnkeyedSuperRoundTrip(first: 1, base: SuperBase(id: 3, tag: "c"), last: 9)
        #expect(try serializer.decode(UnkeyedSuperRoundTrip.self, from: serializer.encode(unkeyed)) == unkeyed)
    }
}
