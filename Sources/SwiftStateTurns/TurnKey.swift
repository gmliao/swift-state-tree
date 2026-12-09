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
/// field (as the compiler's synthesis does, the same code at `-O`), writes the `PlainData`
/// checks, and checks that every stored value, and a raw value, is a `TurnKey` itself. Because
/// the macro declares the two members, a second `==` or `hash(into:)` for the type is a
/// redeclaration the compiler refuses, in an extension or through a typealias, and a file-scope
/// or protocol-default `==`, or `RawRepresentable`'s, never becomes the witness. One written in
/// the declaration is refused by the macro with its own message. Outside this module the lint
/// refuses a hand-written conformance.
///
/// Limit: a `hashValue` written in an extension compiles. The core's sets and dictionaries
/// don't read it (they hash through `hash(into:)`); only code that reads `.hashValue` directly
/// sees it.
///
/// Floating-point values aren't keys: `Double.nan != Double.nan`, so a key holding one wouldn't
/// equal itself.
public protocol TurnKey: PlainData, Hashable, Sendable {
    /// The macro's field checks: compiled, never called. Write it with `@TurnKey`, not by hand.
    static func _turnKeyCheck()
}

/// Generates `==` and `hash(into:)` and writes the `TurnKey` conformance (with `PlainData`'s
/// checks) and one check per stored property, associated value and raw value, which fails to
/// compile unless that value's type is a `TurnKey`. Refuses a hand-written `==`,
/// `hash(into:)` or `hashValue` among the members. A generic type gets `where T: TurnKey` for
/// each parameter a stored value names; its generated members compare fields under the
/// declaration's own constraints, as a synthesized conformance would.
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
