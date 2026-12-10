import Foundation
import SwiftStateTree

public struct MessagePackValueEncoder {
    /// The encode in progress's refusals (#1252): set by `encode(_:)`, shared by every container
    /// of that encode.
    fileprivate var refusals: MessagePackEncodeRefusals?

    public init() {}

    /// Encodes `value`. A container opened where a value of another shape was already written (a
    /// keyed container on an array, a scalar or nil, an unkeyed one on a map, either on what the
    /// encoder's other container or its single value wrote) is refused: JSONEncoder traps there,
    /// and replacing the value would drop what the caller wrote. A container method can't throw,
    /// so the refusal is recorded and thrown here, when the encode ends; the first one wins, as
    /// `CanonicalMessagePack`'s `deferredError` (#1252).
    public func encode<T: Encodable>(_ value: T) throws -> MessagePackValue {
        var encoder = self
        let refusals = MessagePackEncodeRefusals()
        encoder.refusals = refusals
        let result = try encoder.box(value)
        if let error = refusals.first { throw error }
        return result
    }

    /// Records a container opened on a value of another shape (`found`) at `codingPath`.
    fileprivate func refuse(_ opened: String, on found: MessagePackValue, at codingPath: [CodingKey]) {
        guard let refusals, refusals.first == nil else { return }
        let context = EncodingError.Context(
            codingPath: codingPath,
            debugDescription: "MessagePackValueEncoder: a \(opened) container was opened where a value of another shape was already written (\(found)); refused instead of replacing it (#1252)"
        )
        refusals.first = EncodingError.invalidValue(found, context)
    }

    fileprivate func box<T: Encodable>(_ value: T) throws -> MessagePackValue {
        if let value = value as? MessagePackValue {
            return value
        }
        if let value = value as? Bool {
            return .bool(value)
        }
        if let value = value as? Int {
            return .int(Int64(value))
        }
        if let value = value as? Int8 {
            return .int(Int64(value))
        }
        if let value = value as? Int16 {
            return .int(Int64(value))
        }
        if let value = value as? Int32 {
            return .int(Int64(value))
        }
        if let value = value as? Int64 {
            return .int(value)
        }
        if let value = value as? UInt {
            return .uint(UInt64(value))
        }
        if let value = value as? UInt8 {
            return .uint(UInt64(value))
        }
        if let value = value as? UInt16 {
            return .uint(UInt64(value))
        }
        if let value = value as? UInt32 {
            return .uint(UInt64(value))
        }
        if let value = value as? UInt64 {
            return .uint(value)
        }
        if let value = value as? Float {
            return .float(value)
        }
        if let value = value as? Double {
            return .double(value)
        }
        if let value = value as? String {
            return .string(value)
        }
        if let value = value as? Data {
            return .binary(value)
        }
        if let value = value as? Date {
            return .double(value.timeIntervalSinceReferenceDate)
        }
        if let value = value as? UUID {
            return .string(value.uuidString)
        }
        if let value = value as? URL {
            return .string(value.absoluteString)
        }
        if value is Decimal {
            // No wire form (#597): fail the encode rather than write a form a reader may not
            // read back.
            throw MessagePackDirectEncodingError.decimal
        }
        if let value = value as? AnyCodable {
            return try MessagePackDirectEncoder().encodeAnyCodable(value)
        }
        if let value = value as? SnapshotValue {
            return MessagePackDirectEncoder().encodeSnapshotValue(value)
        }

        var output: MessagePackValue?
        let capturingEncoder = MessagePackValueBoxEncoder(encoder: self, codingPath: []) {
            output = $0
        }
        try value.encode(to: capturingEncoder)
        if let output {
            return output
        }
        let context = EncodingError.Context(codingPath: [], debugDescription: "Failed to encode value")
        throw EncodingError.invalidValue(value, context)
    }
}

/// The first refusal of one encode (#1252).
private final class MessagePackEncodeRefusals {
    var first: EncodingError?
}

