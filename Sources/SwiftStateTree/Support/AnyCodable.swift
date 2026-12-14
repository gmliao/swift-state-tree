import Foundation

/// Lightweight type-erased `Codable` wrapper used by the Land DSL runtime.
public struct AnyCodable: Codable, @unchecked Sendable {
    public let base: Any

    public init<T>(_ value: T?) {
        if let value {
            self.base = value
        } else {
            self.base = ()
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.base = ()
        } else if let bool = try? container.decode(Bool.self) {
            self.base = bool
        } else if let int = try? container.decode(Int.self) {
            self.base = int
        } else if let unsigned = try? container.decode(UInt64.self) {
            // Only a value above `Int.max` gets here (an `Int` took the rest above), so no value
            // that read before changes type. Without this case a saved record holding one failed to
            // read, and the JSON view read it as the nearest `Double` (#628).
            self.base = unsigned
        } else if let double = try? container.decode(Double.self) {
            self.base = double
        } else if let string = try? container.decode(String.self) {
            self.base = string
        } else if let array = try? container.decode([AnyCodable].self) {
            self.base = array.map(\.base)
        } else if let dictionary = try? container.decode([String: AnyCodable].self) {
            self.base = dictionary.mapValues(\.base)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "AnyCodable value cannot be decoded"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        // A JSONSerialization NSNumber holding 0 or 1 would match `as Bool` below (#171)
        if let number = JSONSerializationNumber(base) {
            switch number {
            case .bool(let value): try container.encode(value)
            case .int(let value): try container.encode(value)
            case .unsigned(let value): try container.encode(value)
            case .double(let value): try container.encode(value)
            }
            return
        }
        switch base {
        case is Void:
            try container.encodeNil()
        case let value as Bool:
            try container.encode(value)
        case let value as Int:
            try container.encode(value)
        case let value as Double:
            try container.encode(value)
        case let value as String:
            try container.encode(value)
        case let value as [Any]:
            let wrapped = value.map { AnyCodable($0) }
            try container.encode(wrapped)
        case let value as [String: Any]:
            // Under the canonical encoder, a bridged dictionary whose keys the cast merged is
            // refused, as the direct path refuses it (#805). Other encoders keep the cast's map.
            if encoder.userInfo[.canonicalMessagePack] != nil, let merged = AnyCodable.keyMergedByBridging(base, into: value) {
                throw CanonicalMessagePackError.duplicateKey(merged)
            }
            let wrapped = value.mapValues { AnyCodable($0) }
            try container.encode(wrapped)
        case let value as any Encodable:
            // Through the container, not `value.encode(to:)`: the encoder sees the value's type
            // (a `Date` gets its date strategy; the canonical encoder rejects a `Set` and writes
            // its own date form).
            try container.encode(value)
        default:
            let context = EncodingError.Context(
                codingPath: container.codingPath,
                debugDescription: "AnyCodable value cannot be encoded"
            )
            throw EncodingError.invalidValue(base, context)
        }
    }
}

extension AnyCodable {
    /// A key that the cast of `base` to `bridged` (`[String: Any]`) merged with another (#805), or
    /// nil. An `NSDictionary` (from `JSONSerialization`, say) compares its `NSString` keys
    /// literally, so it can hold an NFC and an NFD spelling as two entries; the bridging cast to a
    /// Swift dictionary, whose keys compare by `String ==`, keeps one of them. A Swift dictionary
    /// costs one cast and one type check.
    ///
    /// The cast that made `bridged` also looks through `Optional` levels: an `NSDictionary?` in
    /// an outer map (`["x": opt as Any]`) reaches here as `base` still boxed in its `Optional`.
    /// So the type check reads the unwrapped value, not `base` itself (the class of #479: a
    /// `type(of:)` guard behind an `as?` cast that unwraps).
    ///
    /// Known limits, outside this check:
    /// - On Darwin, `AnyHashable(ns)` of such an `NSDictionary` traps in the caller's code:
    ///   `NSDictionary`'s `AnyHashable` form is `self as! [AnyHashable: AnyHashable]`, whose bridge
    ///   traps on the duplicate key. `AnyCodable` never receives that value, so no check here can
    ///   refuse it (#927).
    /// - swift-corelibs-foundation's `NSDictionary` doesn't reliably hold two such spellings: it
    ///   may merge them on insert, keep both or trap. Its bridge of an outer `NSDictionary` or
    ///   `NSArray` also converts the children eagerly, so a nested dictionary reaches this check
    ///   already merged. The check is tested on Darwin only.
    static func keyMergedByBridging(_ base: Any, into bridged: [String: Any]) -> String? {
        var base = base
        while let optional = base as? any NestingOptionalPayload, let payload = optional.nestingPayload { base = payload }
        guard type(of: base) is NSDictionary.Type, let dictionary = base as? NSDictionary,
              dictionary.count != bridged.count
        else { return nil }
        let keys = dictionary.allKeys.compactMap { ($0 as? String).map(CanonicalKey.init) }
        return CanonicalKey.firstEquivalentDuplicate(in: keys)
    }
}

extension CodingUserInfoKey {
    /// Set by the canonical MessagePack encoders (`CanonicalMessagePack.encoderUserInfo`).
    static let canonicalMessagePack = CodingUserInfoKey(rawValue: "SwiftStateTree.canonicalMessagePack")!
}
