// Tests/SwiftStateTreeTests/AnyCodableUnsignedTests.swift
//
// #628: a recorded server event or resolver output whose payload carries an unsigned integer
// above `Int.max` made the saved record unreadable (`AnyCodable value cannot be decoded`), as
// `AnyCodable.init(from:)` had no `UInt64` case. Both record forms are read back here: the saved
// record (`CanonicalMessagePack`) and its JSON view.

import Foundation
import Testing
@testable import SwiftStateTree

enum AnyCodableRecordForm: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case saved
    case jsonView
    var testDescription: String { rawValue }

    func roundTrip<T: Codable>(_ value: T) throws -> T {
        switch self {
        case .saved:
            return try CanonicalMessagePack.decode(T.self, from: try CanonicalMessagePack.encode(value))
        case .jsonView:
            return try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
        }
    }
}

private let bigPayload: [String: AnyCodable] = [
    "max": AnyCodable(UInt64.max),
    "pow63": AnyCodable(UInt64(1) << 63),
    "min": AnyCodable(Int64.min),
    "small": AnyCodable(7),
    "plainUnsigned": AnyCodable(UInt64(5)),
]

/// The values a payload read back must hold, with their types: a value `Int` can hold stays an
/// `Int` (so existing records read as before), one above `Int.max` is a `UInt64`.
private func expectBigValues(_ any: AnyCodable, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let map = try #require(any.base as? [String: Any], sourceLocation: sourceLocation)
    #expect(map["max"] as? UInt64 == UInt64.max, "\(String(describing: map["max"]))", sourceLocation: sourceLocation)
    #expect(map["pow63"] as? UInt64 == UInt64(1) << 63, "\(String(describing: map["pow63"]))", sourceLocation: sourceLocation)
    #expect(map["min"] as? Int == Int.min, "\(String(describing: map["min"]))", sourceLocation: sourceLocation)
    #expect(map["small"] as? Int == 7, sourceLocation: sourceLocation)
    #expect(map["plainUnsigned"] as? Int == 5, "a value Int holds stays an Int", sourceLocation: sourceLocation)
}

@Suite("AnyCodable and an unsigned integer above Int.max (#628)", .timeLimit(.minutes(2)))
struct AnyCodableUnsignedTests {
    @Test("A recorded server event's payload reads back with UInt64.max and 2^63 intact; Int64.min stays an Int", arguments: AnyCodableRecordForm.allCases)
    func serverEventPayload(_ form: AnyCodableRecordForm) throws {
        let event = ReevaluationRecordedServerEvent(
            kind: "serverEvent", sequence: 1, tickId: 1, typeIdentifier: "Big",
            payload: AnyCodable(bigPayload), target: ReevaluationEventTargetRecord.from(.all)
        )
        let back = try form.roundTrip(event)
        try expectBigValues(back.payload)
    }

    @Test("A recorded resolver output's value reads back with UInt64.max and 2^63 intact", arguments: AnyCodableRecordForm.allCases)
    func resolverOutputValue(_ form: AnyCodableRecordForm) throws {
        let output = ReevaluationRecordedResolverOutput(typeIdentifier: "BigOutput", value: AnyCodable(bigPayload))
        let back = try form.roundTrip(output)
        try expectBigValues(back.value)
    }

    @Test("A bare unsigned value above Int.max, and one inside an array, read back as UInt64", arguments: AnyCodableRecordForm.allCases)
    func bareAndNested(_ form: AnyCodableRecordForm) throws {
        let bare = try form.roundTrip(AnyCodable(UInt64.max))
        #expect(bare.base as? UInt64 == UInt64.max)
        let array = try form.roundTrip(AnyCodable([AnyCodable(UInt64(1) << 63), AnyCodable(1)]))
        let items = try #require(array.base as? [Any])
        #expect(items.first as? UInt64 == UInt64(1) << 63)
        #expect(items.last as? Int == 1)
    }

    @Test("A value that was a Double stays a Double: 1e30 and 1.5 don't turn into integers", arguments: AnyCodableRecordForm.allCases)
    func doublesStayDoubles(_ form: AnyCodableRecordForm) throws {
        let back = try form.roundTrip(AnyCodable([AnyCodable(1e30), AnyCodable(1.5)]))
        let items = try #require(back.base as? [Any])
        #expect(items.first as? Double == 1e30, "\(String(describing: items.first))")
        #expect(items.last as? Double == 1.5, "\(String(describing: items.last))")
    }
}
