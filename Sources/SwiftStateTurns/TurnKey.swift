// "A turn key's equality and hashing are structural", generated and checked at compile time
// (#1169, D47).

import Foundation

/// A machine's `Key`, `BarrierKey` or `FollowUpSlot`: plain data whose `==` and `hash` are
/// structural at every depth.
///
/// The core runs a key's value operations inside its own bookkeeping, a flow's part 3 after the
/// final check included (`turn.queue(…, behind:)`, `turn.start`, timers, requests, barrier
/// counts). Structural operations always agree with each other, so a commit can't be
/// half-applied by a key whose `==` and `hash` disagree. Key equality is the runtime's, not the
/// user's: normalize a value at the door (lower-case a name, drop a field) instead of
/// customizing equality.
///
/// Conform with `@TurnKey`, which generates `static func ==` and `func hash(into:)` field by
/// field (as the compiler's synthesis does, the same code at `-O`), each field through
/// `TurnKeyCheck.equal` and `.hash` so only the field type's witnesses run, writes the
/// `PlainData` checks, and checks that every stored value is a `TurnKey` itself. Because the
/// macro declares the two members, a second `==` or `hash(into:)` for the type in an
/// unconstrained extension, or through a typealias, is a redeclaration the compiler refuses;
/// one in a constrained extension compiles but is never the witness (every key states
/// `Hashable` on its declaration, so neither a generic key nor one nested in a generic type
/// takes its conformance from an extension) and is never called by a key that holds this one. A
/// file-scope or protocol-default `==`, or `RawRepresentable`'s, never becomes the witness. One
/// written in the declaration is refused by the macro with its own message. Outside this module
/// the lint refuses a hand-written conformance.
///
/// Limits, each a member written on purpose: a `hashValue` in an extension, seen only by code
/// that reads `.hashValue` directly; and `_rawHashValue(seed:)` in an extension or a method marked
/// `@_implements(Hashable, hash(into:))`, both underscored, which the core's sets and dictionaries
/// do call; and an extension of `TurnKeyCheck` (documented not for direct use) with a more
/// specific `equal` or `hash`, which the generated calls would pick (the lint refuses it in this
/// repository, a dependent package has no lint). Two shapes compile with warnings from the
/// generated members, so not at all for a client that builds with warnings as errors: a
/// deprecated stored property, and an enum whose every case is inside an inactive `#if`.
///
/// Floating-point values aren't keys: `Double.nan != Double.nan`, so a key holding one wouldn't
/// equal itself.
public protocol TurnKey: PlainData, Hashable, Sendable {
    /// The macro's field checks: compiled, never called. Write it with `@TurnKey`, not by hand.
    static func _turnKeyCheck()
}

/// Generates `==` and `hash(into:)` and writes the `TurnKey` conformance (with `PlainData`'s
/// checks) and one check per stored property and associated value, which fails to
/// compile unless that value's type is a `TurnKey`. Refuses a hand-written `==`,
/// `hash(into:)`, `hashValue` or `_rawHashValue` among the members, a `lazy` property, and a
/// declaration that doesn't state `Hashable` itself. A generic type gets `where T: TurnKey` for each
/// parameter a stored value names; its generated members compare fields under the declaration's
/// own constraints, as a synthesized conformance would.
@attached(member, names: named(==), named(hash(into:)))
@attached(extension, conformances: PlainData, TurnKey, names: named(_plainDataCheck), named(_turnKeyCheck))
public macro TurnKey() = #externalMacro(module: "SwiftStateTurnsMacros", type: "TurnKeyMacro")

/// What `@TurnKey`'s checks call. Not for direct use.
public enum TurnKeyCheck {
    /// Compiles only when the value's type is a `TurnKey`.
    @inlinable @inline(__always)
    public static func field<T: TurnKey>(_: T) {}

    /// Chosen only when the constrained overload doesn't apply: the error for a stored value
    /// whose type isn't a `TurnKey`.
    @available(*, unavailable, message: "a turn key's stored value must be a TurnKey: add @TurnKey to its struct or enum (a type with a hand-written == or hash can't be one); Double and Float aren't keys")
    public static func field<T>(_: T) {}

    /// The generated `==`'s comparison of one field: a generic function, so it reaches only the
    /// field type's `Equatable` witness, never a more specific `==` in scope at the key (a
    /// constrained extension's, a file-scope one on `Key?`) (#1180).
    @inlinable @inline(__always)
    public static func equal<T: Equatable>(_ lhs: T, _ rhs: T) -> Bool { lhs == rhs }

    /// The generated `hash(into:)`'s hashing of one field, through the field type's witness, never
    /// a `Hasher.combine` overload in scope at the key (#1180).
    @inlinable @inline(__always)
    public static func hash<T: Hashable>(_ value: T, into hasher: inout Hasher) { hasher.combine(value) }
}

// The standard key types. Their `==` and `hash` are the standard library's, which agree.

extension Bool: TurnKey { public static func _turnKeyCheck() {} }
extension Int: TurnKey { public static func _turnKeyCheck() {} }
extension Int8: TurnKey { public static func _turnKeyCheck() {} }
extension Int16: TurnKey { public static func _turnKeyCheck() {} }
extension Int32: TurnKey { public static func _turnKeyCheck() {} }
extension Int64: TurnKey { public static func _turnKeyCheck() {} }
extension UInt: TurnKey { public static func _turnKeyCheck() {} }
extension UInt8: TurnKey { public static func _turnKeyCheck() {} }
extension UInt16: TurnKey { public static func _turnKeyCheck() {} }
extension UInt32: TurnKey { public static func _turnKeyCheck() {} }
extension UInt64: TurnKey { public static func _turnKeyCheck() {} }
extension String: TurnKey { public static func _turnKeyCheck() {} }
extension Character: TurnKey { public static func _turnKeyCheck() {} }
extension Never: TurnKey { public static func _turnKeyCheck() {} }
extension Optional: TurnKey where Wrapped: TurnKey { public static func _turnKeyCheck() {} }
extension Array: TurnKey where Element: TurnKey { public static func _turnKeyCheck() {} }
extension ContiguousArray: TurnKey where Element: TurnKey { public static func _turnKeyCheck() {} }
extension Set: TurnKey where Element: TurnKey { public static func _turnKeyCheck() {} }
// Two keys as one, where a tuple would be stored: its `==` and `hash` are synthesized.
extension PlainPair: TurnKey where First: TurnKey, Second: TurnKey { public static func _turnKeyCheck() {} }

// The core's identities, synthesized.

extension InputID: TurnKey { public static func _turnKeyCheck() {} }
extension RequestID: TurnKey { public static func _turnKeyCheck() {} }
extension Generation: TurnKey { public static func _turnKeyCheck() {} }