private final class MessagePackValueBoxEncoder: Encoder {
    let encoder: MessagePackValueEncoder
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]
    private let setValue: (MessagePackValue) -> Void
    /// The storage of this encoder's keyed and unkeyed container. A second `container(keyedBy:)`
    /// or `unkeyedContainer()` on the same encoder writes into it, as JSONEncoder's does (a
    /// subclass's `encode(to:)` after `super.encode(to: encoder)`), instead of replacing what the
    /// first one wrote (#1046).
    private var keyedStorage: MessagePackObjectStorage?
    private var unkeyedStorage: MessagePackArrayStorage?
    /// What this encoder's single-value container last wrote. A keyed container opened after it
    /// continues a map written there, as JSONEncoder's does (#1243); an unkeyed one an array.
    fileprivate var singleValue: MessagePackValue?

    init(encoder: MessagePackValueEncoder, codingPath: [CodingKey], setValue: @escaping (MessagePackValue) -> Void) {
        self.encoder = encoder
        self.codingPath = codingPath
        self.setValue = setValue
    }

    func container<Key>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let storage: MessagePackObjectStorage
        if let keyedStorage {
            storage = keyedStorage
        } else {
            storage = MessagePackObjectStorage()
            if case .map(let written)? = singleValue {
                storage.map = written
            } else if let written = singleValue {
                encoder.refuse("keyed", on: written, at: codingPath)
            } else if let unkeyedStorage {
                encoder.refuse("keyed", on: .array(unkeyedStorage.values), at: codingPath)
            }
            keyedStorage = storage
        }
        let container = MessagePackKeyedEncodingContainer<Key>(
            encoder: encoder,
            codingPath: codingPath,
            storage: storage,
            setValue: setValue
        )
        return KeyedEncodingContainer(container)
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        let storage: MessagePackArrayStorage
        if let unkeyedStorage {
            storage = unkeyedStorage
        } else {
            storage = MessagePackArrayStorage()
            if case .array(let written)? = singleValue {
                storage.values = written
            } else if let written = singleValue {
                encoder.refuse("unkeyed", on: written, at: codingPath)
            } else if let keyedStorage {
                encoder.refuse("unkeyed", on: .map(keyedStorage.map), at: codingPath)
            }
            unkeyedStorage = storage
        }
        return MessagePackUnkeyedEncodingContainer(
            encoder: encoder,
            codingPath: codingPath,
            storage: storage,
            setValue: setValue
        )
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        MessagePackSingleValueEncodingContainer(encoder: encoder, codingPath: codingPath, box: self, setValue: setValue)
    }
}

/// A container's storage. A nested container, an unkeyed container's element and a
/// `superEncoder` write back into their parent's storage through a closure that holds that
/// storage strongly, as Foundation's `JSONEncoder` hands each child a strong reference to its
/// parent's box (`JSONFuture.RefObject`/`RefArray`, `__JSONReferencingEncoder`). A parent
/// container may be released before its child writes (`container = container.nestedContainer(...)`
/// in a loop, or a helper that returns a nested container); a weak reference dropped those writes
/// without an error (#1044). No cycle forms: a storage holds only its children's storage
/// (`nested`, #1046), never a closure or a container, and only a child container's write-back
/// closure holds its parent's storage.
private final class MessagePackObjectStorage {
    var map: [MessagePackValue: MessagePackValue] = [:]
    /// The storage of the container nested on each key whose slot it still writes. A second
    /// nested container of the same kind on that key reuses it, so the two merge, as JSONEncoder
    /// reuses the object or array already at the key (#1046). A scalar, an encoded value or a
    /// `superEncoder` written on the key replaces the slot and drops the entry, as JSONEncoder's
    /// later write replaces a nested object. A child whose storage is no longer the entry for
    /// its key (the slot was replaced after it was opened) is stale: its writes are dropped, as
    /// JSONEncoder's go to an object no longer in the tree (#1243).
    var nested: [String: MessagePackNestedStorage] = [:]
}

/// A container nested on a key: keyed or unkeyed.
private enum MessagePackNestedStorage {
    case object(MessagePackObjectStorage)
    case array(MessagePackArrayStorage)
}

/// The key a keyed container's `superEncoder()` writes under.
private struct MessagePackSuperKey: CodingKey {
    var stringValue: String { "super" }
    var intValue: Int? { nil }
    init() {}
    init?(stringValue: String) { guard stringValue == "super" else { return nil } }
    init?(intValue: Int) { nil }
}

private final class MessagePackArrayStorage {
    var values: [MessagePackValue] = []
}

private struct MessagePackKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: MessagePackValueEncoder
    var codingPath: [CodingKey]
    private let storage: MessagePackObjectStorage
    private let setValue: (MessagePackValue) -> Void

    init(
        encoder: MessagePackValueEncoder,
        codingPath: [CodingKey],
        storage: MessagePackObjectStorage,
        setValue: @escaping (MessagePackValue) -> Void
    ) {
        self.encoder = encoder
        self.codingPath = codingPath
        self.storage = storage
        self.setValue = setValue
        updateValue()
    }

    mutating func encodeNil(forKey key: Key) throws {
        write(.nil, forKey: key)
    }

    mutating func encode(_ value: Bool, forKey key: Key) throws {
        write(.bool(value), forKey: key)
    }

    mutating func encode(_ value: String, forKey key: Key) throws {
        write(.string(value), forKey: key)
    }

    mutating func encode(_ value: Double, forKey key: Key) throws {
        write(.double(value), forKey: key)
    }

    mutating func encode(_ value: Float, forKey key: Key) throws {
        write(.float(value), forKey: key)
    }

    mutating func encode(_ value: Int, forKey key: Key) throws {
        write(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int8, forKey key: Key) throws {
        write(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int16, forKey key: Key) throws {
        write(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int32, forKey key: Key) throws {
        write(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int64, forKey key: Key) throws {
        write(.int(value), forKey: key)
    }

    mutating func encode(_ value: UInt, forKey key: Key) throws {
        write(.uint(UInt64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt8, forKey key: Key) throws {
        write(.uint(UInt64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt16, forKey key: Key) throws {
        write(.uint(UInt64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt32, forKey key: Key) throws {
        write(.uint(UInt64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt64, forKey key: Key) throws {
        write(.uint(value), forKey: key)
    }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        write(try encoder.box(value), forKey: key)
    }

    mutating func nestedContainer<NestedKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let keyString = key.stringValue
        let nestedStorage: MessagePackObjectStorage
        if case .object(let existing)? = storage.nested[keyString] {
            nestedStorage = existing
        } else {
            nestedStorage = MessagePackObjectStorage()
            // A map already at the key (an encoded struct or dictionary, a finished
            // superEncoder) is continued, as JSONEncoder reuses the object there (#1243). Any
            // other value is refused (#1252): JSONEncoder traps, and the encode throws at its end.
            switch storage.map[.string(keyString)] {
            case .map(let existing)?: nestedStorage.map = existing
            case let other?: encoder.refuse("keyed", on: other, at: codingPath + [key])
            case nil:
                if case .array(let open)? = storage.nested[keyString] {
                    encoder.refuse("keyed", on: .array(open.values), at: codingPath + [key])
                }
            }
            storage.nested[keyString] = .object(nestedStorage)
        }
        let parentSetValue = setValue
        let updateParent: (MessagePackValue) -> Void = { [storage] value in
            // A stale child's write is dropped (#1243): the slot was replaced after it opened.
            guard case .object(let current)? = storage.nested[keyString], current === nestedStorage else { return }
            storage.map[.string(keyString)] = value
            parentSetValue(.map(storage.map))
        }
        let container = MessagePackKeyedEncodingContainer<NestedKey>(
            encoder: encoder,
            codingPath: codingPath + [key],
            storage: nestedStorage,
            setValue: updateParent
        )
        return KeyedEncodingContainer(container)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let keyString = key.stringValue
        let nestedStorage: MessagePackArrayStorage
        if case .array(let existing)? = storage.nested[keyString] {
            nestedStorage = existing
        } else {
            nestedStorage = MessagePackArrayStorage()
            // An array already at the key is continued (#1243; JSONEncoder traps even then). Any
            // other value is refused (#1252), as for a map.
            switch storage.map[.string(keyString)] {
            case .array(let existing)?: nestedStorage.values = existing
            case let other?: encoder.refuse("unkeyed", on: other, at: codingPath + [key])
            case nil:
                if case .object(let open)? = storage.nested[keyString] {
                    encoder.refuse("unkeyed", on: .map(open.map), at: codingPath + [key])
                }
            }
            storage.nested[keyString] = .array(nestedStorage)
        }
        let parentSetValue = setValue
        let updateParent: (MessagePackValue) -> Void = { [storage] value in
            // A stale child's write is dropped (#1243): the slot was replaced after it opened.
            guard case .array(let current)? = storage.nested[keyString], current === nestedStorage else { return }
            storage.map[.string(keyString)] = value
            parentSetValue(.map(storage.map))
        }
        return MessagePackUnkeyedEncodingContainer(
            encoder: encoder,
            codingPath: codingPath + [key],
            storage: nestedStorage,
            setValue: updateParent
        )
    }

    /// Under the key "super" whatever `Key` is, as Foundation's encoders do. A `Key` without a
    /// "super" case (a `CodingKeys` enum) used to get an encoder that dropped every write (#1044).
    mutating func superEncoder() -> Encoder {
        superEncoder(keyString: "super", codingKey: MessagePackSuperKey())
    }

    mutating func superEncoder(forKey key: Key) -> Encoder {
        superEncoder(keyString: key.stringValue, codingKey: key)
    }

    private func superEncoder(keyString: String, codingKey: any CodingKey) -> Encoder {
        let parentSetValue = setValue
        return MessagePackValueBoxEncoder(
            encoder: encoder,
            codingPath: codingPath + [codingKey],
            setValue: { [storage] value in
                storage.map[.string(keyString)] = value
                if !storage.nested.isEmpty {
                    storage.nested[keyString] = nil
                }
                parentSetValue(.map(storage.map))
            }
        )
    }

    /// Writes `value` at `key`, replacing a container nested there (#1046).
    private func write(_ value: MessagePackValue, forKey key: Key) {
        let keyString = key.stringValue
        storage.map[.string(keyString)] = value
        if !storage.nested.isEmpty {
            storage.nested[keyString] = nil
        }
        updateValue()
    }

    private func updateValue() {
        setValue(.map(storage.map))
    }
}

private struct MessagePackUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let encoder: MessagePackValueEncoder
    var codingPath: [CodingKey]
    private let storage: MessagePackArrayStorage
    private let setValue: (MessagePackValue) -> Void

    init(
        encoder: MessagePackValueEncoder,
        codingPath: [CodingKey],
        storage: MessagePackArrayStorage,
        setValue: @escaping (MessagePackValue) -> Void
    ) {
        self.encoder = encoder
        self.codingPath = codingPath
        self.storage = storage
        self.setValue = setValue
        updateValue()
    }

    var count: Int {
        storage.values.count
    }

    mutating func encodeNil() throws {
        storage.values.append(.nil)
        updateValue()
    }

    mutating func encode(_ value: Bool) throws {
        storage.values.append(.bool(value))
        updateValue()
    }

    mutating func encode(_ value: String) throws {
        storage.values.append(.string(value))
        updateValue()
    }

    mutating func encode(_ value: Double) throws {
        storage.values.append(.double(value))
        updateValue()
    }

    mutating func encode(_ value: Float) throws {
        storage.values.append(.float(value))
        updateValue()
    }

    mutating func encode(_ value: Int) throws {
        storage.values.append(.int(Int64(value)))
        updateValue()
    }

    mutating func encode(_ value: Int8) throws {
        storage.values.append(.int(Int64(value)))
        updateValue()
    }

    mutating func encode(_ value: Int16) throws {
        storage.values.append(.int(Int64(value)))
        updateValue()
    }

    mutating func encode(_ value: Int32) throws {
        storage.values.append(.int(Int64(value)))
        updateValue()
    }

    mutating func encode(_ value: Int64) throws {
        storage.values.append(.int(value))
        updateValue()
    }

    mutating func encode(_ value: UInt) throws {
        storage.values.append(.uint(UInt64(value)))
        updateValue()
    }

    mutating func encode(_ value: UInt8) throws {
        storage.values.append(.uint(UInt64(value)))
        updateValue()
    }

    mutating func encode(_ value: UInt16) throws {
        storage.values.append(.uint(UInt64(value)))
        updateValue()
    }

    mutating func encode(_ value: UInt32) throws {
        storage.values.append(.uint(UInt64(value)))
        updateValue()
    }

    mutating func encode(_ value: UInt64) throws {
        storage.values.append(.uint(value))
        updateValue()
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        storage.values.append(try encoder.box(value))
        updateValue()
    }

    mutating func nestedContainer<NestedKey>(keyedBy type: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let nestedStorage = MessagePackObjectStorage()
        let index = storage.values.count
        storage.values.append(.map([:]))
        updateValue()
        let parentSetValue = setValue
        let updateParent: (MessagePackValue) -> Void = { [storage] value in
            storage.values[index] = value
            parentSetValue(.array(storage.values))
        }
        let container = MessagePackKeyedEncodingContainer<NestedKey>(
            encoder: encoder,
            codingPath: codingPath,
            storage: nestedStorage,
            setValue: updateParent
        )
        return KeyedEncodingContainer(container)
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let nestedStorage = MessagePackArrayStorage()
        let index = storage.values.count
        storage.values.append(.array([]))
        updateValue()
        let parentSetValue = setValue
        let updateParent: (MessagePackValue) -> Void = { [storage] value in
            storage.values[index] = value
            parentSetValue(.array(storage.values))
        }
        return MessagePackUnkeyedEncodingContainer(
            encoder: encoder,
            codingPath: codingPath,
            storage: nestedStorage,
            setValue: updateParent
        )
    }

    mutating func superEncoder() -> Encoder {
        let index = storage.values.count
        storage.values.append(.nil)
        updateValue()
        let parentSetValue = setValue
        return MessagePackValueBoxEncoder(encoder: encoder, codingPath: codingPath) { [storage] value in
            storage.values[index] = value
            parentSetValue(.array(storage.values))
        }
    }

    private func updateValue() {
        setValue(.array(storage.values))
    }
}

private struct MessagePackSingleValueEncodingContainer: SingleValueEncodingContainer {
    let encoder: MessagePackValueEncoder
    var codingPath: [CodingKey]
    /// The encoder this container belongs to: it keeps what was written, so a keyed or unkeyed
    /// container opened on it afterwards continues it (#1243).
    private let box: MessagePackValueBoxEncoder
    private let setValue: (MessagePackValue) -> Void

    init(
        encoder: MessagePackValueEncoder,
        codingPath: [CodingKey],
        box: MessagePackValueBoxEncoder,
        setValue: @escaping (MessagePackValue) -> Void
    ) {
        self.encoder = encoder
        self.codingPath = codingPath
        self.box = box
        self.setValue = setValue
    }

    private func write(_ value: MessagePackValue) {
        box.singleValue = value
        setValue(value)
    }

    mutating func encodeNil() throws {
        write(.nil)
    }

    mutating func encode(_ value: Bool) throws {
        write(.bool(value))
    }

    mutating func encode(_ value: String) throws {
        write(.string(value))
    }

    mutating func encode(_ value: Double) throws {
        write(.double(value))
    }

    mutating func encode(_ value: Float) throws {
        write(.float(value))
    }

    mutating func encode(_ value: Int) throws {
        write(.int(Int64(value)))
    }

    mutating func encode(_ value: Int8) throws {
        write(.int(Int64(value)))
    }

    mutating func encode(_ value: Int16) throws {
        write(.int(Int64(value)))
    }

    mutating func encode(_ value: Int32) throws {
        write(.int(Int64(value)))
    }

    mutating func encode(_ value: Int64) throws {
        write(.int(value))
    }

    mutating func encode(_ value: UInt) throws {
        write(.uint(UInt64(value)))
    }

    mutating func encode(_ value: UInt8) throws {
        write(.uint(UInt64(value)))
    }

    mutating func encode(_ value: UInt16) throws {
        write(.uint(UInt64(value)))
    }

    mutating func encode(_ value: UInt32) throws {
        write(.uint(UInt64(value)))
    }

    mutating func encode(_ value: UInt64) throws {
        write(.uint(value))
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        write(try encoder.box(value))
    }
}
