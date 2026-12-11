// Sources/SwiftStateTree/Sync/SyncTables.swift
//
// The typed sync diff (Notes/plans/2026-11-10-flat-storage-step2.md): the broadcast diff computed
// on the native state against typed last-sent values, instead of building a SnapshotValue tree of
// every dirty field and diffing it against the cached tree.

import Foundation
import Logging

/// How the typed diff handles a synced field (step 2 note, section 3).
public enum SyncTableFieldKind: String, Sendable, Equatable {
    /// A node held directly: its fields are diffed one by one.
    case node
    /// An optional node: diffed field by field while present on both sides.
    case optionalNode
    /// A dictionary of nodes keyed by `String`, `Int` or `PlayerID`: diffed row by row.
    case nodeMap
    /// An `Equatable` value holding no node: compared with `==`, and a changed value is diffed
    /// as today.
    case value
    /// Today's diff of the field's two snapshots, every time.
    case fallback
}

/// One synced field of `Node`, as the typed diff sees it. `@StateNodeBuilder` makes one per `@Sync`
/// field with `make(name:policy:read:convert:)`, and overload resolution on the field's static type
/// picks the kind. `read` is the field's view without a player (its policy's
/// `filteredValue(_:for: nil)`), and `convert` is the macro's own conversion of that value, so a
/// value converts exactly as `snapshot(for: nil)` converts it.
///
/// **Contracts** of a field type `T` the typed diff compares with `==`:
/// - `a == b` implies the two values convert to `sameValue` snapshots. Debug builds check it.
/// - Conversion is a function of the value alone: the diff converts the last-sent value again
///   instead of keeping its snapshot.
///
/// **Value semantics:** a synced value must not share mutable state with the live one. The typed
/// diff routes a class, and a collection or node reaching one, to the fallback, but it can't see a
/// class inside a struct, an enum or an existential; such a value mutated in place sends no patch.
public struct SyncTableField<Node>: @unchecked Sendable {
    public let name: String
    public let policy: PolicyType
    package let kind: SyncTableFieldKind
    /// Why the field takes the fallback, when it does.
    package let fallbackReason: String?
    /// A `.value` field registered with the standard conversion whose type is `SyncLeafWritable`:
    /// with `TYPED_LEAF_VALUES`, a changed value is converted without `make(from: Any)`.
    package var leafWritable = false
    /// The field's static type, walked by `syncTableHoldsReference`.
    fileprivate var valueType: Any.Type
    fileprivate let build: (SyncTableBuilder) -> SyncTableFieldParts<Node>
}

/// A field's differ inside a row, and its root slot when `Node` is the root.
fileprivate struct SyncTableFieldParts<Node> {
    let nested: SyncNodeFieldDiff<Node>
    let root: () -> SyncRootSlot<Node>
}

// MARK: - Registration (called by the macro)

/// What a registration's `convert` is.
public enum SyncTableConversion: Sendable, Equatable {
    /// The conversion `@StateNodeBuilder` emits for the field's declared type. Only the macro
    /// passes it: the typed diff may then convert a value of a known leaf type by its own typed
    /// form, which equals that conversion.
    case standard
    /// Any other `convert`. Hand registrations leave the default.
    case custom
}

extension SyncTableField {
    /// Any value: an `Equatable` one holding no node is a `.value`; anything else, the fallback.
    public static func make<V>(
        name: String,
        policy: PolicyType,
        conversion: SyncTableConversion = .custom,
        read: @escaping (Node) -> V?,
        convert: @escaping (V) throws -> SnapshotValue
    ) -> SyncTableField<Node> {
        let reason: String?
        let equal = syncTableEquality(of: V.self)
        if syncTableHoldsNode(V.self) {
            reason = "\(V.self) holds a state node outside the shapes the typed diff walks"
        } else if syncTableHoldsReference(V.self) {
            // A last-sent reference is the live object: converting it again would see the new value.
            reason = "\(V.self) is or holds a reference type"
        } else if equal == nil {
            reason = "\(V.self) is not Equatable"
        } else {
            reason = nil
        }
        // Only a standard conversion: a hand `convert` may write a leaf type differently.
        let leaf = reason == nil && conversion == .standard ? syncLeafAccess(of: V.self) : nil
        return SyncTableField(
            name: name,
            policy: policy,
            kind: reason == nil ? .value : .fallback,
            fallbackReason: reason,
            leafWritable: leaf != nil,
            valueType: V.self
        ) { builder in
            guard reason == nil, let equal else {
                return fallbackParts(name: name, read: read, convert: convert)
            }
            let differ = SyncEquatableDiffer(convert: convert, equal: equal, leaf: builder.typedLeafValues ? leaf : nil, logger: builder.logger)
            return parts(name: name, read: read, differ: differ)
        }
    }

    /// A node held directly. `conversion` is accepted, so the macro emits one form for every
    /// field, and unused: a node is diffed field by field.
    public static func make<N: StateNodeProtocol>(
        name: String,
        policy: PolicyType,
        conversion: SyncTableConversion = .custom,
        read: @escaping (Node) -> N?,
        convert: @escaping (N) throws -> SnapshotValue
    ) -> SyncTableField<Node> {
        let reason = syncTableNodeFallbackReason(N.self)
        return SyncTableField(name: name, policy: policy, kind: reason == nil ? .node : .fallback, fallbackReason: reason, valueType: N.self) { builder in
            guard reason == nil else { return fallbackParts(name: name, read: read, convert: convert) }
            return parts(name: name, read: read, differ: builder.nodeDiffer(N.self))
        }
    }

    /// An optional node (`conversion` unused, as for a node).
    public static func make<N: StateNodeProtocol>(
        name: String,
        policy: PolicyType,
        conversion: SyncTableConversion = .custom,
        read: @escaping (Node) -> N??,
        convert: @escaping (N?) throws -> SnapshotValue
    ) -> SyncTableField<Node> {
        let reason = syncTableNodeFallbackReason(N.self)
        return SyncTableField(name: name, policy: policy, kind: reason == nil ? .optionalNode : .fallback, fallbackReason: reason, valueType: N?.self) { builder in
            guard reason == nil else { return fallbackParts(name: name, read: read, convert: convert) }
            return parts(name: name, read: read, differ: SyncOptionalNodeDiffer(convert: convert, node: builder.nodeDiffer(N.self)))
        }
    }

    /// A dictionary of nodes (`conversion` unused, as for a node).
    public static func make<K: Hashable, N: StateNodeProtocol>(
        name: String,
        policy: PolicyType,
        conversion: SyncTableConversion = .custom,
        read: @escaping (Node) -> [K: N]?,
        convert: @escaping ([K: N]) throws -> SnapshotValue
    ) -> SyncTableField<Node> {
        let keyString = syncTableKeyString(K.self)
        let reason = keyString == nil
            ? "key type \(K.self) is not String, Int or PlayerID"
            : syncTableNodeFallbackReason(N.self)
        return SyncTableField(name: name, policy: policy, kind: reason == nil ? .nodeMap : .fallback, fallbackReason: reason, valueType: [K: N].self) { builder in
            guard reason == nil, let keyString else {
                return fallbackParts(name: name, read: read, convert: convert)
            }
            let differ = SyncNodeMapDiffer(convert: convert, keyString: keyString, node: builder.nodeDiffer(N.self))
            let nested = SyncNodeFieldDiff(name: name, read: read, differ: differ)
            return SyncTableFieldParts(nested: nested) {
                SyncNodeMapRootSlot(name: name, read: read, differ: differ)
            }
        }
    }

    private static func parts<V>(name: String, read: @escaping (Node) -> V?, differ: SyncValueDiffer<V>) -> SyncTableFieldParts<Node> {
        SyncTableFieldParts(nested: SyncNodeFieldDiff(name: name, read: read, differ: differ)) {
            SyncValueRootSlot(name: name, read: read, differ: differ)
        }
    }

    /// A fallback field: as a root field, last-sent is its snapshot, as today's cache. Inside a row
    /// its last-sent is the native value, converted again; a node type with a reference-typed
    /// field takes the fallback itself (`syncTableNodeFallbackReason`), so that holds values only.
    private static func fallbackParts<V>(name: String, read: @escaping (Node) -> V?, convert: @escaping (V) throws -> SnapshotValue) -> SyncTableFieldParts<Node> {
        SyncTableFieldParts(nested: SyncNodeFieldDiff(name: name, read: read, differ: SyncFallbackDiffer(convert: convert))) {
            SyncSnapshotRootSlot(name: name) { node in try read(node).map(convert) }
        }
    }
}

// MARK: - Shape checks

/// Why a node type takes the fallback wherever it is held, or nil when the typed diff walks it.
/// Computed once per type; a type met again while its own reason is computed (a recursive type)
/// counts as walked there.
private func syncTableNodeFallbackReason<N: StateNodeProtocol>(_ type: N.Type) -> String? {
    SyncTableNodeReasons.shared.reason(for: type)
}

private final class SyncTableNodeReasons: @unchecked Sendable {
    static let shared = SyncTableNodeReasons()
    private let lock = NSRecursiveLock()
    private var done: [ObjectIdentifier: String?] = [:]
    private var inProgress: Set<ObjectIdentifier> = []

    func reason<N: StateNodeProtocol>(for type: N.Type) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(type)
        if let known = done[key] { return known }
        if inProgress.contains(key) { return nil }
        inProgress.insert(key)
        defer { inProgress.remove(key) }
        let reason = Self.compute(type)
        done[key] = .some(reason)
        return reason
    }

    private static func compute<N: StateNodeProtocol>(_ type: N.Type) -> String? {
        guard let fields = N._syncTableFields() else {
            return "\(N.self) has no typed field description"
        }
        if N.self is AnyClass {
            // A last-sent row would be the live instance (a hand-written conformance: the macro
            // refuses classes).
            return "\(N.self) is a class"
        }
        if N.hasPlayerDependentSyncFields {
            // Its view without a player is refused (#179); the fallback converts it and so drops it as today.
            return "\(N.self) has player-dependent fields"
        }
        if declaredAtomicType(N.self) != nil {
            // Today's diff replaces an atomic value whole.
            return "\(N.self) is atomic"
        }
        if let field = fields.first(where: { $0.policy != .serverOnly && syncTableHoldsReference($0.valueType) }) {
            // Inside a row the field's last-sent is native, and a reference would be the live object.
            return "\(N.self).\(field.name) is or holds a reference type"
        }
        return nil
    }
}

/// A synced field the typed diff hands to the snapshot diff, and why.
package struct SyncTableFallbackField: Sendable, Equatable {
    /// `Type.field`: the type that declares the field.
    package let field: String
    package let reason: String
}

/// `syncTableFallbackFields(of:)` as `Type.field: reason` lines, for a land's own tests outside
/// this package: pinning the list makes a field that starts taking the fallback show up in review.
@_spi(Diagnostics) public func syncTableFallbackFieldDescriptions<State: StateNodeProtocol>(of type: State.Type) -> [String] {
    syncTableFallbackFields(of: type).map { "\($0.field): \($0.reason)" }
}

/// Every field that takes the fallback in a land of `State` on the typed tables, with its reason:
/// the broadcast root fields, and the synced fields of every node type the typed diff walks from
/// them. Each type is listed once, in the order it is reached, its fields by name. A type held
/// only by a fallback field isn't walked: the whole field is listed.
package func syncTableFallbackFields<State: StateNodeProtocol>(of _: State.Type) -> [SyncTableFallbackField] {
    guard let fields = State._syncTableFields() else {
        return [SyncTableFallbackField(field: "\(State.self)", reason: "\(State.self) has no typed field description")]
    }
    var found: [SyncTableFallbackField] = []
    var visited: Set<ObjectIdentifier> = [ObjectIdentifier(State.self)]
    syncTableCollectFallbacks(fields.filter { $0.policy == .broadcast }, visited: &visited, into: &found)
    return found
}

private func syncTableCollectFallbacks<Node>(
    _ fields: [SyncTableField<Node>], visited: inout Set<ObjectIdentifier>, into found: inout [SyncTableFallbackField]
) {
    for field in fields.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
        if let reason = field.fallbackReason {
            found.append(SyncTableFallbackField(field: "\(Node.self).\(field.name)", reason: reason))
            continue
        }
        // A walked field: a node, an optional node or a node map.
        var type = field.valueType
        if let optional = type as? any OptionalTypeProbe.Type { type = optional.wrappedType }
        if let value = SchemaHelper.dictionaryValueType(from: type) { type = value }
        guard let node = type as? any StateNodeProtocol.Type, visited.insert(ObjectIdentifier(type)).inserted else { continue }
        func walk<N: StateNodeProtocol>(_: N.Type) {
            guard let nested = N._syncTableFields() else { return }
            syncTableCollectFallbacks(nested.filter { $0.policy != .serverOnly }, visited: &visited, into: &found)
        }
        walk(node)
    }
}

/// Whether `type` is or holds a state node, unwrapped as `CanonicalPatchOrder` unwraps a shape.
package func syncTableHoldsNode(_ type: Any.Type) -> Bool {
    if declaredAtomicType(type) != nil { return false }
    if type is any StateNodeProtocol.Type { return true }
    if let optional = type as? any OptionalTypeProbe.Type { return syncTableHoldsNode(optional.wrappedType) }
    if let value = SchemaHelper.dictionaryValueType(from: type) { return syncTableHoldsNode(value) }
    if let element = SchemaHelper.arrayElementType(from: type) { return syncTableHoldsNode(element) }
    return false
}

/// Whether `type` is or holds a class: through optionals, dictionary values, arrays and sets, and
/// through the synced fields of every node type it reaches, at any depth. A depth-first walk with a visited
/// set, so a recursive type ends and the answer doesn't depend on any cached partial result.
/// A class wrapped in a struct, enum or existential isn't visible here: synced values must have
/// value semantics (the contract on `SyncTableField`).
private func syncTableHoldsReference(_ type: Any.Type) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    return syncTableHoldsReference(type, visited: &visited)
}

private func syncTableHoldsReference(_ type: Any.Type, visited: inout Set<ObjectIdentifier>) -> Bool {
    if type is AnyClass { return true }
    if let optional = type as? any OptionalTypeProbe.Type { return syncTableHoldsReference(optional.wrappedType, visited: &visited) }
    if let value = SchemaHelper.dictionaryValueType(from: type) { return syncTableHoldsReference(value, visited: &visited) }
    if let element = SchemaHelper.arrayElementType(from: type) { return syncTableHoldsReference(element, visited: &visited) }
    if let set = type as? any SyncTableSetProbe.Type { return syncTableHoldsReference(set.syncTableElementType, visited: &visited) }
    guard let node = type as? any StateNodeProtocol.Type, visited.insert(ObjectIdentifier(type)).inserted else { return false }
    return syncTableSyncedFieldTypes(node).contains { syncTableHoldsReference($0, visited: &visited) }
}

/// A `Set`'s element type, for `syncTableHoldsReference`.
private protocol SyncTableSetProbe {
    static var syncTableElementType: Any.Type { get }
}

extension Set: SyncTableSetProbe {
    fileprivate static var syncTableElementType: Any.Type { Element.self }
}

private func syncTableSyncedFieldTypes<N: StateNodeProtocol>(_: N.Type) -> [Any.Type] {
    N._syncTableFields()?.filter { $0.policy != .serverOnly }.map(\.valueType) ?? []
}

/// `==` on `V`, when `V` is `Equatable`.
// Block direct generic specialization of this factory, and its inlining into specialized
// callers, to work around the Swift 6.4.3 SILCombine crash on its `Int` clone (#1117). Remove
// after verification in #1127.
@_semantics("optimize.sil.specialize.generic.never")
@inline(never)
private func syncTableEquality<V>(of type: V.Type) -> ((V, V) -> Bool)? {
    guard let equatable = type as? any Equatable.Type else { return nil }
    func open<E: Equatable>(_: E.Type) -> (V, V) -> Bool {
        // `V` is `E`: the casts are the identity.
        { lhs, rhs in unsafeBitCast(lhs, to: E.self) == unsafeBitCast(rhs, to: E.self) }
    }
    return open(equatable)
}

/// A map key's path component, as the conversion writes it (`makeKeyString`: a `String` in NFC,
/// a `PlayerID` as stored), for the key types whose components are distinct for distinct keys.
private func syncTableKeyString<K>(_ type: K.Type) -> ((K) -> String)? {
    if K.self == String.self { return { SnapshotValue.wireKey(unsafeBitCast($0, to: String.self)) } }
    if K.self == Int.self { return { String(unsafeBitCast($0, to: Int.self)) } }
    if K.self == PlayerID.self { return { unsafeBitCast($0, to: PlayerID.self).rawValue } }
    return nil
}

/// Types whose `==` is known to agree with their snapshots, so the debug check skips them.
private func syncTableEqualityIsExact(_ type: Any.Type) -> Bool {
    type == Int.self || type == String.self || type == Bool.self || type == Double.self
        || type == Float.self || type == Int8.self || type == Int16.self || type == Int32.self
        || type == Int64.self || type == UInt.self || type == UInt8.self || type == UInt16.self
        || type == UInt32.self || type == UInt64.self || type == PlayerID.self
}

/// The check of the `==` contract (debug builds).
package enum SyncTableContract {
    /// Receives a violation; unbound, a violation is an assertion failure.
    @TaskLocal package static var violationHandler: (@Sendable (String) -> Void)?

    package static func report(_ message: String) {
        if let handler = violationHandler {
            handler(message)
        } else {
            assertionFailure(message)
        }
    }

    /// Receives a contract break found in any build, after the diff has corrected for it (the
    /// field went back to today's path); unbound, it is logged.
    @TaskLocal package static var releaseHandler: (@Sendable (String) -> Void)?

    private static let defaultLogger = Logger(label: "SyncTables")

    /// `logger` is the adapter's, passed down through the tables; tests without one log here.
    static func reportRelease(_ message: String, logger: Logger?) {
        if let handler = releaseHandler {
            handler(message)
        } else {
            (logger ?? defaultLogger).warning("\(message)")
        }
    }
}

// MARK: - Differs

/// Builds each node type's differ once, so a type reached twice (or recursively) shares one.
final class SyncTableBuilder {
    private var nodes: [ObjectIdentifier: AnyObject] = [:]
    private let order: CanonicalPatchOrder
    /// A walked node type has no table in the canonical order: the diff's patches are sorted.
    private(set) var hasUnorderedType = false
    /// `TYPED_LEAF_VALUES`: leaf fields convert a changed value by their typed form.
    let typedLeafValues: Bool
    /// Where a leaf field's release guard reports (the adapter's logger).
    let logger: Logger?

    init(order: CanonicalPatchOrder, typedLeafValues: Bool = false, logger: Logger? = nil) {
        self.order = order
        self.typedLeafValues = typedLeafValues
        self.logger = logger
    }

    func nodeDiffer<N: StateNodeProtocol>(_ type: N.Type) -> SyncNodeDiffer<N> {
        let key = ObjectIdentifier(type)
        if let existing = nodes[key] { return existing as! SyncNodeDiffer<N> }
        let table = order.table(of: type)
        if table == nil { hasUnorderedType = true }
        let differ = SyncNodeDiffer<N>(table: table ?? 0)
        nodes[key] = differ
        // Filled after it is stored, so a recursive type finds itself. In the canonical order's
        // field order (UTF-8 bytes of the path component), so the walk emits in that order.
        differ.fields = (N._syncTableFields() ?? [])
            .filter { $0.policy != .serverOnly }
            .map { $0.build(self).nested }
            .sorted { $0.component.utf8.lexicographicallyPrecedes($1.component.utf8) }
        return differ
    }
}

/// Tests: sort every typed diff's patches with `CanonicalPatchOrder.sorted` instead of relying on
/// the walk's order, to compare the two.
package enum SyncTableOrderForTesting {
    @TaskLocal package static var sorts = false
}

/// A patch with the canonical order's table of the row it addresses (`CanonicalPatchOrder`).
struct SyncTablePatch {
    let table: Int
    let patch: StatePatch
}

/// The patches of one diff, in the order the walk emits them. The walk visits root fields, a
/// row's fields and a map's changed rows in the canonical order's component order, and emits a
/// row's own set or delete before its fields, so the patches of each table come out in canonical
/// order; grouping them by table, in table order and without reordering inside a table
/// (`canonical(tableCount:)`), gives the frame's order without comparing or parsing a path.
struct SyncPatchList {
    var entries: [SyncTablePatch] = []
    /// A fallback field emitted: its patches' tables aren't known here, so the list is sorted
    /// by `CanonicalPatchOrder.sorted`, as today.
    var needsSort = false

    mutating func append(_ patch: StatePatch, table: Int) {
        entries.append(SyncTablePatch(table: table, patch: patch))
    }

    /// The patches grouped by table, tables in order, each table's patches in emit order.
    func canonical(tableCount: Int) -> [StatePatch] {
        guard entries.count > 1 else { return entries.map(\.patch) }
        var starts = [Int](repeating: 0, count: tableCount + 1)
        for entry in entries { starts[min(entry.table, tableCount - 1) + 1] += 1 }
        for table in 1...tableCount { starts[table] += starts[table - 1] }
        var result = [StatePatch?](repeating: nil, count: entries.count)
        for entry in entries {
            let table = min(entry.table, tableCount - 1)
            result[starts[table]] = entry.patch
            starts[table] += 1
        }
        return result.map { $0! }
    }
}

/// Diffs two values of `V` into today's patches. The base class is the fallback: it diffs the
/// two values' snapshots every time.
class SyncValueDiffer<V> {
    let convert: (V) throws -> SnapshotValue

    init(convert: @escaping (V) throws -> SnapshotValue) {
        self.convert = convert
    }

    /// The table of the row a patch at this value's own path addresses, when the value is a row
    /// (a node, present or not); nil for a value, which is a field of the row holding it.
    var ownTable: Int? { nil }

    /// Appends the patches from `old` to `new`; returns whether last-sent must take `new` (it
    /// has a patch). Otherwise last-sent keeps `old`, which compares
    /// as `new` does.
    ///
    /// `position` is the value's path, and its position in the encoder's path trie when there
    /// is one: patches then carry their split (`StatePatch.split`), and a lossless position's
    /// leaf patch holds no path string (`SyncDiffPosition.patch`).
    ///
    /// `table` is the table of the row that holds this value: its patches are that row's field
    /// patches, ordered by the components below the field.
    func diff(_ new: V, _ old: V, at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table: Int, into out: inout SyncPatchList) throws -> Bool {
        let path = position.path
        #if DEBUG
        // The snapshot diff's patches are built on this path and never pass through
        // `SyncDiffPosition.patch`'s oracle: check the rebuilt path against today's here.
        assert(
            path.utf8.elementsEqual(position.debugPath.utf8),
            "the rebuilt path \(path) isn't today's \(position.debugPath)"
        )
        #endif
        let cursor = position.cursor
        var patches = SyncEngine.diffSnapshotValues(from: try convert(old), to: try convert(new), basePath: path, layout: layout)
        if patches.count > 1 {
            // Inside one value the order is by the path below it, component by component.
            patches = syncTableSortedBelow(path, patches)
        }
        for patch in patches {
            let split = cursor?.split(of: patch.path, under: path)
            out.append(split == nil ? patch : StatePatch(path: patch.path, operation: patch.operation, split: split), table: table)
        }
        return !patches.isEmpty
    }
}

/// Where a diff is: a path, and its position in the encoder's path trie when there is one (#392).
///
/// While the trie walk is lossless (`PathHasher.Cursor.isLossless`) no path string is built:
/// a patch is made from the cursor's split alone, and its path is rebuilt only if a reader asks.
/// The position turns into a string where the walk can't rebuild the path byte for byte: a
/// literal with other bytes than its trie label (from then on, below it too), or a walk off
/// the trie (rebuilt once from the last lossless position, then concatenated as today). Without
/// a cursor (no hasher, the per-player diff) it is the string, built as today.
struct SyncDiffPosition {
    /// The path, once the position is a string; nil while the cursor alone is lossless.
    private let stored: String?
    let cursor: PathHasher.Cursor?
    #if DEBUG
    /// Today's path, by today's concatenation, independent of the cursor: the oracle every
    /// emit is checked against, byte for byte.
    private let oracle: String
    #endif

    /// A root field's position: `path` is its path as today builds it, `cursor` its trie
    /// position.
    init(path: String, cursor: PathHasher.Cursor?) {
        self.stored = cursor?.isLossless == true ? nil : path
        self.cursor = cursor
        #if DEBUG
        self.oracle = path
        #endif
    }

    private init(stored: String?, cursor: PathHasher.Cursor?, oracle: @autoclosure () -> String) {
        self.stored = stored
        self.cursor = cursor
        #if DEBUG
        self.oracle = oracle()
        #endif
    }

    /// The path. Built from the templates for a lossless position, on each call.
    var path: String {
        if let stored { return stored }
        // A position without a string has a lossless cursor.
        return cursor!.rebuiltPath
    }

    #if DEBUG
    /// Today's path, for DEBUG checks and messages beside the production readers.
    var debugPath: String { oracle }
    #endif

    /// The position below this one at `escaped`, a component as the path spells it. `component`
    /// is `"/" + escaped` when the caller keeps it, so a string position appends it at once.
    func descending(_ escaped: String, component: String? = nil) -> SyncDiffPosition {
        let next = cursor?.descending(escaped)
        #if DEBUG
        let oracle = self.oracle + "/" + escaped
        #else
        let oracle = ""
        #endif
        if stored == nil, let next, next.isLossless {
            return SyncDiffPosition(stored: nil, cursor: next, oracle: oracle)
        }
        let path = component.map { self.path + $0 } ?? self.path + "/" + escaped
        return SyncDiffPosition(stored: path, cursor: next, oracle: oracle)
    }

    /// This position, a row's own, as the row at `slot` (`PathHasher.Cursor.asRow`).
    func asRow(_ slot: Int32) -> SyncDiffPosition {
        SyncDiffPosition(stored: stored, cursor: cursor?.asRow(slot), oracle: debugOracle)
    }

    private var debugOracle: String {
        #if DEBUG
        return oracle
        #else
        return ""
        #endif
    }

    /// A patch here: the split alone while the position is lossless and the cursor has a split;
    /// otherwise the path string, with the split when the cursor has one. DEBUG builds check the
    /// patch's path against today's, byte for byte.
    func patch(_ operation: PatchOperation) -> StatePatch {
        let patch: StatePatch
        if stored == nil, let split = cursor?.split {
            patch = StatePatch(split: split, operation: operation)
        } else {
            patch = StatePatch(path: path, operation: operation, split: cursor?.split)
        }
        #if DEBUG
        assert(
            patch.debugRebuiltPath.utf8.elementsEqual(oracle.utf8),
            "the patch's path \(patch.debugRebuiltPath) isn't today's \(oracle)"
        )
        #endif
        return patch
    }
}

/// `patches`, all at `base` or below it, ordered by their components below `base` in UTF-8 byte
/// order, a prefix first: the canonical order's sub-key rule.
private func syncTableSortedBelow(_ base: String, _ patches: [StatePatch]) -> [StatePatch] {
    let skip = base.utf8.count
    let keys = patches.map { patch in
        patch.path.utf8.dropFirst(skip).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    }
    func precedes(_ lhs: Int, _ rhs: Int) -> Bool {
        let left = keys[lhs], right = keys[rhs]
        var index = 0
        while index < left.count, index < right.count {
            if !left[index].elementsEqual(right[index]) {
                return left[index].lexicographicallyPrecedes(right[index])
            }
            index += 1
        }
        return left.count != right.count ? left.count < right.count : lhs < rhs
    }
    var inOrder = true
    for index in patches.indices.dropFirst() where precedes(index, index - 1) {
        inOrder = false
        break
    }
    if inOrder { return patches }
    return patches.indices.sorted(by: precedes).map { patches[$0] }
}

/// A fallback field inside a row: today's diff of its two snapshots. Its patches may address rows
/// of other tables (a node type the typed diff doesn't walk), so the list is sorted as today.
final class SyncFallbackDiffer<V>: SyncValueDiffer<V> {
    override func diff(_ new: V, _ old: V, at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table: Int, into out: inout SyncPatchList) throws -> Bool {
        let wrote = try super.diff(new, old, at: position, layout: layout, table: table, into: &out)
        if wrote { out.needsSort = true }
        return wrote
    }
}

/// An `Equatable` value: `==` first, and today's diff of the two snapshots when they differ.
///
/// With a leaf access (`TYPED_LEAF_VALUES`, a standard registration of a `SyncLeafWritable`
/// type), a changed value skips that diff where it is one value at its path (a scalar, or an
/// atomic type where the layout node is atomic): today's diff of two such snapshots is nothing
/// when they are `sameValue` and one set of the new snapshot otherwise (#392, PR E).
final class SyncEquatableDiffer<V>: SyncValueDiffer<V> {
    let equal: (V, V) -> Bool
    let checksContract: Bool
    /// Dropped for good when the first decision finds it disagrees with `convert`.
    private(set) var leaf: SyncLeafAccess<V>?
    private var leafChecked = false
    private let logger: Logger?

    init(convert: @escaping (V) throws -> SnapshotValue, equal: @escaping (V, V) -> Bool, leaf: SyncLeafAccess<V>? = nil, logger: Logger? = nil) {
        self.equal = equal
        self.leaf = leaf
        self.logger = logger
        #if DEBUG
        self.checksContract = !syncTableEqualityIsExact(V.self)
        #else
        self.checksContract = false
        #endif
        super.init(convert: convert)
    }

    override func diff(_ new: V, _ old: V, at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table: Int, into out: inout SyncPatchList) throws -> Bool {
        if equal(new, old) {
            if checksContract, !SnapshotValue.sameValue(try convert(new), try convert(old)) {
                SyncTableContract.report("\(V.self) at \(position.path): == says equal, but the snapshots differ")
            }
            return false
        }
        // Without an atomic layout node today's diff recurses into an atomic type's components.
        guard let leaf, !leaf.needsAtomicLayout || layout?.isAtomic == true else {
            return try super.diff(new, old, at: position, layout: layout, table: table, into: &out)
        }
        if !leafChecked {
            // A standard registration is a promise this checks once per field, in every build:
            // a hand registration that passed `.standard` with its own `convert` goes back here.
            // A `convert` that throws isn't the standard one either: the field goes back for good,
            // and this diff is today's (which throws as it does today).
            let expected: SnapshotValue
            do {
                expected = try convert(new)
            } catch {
                SyncTableContract.reportRelease("\(V.self) at \(position.path): registered with the standard conversion, but its convert throws (\(error)); the field takes the snapshot diff", logger: logger)
                self.leaf = nil
                return try super.diff(new, old, at: position, layout: layout, table: table, into: &out)
            }
            leafChecked = true
            if !syncLeafIdentical(leaf.snapshot(new), expected) {
                SyncTableContract.reportRelease("\(V.self) at \(position.path): registered with the standard conversion, but its convert writes \(expected), not \(leaf.snapshot(new)); the field takes the snapshot diff", logger: logger)
                self.leaf = nil
                return try super.diff(new, old, at: position, layout: layout, table: table, into: &out)
            }
        }
        #if DEBUG
        var shadow = SyncPatchList()
        _ = try super.diff(new, old, at: position, layout: layout, table: table, into: &shadow)
        let start = out.entries.count
        defer { checkLeafShadow(shadow, against: out.entries[start...], path: position.debugPath) }
        #endif
        if leaf.same(new, old) { return false }
        out.append(position.patch(.set(leaf.snapshot(new))), table: table)
        return true
    }

    #if DEBUG
    /// Debug builds: every leaf decision equals today's diff of the two snapshots.
    private func checkLeafShadow(_ shadow: SyncPatchList, against written: ArraySlice<SyncTablePatch>, path: String) {
        let matches = shadow.entries.count == written.count && zip(shadow.entries, written).allSatisfy { expected, actual in
            expected.table == actual.table
                && expected.patch.debugRebuiltPath.utf8.elementsEqual(actual.patch.debugRebuiltPath.utf8)
                && expected.patch.split?.pathHash == actual.patch.split?.pathHash
                && expected.patch.split?.dynamicKeys == actual.patch.split?.dynamicKeys
                && expected.patch.split?.rowSlot == actual.patch.split?.rowSlot
                && syncLeafIdentical(expected.patch.operation, actual.patch.operation)
        }
        if !matches {
            SyncTableContract.report("\(V.self) at \(path): the leaf form wrote \(written.map(\.patch)), today's diff \(shadow.entries.map(\.patch))")
        }
    }
    #endif
}

/// Equal as encoded: a `Double` by its bits (`sameValue` holds 0.0 and -0.0 as one value, but
/// they encode differently), a string by its UTF-8 bytes (Swift's `==` holds canonically
/// equivalent strings, such as NFC and NFD, as one).
func syncLeafIdentical(_ lhs: SnapshotValue, _ rhs: SnapshotValue) -> Bool {
    switch (lhs, rhs) {
    case (.double(let a), .double(let b)):
        return a.bitPattern == b.bitPattern
    case (.string(let a), .string(let b)):
        return a.utf8.elementsEqual(b.utf8)
    case (.array(let a), .array(let b)):
        return a.count == b.count && zip(a, b).allSatisfy { syncLeafIdentical($0, $1) }
    case (.object(let a), .object(let b)):
        return a.count == b.count && a.allSatisfy { key, value in b[key].map { syncLeafIdentical(value, $0) } ?? false }
    default:
        return lhs == rhs
    }
}

private func syncLeafIdentical(_ lhs: PatchOperation, _ rhs: PatchOperation) -> Bool {
    switch (lhs, rhs) {
    case (.set(let a), .set(let b)):
        return syncLeafIdentical(a, b)
    default:
        return lhs == rhs
    }
}

/// One field of a row: reads it on both sides and diffs it.
struct SyncNodeFieldDiff<Node> {
    let name: String
    let component: String
    /// (new row, old row, row position, row layout, the row's table, out)
    let diff: (Node, Node, SyncDiffPosition, AtomicLayoutTable.Node?, Int, inout SyncPatchList) throws -> Bool

    init<V>(name: String, read: @escaping (Node) -> V?, differ: SyncValueDiffer<V>) {
        self.name = name
        self.component = "/" + SyncEngine.escapedPathComponent(name)
        let component = self.component
        let escaped = String(component.dropFirst())
        self.diff = { new, old, rowPosition, rowLayout, rowTable, out in
            // A field its policy hides from a view without a player is absent on both sides.
            guard let newValue = read(new), let oldValue = read(old) else { return false }
            return try differ.diff(
                newValue, oldValue,
                at: rowPosition.descending(escaped, component: component),
                layout: rowLayout?.child(name), table: rowTable, into: &out
            )
        }
    }
}

/// A node: diffed field by field. A row converts as a map element does (`broadcastView`).
final class SyncNodeDiffer<N: StateNodeProtocol>: SyncValueDiffer<N> {
    /// In the canonical order's field order (`SyncTableBuilder.nodeDiffer`).
    var fields: [SyncNodeFieldDiff<N>] = []
    /// The table of `N`'s rows in the canonical order.
    let table: Int

    init(table: Int) {
        self.table = table
        super.init(convert: { try SnapshotValue.broadcastView(of: $0) })
    }

    override var ownTable: Int? { table }

    override func diff(_ new: N, _ old: N, at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table _: Int, into out: inout SyncPatchList) throws -> Bool {
        var write = false
        for field in fields where try field.diff(new, old, position, layout, table, &out) {
            write = true
        }
        return write
    }
}

/// An optional node: field by field while present on both sides; otherwise today's diff of the
/// two snapshots (`null` for nil).
final class SyncOptionalNodeDiffer<N: StateNodeProtocol>: SyncValueDiffer<N?> {
    let node: SyncNodeDiffer<N>

    init(convert: @escaping (N?) throws -> SnapshotValue, node: SyncNodeDiffer<N>) {
        self.node = node
        super.init(convert: convert)
    }

    override var ownTable: Int? { node.table }

    override func diff(_ new: N?, _ old: N?, at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table: Int, into out: inout SyncPatchList) throws -> Bool {
        switch (new, old) {
        case (let new?, let old?):
            return try node.diff(new, old, at: position, layout: layout, table: table, into: &out)
        case (nil, nil):
            return false
        default:
            // The row appears or goes: a patch at the row's own path, in the row's table.
            return try super.diff(new, old, at: position, layout: layout, table: node.table, into: &out)
        }
    }
}

/// A dictionary of nodes, row by row: a new key is a set of the whole row, a gone key a delete,
/// and a key on both sides is diffed field by field.
final class SyncNodeMapDiffer<K: Hashable, N: StateNodeProtocol>: SyncValueDiffer<[K: N]> {
    let keyString: (K) -> String
    let node: SyncNodeDiffer<N>

    init(convert: @escaping ([K: N]) throws -> SnapshotValue, keyString: @escaping (K) -> String, node: SyncNodeDiffer<N>) {
        self.keyString = keyString
        self.node = node
        super.init(convert: convert)
    }

    override func diff(_ new: [K: N], _ old: [K: N], at position: SyncDiffPosition, layout: AtomicLayoutTable.Node?, table _: Int, into out: inout SyncPatchList) throws -> Bool {
        var changed: [(key: K, row: N)] = []
        var removed: [K] = []
        try diffRows(new, old, at: position, layout: layout, into: &out, changed: &changed, removed: &removed)
        return !changed.isEmpty || !removed.isEmpty
    }

    /// The diff, with the rows to write to the last-sent map: those created or with a patch, and
    /// those removed. A row whose fields all compare equal keeps its last-sent copy.
    ///
    /// A key's component is the same whichever spelling the live key has (an NFC and an NFD
    /// form are equal as `String`s, and both are written in NFC, #446).
    func diffRows(
        _ new: [K: N],
        _ old: [K: N],
        at position: SyncDiffPosition,
        layout: AtomicLayoutTable.Node?,
        into out: inout SyncPatchList,
        changed: inout [(key: K, row: N)],
        removed: inout [K]
    ) throws {
        // The rows are visited in dictionary order; each row that emits is a segment of `out`,
        // and the segments are put in the order of their path components afterwards. Only rows
        // with a patch are sorted.
        let first = out.entries.count
        var segments: [(component: String, start: Int, end: Int)] = []
        var matched = 0
        for (key, row) in new {
            let start = out.entries.count
            let escaped: String
            if let index = old.index(forKey: key) {
                matched += 1
                let oldRow = old[index].value
                let component = keyString(key)
                escaped = SyncEngine.escapedPathComponent(component)
                if try node.diff(row, oldRow, at: position.descending(escaped), layout: layout?.child(component), table: node.table, into: &out) {
                    changed.append((key, row))
                }
            } else {
                escaped = SyncEngine.escapedPathComponent(keyString(key))
                out.append(position.descending(escaped).patch(.set(try node.convert(row))), table: node.table)
                changed.append((key, row))
            }
            if out.entries.count > start { segments.append((escaped, start, out.entries.count)) }
        }
        if matched < old.count {
            for key in old.keys where new[key] == nil {
                let escaped = SyncEngine.escapedPathComponent(keyString(key))
                let start = out.entries.count
                out.append(position.descending(escaped).patch(.delete), table: node.table)
                segments.append((escaped, start, out.entries.count))
                removed.append(key)
            }
        }
        Self.order(&segments, from: first, in: &out)
    }

    /// Puts the rows' segments of `out` (from `first` on) in the order of their components.
    private static func order(_ segments: inout [(component: String, start: Int, end: Int)], from first: Int, in out: inout SyncPatchList) {
        guard segments.count > 1 else { return }
        var inOrder = true
        for index in segments.indices.dropFirst()
        where segments[index].component.utf8.lexicographicallyPrecedes(segments[index - 1].component.utf8) {
            inOrder = false
            break
        }
        guard !inOrder else { return }
        // By the UTF-8 bytes of the component, as the canonical order compares it ("10" before
        // "9").
        segments.sort { $0.component.utf8.lexicographicallyPrecedes($1.component.utf8) }
        let emitted = Array(out.entries[first...])
        out.entries.removeSubrange(first...)
        for segment in segments {
            out.entries.append(contentsOf: emitted[(segment.start - first) ..< (segment.end - first)])
        }
    }

    /// The diff of a root map against its slotted last-sent table (`SyncSlottedTable`), with the
    /// writes to it as `plan`. The patches and their order are `diffRows`'s; each patch at or
    /// below a row also carries the row's slot in its split (`PatchSplit.row`), when the
    /// diff has a path cursor.
    ///
    /// New rows take their slots here, without changing the table: the lowest slots free before
    /// this plan, in the order of the rows' path components, which is the order their sets are
    /// emitted in. A slot this plan frees is not among them (`SyncSlottedTable.plannedSlots`).
    func diffRows(
        _ new: [K: N],
        against table: SyncSlottedTable<K, N>,
        at position: SyncDiffPosition,
        layout: AtomicLayoutTable.Node?,
        into out: inout SyncPatchList,
        plan: inout SyncRowPlan<K, N>
    ) throws {
        let first = out.entries.count
        var segments: [(component: String, start: Int, end: Int)] = []
        var created: [(component: String, entry: Int, key: K, row: N)] = []
        var matched = 0
        for (key, row) in new {
            let start = out.entries.count
            let escaped: String
            if let slot = table.index[key], let oldRow = table.rows[Int(slot)] {
                matched += 1
                let component = keyString(key)
                escaped = SyncEngine.escapedPathComponent(component)
                if try node.diff(row, oldRow, at: position.descending(escaped).asRow(slot), layout: layout?.child(component), table: node.table, into: &out) {
                    plan.updates.append((slot, row))
                }
            } else {
                escaped = SyncEngine.escapedPathComponent(keyString(key))
                out.append(position.descending(escaped).patch(.set(try node.convert(row))), table: node.table)
                created.append((escaped, start, key, row))
            }
            if out.entries.count > start { segments.append((escaped, start, out.entries.count)) }
        }
        if matched < table.count {
            for index in table.keys.indices {
                guard let key = table.keys[index], new[key] == nil else { continue }
                let slot = Int32(index)
                let escaped = SyncEngine.escapedPathComponent(keyString(key))
                let start = out.entries.count
                out.append(position.descending(escaped).asRow(slot).patch(.delete), table: node.table)
                segments.append((escaped, start, out.entries.count))
                plan.deletes.append(slot)
            }
        }
        if !created.isEmpty {
            // Only the new keys are sorted. Their entries are still where the walk put them.
            if created.count > 1 {
                created.sort { $0.component.utf8.lexicographicallyPrecedes($1.component.utf8) }
            }
            let slots = table.plannedSlots(creating: created.count)
            plan.plannedCreates = created.count
            plan.creates.reserveCapacity(created.count)
            for (row, slot) in zip(created, slots) {
                plan.creates.append((slot, row.key, row.row))
                let patch = out.entries[row.entry].patch
                if let split = patch.split {
                    out.entries[row.entry] = SyncTablePatch(
                        table: node.table,
                        patch: patch.retagged(split.asRow(slot, generation: table.plannedGeneration(of: slot)))
                    )
                }
            }
        }
        Self.order(&segments, from: first, in: &out)
    }
}

// MARK: - Slotted last-sent table

/// The writes of one diff to a slotted table, applied by `SyncSlottedTable.commit`.
struct SyncRowPlan<K: Hashable, N> {
    /// Rows on both sides with a patch.
    var updates: [(slot: Int32, row: N)] = []
    /// New rows, with the slots the diff planned for them, in slot order.
    var creates: [(slot: Int32, key: K, row: N)] = []
    /// How many creates the slots were planned for (`SyncSlottedTable.plannedSlots(creating:)`):
    /// `creates.count`, or more once creates were dropped from the plan.
    var plannedCreates = 0
    /// The slots of the rows that are gone.
    var deletes: [Int32] = []

    var isEmpty: Bool { updates.isEmpty && creates.isEmpty && deletes.isEmpty }
}

/// The last-sent rows of a root node map, numbered with small integers (slots) that a later
/// step puts on the wire in place of the rows' keys (`Notes/plans/2026-11-10-row-addressing.md`,
/// sections 1, 2 and 14).
///
/// - A new row takes the lowest free slot; the new rows of one plan take theirs in the order of
///   their path components.
/// - A deleted row's slot is free from the next plan on, never for a row created by the plan
///   that deleted it: a frame lists its creates before its deletes.
/// - A slot's generation goes up each time the slot is taken again.
/// - A table seeded whole numbers its rows from 0 in the order of their path components.
///
/// The table keeps its high-water mark of slots: it is not compacted.
struct SyncSlottedTable<K: Hashable, N> {
    /// By slot; nil where the slot is free.
    private(set) var rows: ContiguousArray<N?> = []
    private(set) var keys: ContiguousArray<K?> = []
    /// How many times each slot was taken.
    private var takes: [UInt32] = []
    /// `String` equality for string keys, so the spellings of one key are one row.
    private(set) var index: [K: Int32] = [:]
    /// The free slots, ascending.
    private(set) var free: [Int32] = []

    init() {}

    /// A table seeded whole: `rows` in the order of their path components take slots 0, 1, ….
    init(seeding rows: [K: N], keyString: (K) -> String) {
        var ordered = rows.map { (component: SyncEngine.escapedPathComponent(keyString($0.key)), key: $0.key, row: $0.value) }
        ordered.sort { $0.component.utf8.lexicographicallyPrecedes($1.component.utf8) }
        self.rows.reserveCapacity(ordered.count)
        keys.reserveCapacity(ordered.count)
        index.reserveCapacity(ordered.count)
        takes = [UInt32](repeating: 1, count: ordered.count)
        for (slot, entry) in ordered.enumerated() {
            self.rows.append(entry.row)
            keys.append(entry.key)
            index[entry.key] = Int32(slot)
        }
    }

    /// The number of rows.
    var count: Int { index.count }

    /// Leaves the row in `slot` out of a seeded table that no client has: the slot is free and
    /// counts as never taken, so the row's later create gets generation 0.
    mutating func leaveOutOfSeed(slot: Int32) {
        let at = Int(slot)
        guard at < rows.count, let key = keys[at] else { return }
        rows[at] = nil
        keys[at] = nil
        takes[at] = 0
        index[key] = nil
        let insertion = free.firstIndex { $0 > slot } ?? free.count
        free.insert(slot, at: insertion)
    }

    /// The generation of the row in `slot`: 0 for the slot's first row.
    func generation(of slot: Int32) -> UInt32 { takes[Int(slot)] &- 1 }

    /// The generation a row created in `slot` by the next plan gets: one more than the slot's
    /// last row's, 0 for a slot never taken.
    func plannedGeneration(of slot: Int32) -> UInt32 {
        Int(slot) < takes.count ? takes[Int(slot)] : 0
    }

    /// The slots `count` new rows of one plan take, in order: the lowest free ones, then new
    /// ones past the end. A function of the committed table alone: a plan computes it without
    /// changing the table, and no slot the same plan frees is in it.
    func plannedSlots(creating count: Int) -> [Int32] {
        var slots = Array(free.prefix(count))
        var next = Int32(rows.count)
        while slots.count < count {
            slots.append(next)
            next += 1
        }
        return slots
    }

    /// Applies a plan: its creates at the slots it planned, then its updates, then its deletes.
    ///
    /// The creates are not allocated again: a later step drops single creates from a plan after
    /// their slots went into the frame, and the rest must stay where the frame put them. A
    /// planned slot left out stays free.
    mutating func commit(_ plan: SyncRowPlan<K, N>) {
        if !plan.creates.isEmpty {
            // The slots this table plans for the plan's creates, or with drops an in-order part
            // of them: a plan made against another state of the table, or one whose slots were
            // allocated again, fails here.
            assert(
                {
                    var planned = plannedSlots(creating: plan.plannedCreates)[...]
                    for create in plan.creates {
                        guard let at = planned.firstIndex(of: create.slot) else { return false }
                        planned = planned[(at + 1)...]
                    }
                    return true
                }(),
                "a plan's creates are at slots planned against this table"
            )
            var tookFree = false
            for create in plan.creates {
                let slot = Int(create.slot)
                // A slot past the end: the ones skipped before it are free.
                while rows.count < slot {
                    free.append(Int32(rows.count))
                    rows.append(nil)
                    keys.append(nil)
                    takes.append(0)
                }
                if slot == rows.count {
                    rows.append(create.row)
                    keys.append(create.key)
                    takes.append(1)
                } else {
                    assert(rows[slot] == nil, "a create takes a free slot")
                    rows[slot] = create.row
                    keys[slot] = create.key
                    takes[slot] &+= 1
                    tookFree = true
                }
                index[create.key] = create.slot
            }
            if tookFree {
                free.removeAll { rows[Int($0)] != nil }
            }
        }
        for update in plan.updates {
            rows[Int(update.slot)] = update.row
        }
        if !plan.deletes.isEmpty {
            for slot in plan.deletes {
                guard let key = keys[Int(slot)] else { continue }
                index.removeValue(forKey: key)
                rows[Int(slot)] = nil
                keys[Int(slot)] = nil
                free.append(slot)
            }
            free.sort()
        }
    }

    /// The rows as the native map they were sent from.
    var dictionary: [K: N] {
        var result: [K: N] = [:]
        result.reserveCapacity(index.count)
        for slot in rows.indices {
            if let key = keys[slot], let row = rows[slot] {
                result[key] = row
            }
        }
        return result
    }
}

// MARK: - Root slots

/// A root field's last-sent value. A commit only ever writes values that converted when they
/// were diffed, so a value that fails to convert stays different from last-sent and is converted
/// (and dropped) again on every later diff of its field, as today.
class SyncRootSlot<State> {
    let name: String
    let path: String
    /// The field's position in the encoder's path trie (`SyncTableBroadcastDiff.init`), or nil:
    /// no path hasher, a field outside its patterns, or a fallback field, whose patches the
    /// encoder splits as today.
    var cursor: PathHasher.Cursor?

    /// The field's diff position: on its cursor alone while the cursor is lossless (#392).
    var position: SyncDiffPosition { SyncDiffPosition(path: path, cursor: cursor) }

    init(name: String) {
        self.name = name
        self.path = "/" + SyncEngine.escapedPathComponent(name)
    }

    /// The write that seeds last-sent from `state`, or nil when the field has no value; throws
    /// when the field doesn't convert (it stays unseeded).
    func stageSeed(_ state: State) throws -> SyncStagedWrite? { nil }

    /// Last-sent as a snapshot value, or nil when the field is unseeded: what clients were last
    /// sent for it, as today's broadcast cache holds.
    var lastSentSnapshot: SnapshotValue? { nil }

    /// Appends the field's patches; returns the write to last-sent, or nil when there is none.
    func diff(_ state: State, layout: AtomicLayoutTable.Node?, into out: inout SyncPatchList) throws -> SyncStagedWrite? { nil }

    /// A per-player field (#514): a view without the field after one with it is a delete of the
    /// field's root path, and last-sent becomes absent, as today's per-player diff and cache
    /// treat a field that leaves a player's snapshot. Broadcast fields always have a view.
    var deletesWhenAbsent = false

    /// Last-sent holds a value (the field is present on the client).
    var isPresent: Bool { false }

    /// The write that makes last-sent absent, or nil when it already is.
    func stageClear() -> SyncStagedWrite? { nil }

    /// A diff that found no view: a delete when the field is a per-player one that was present.
    final func absent(into out: inout SyncPatchList) -> SyncStagedWrite? {
        guard deletesWhenAbsent, isPresent else { return nil }
        out.append(StatePatch(path: path, operation: .delete), table: 0)
        out.needsSort = true
        return stageClear()
    }

    /// Diffs from nothing emit a create per row (`SyncTableBroadcastDiff.emitsRowCreates`).
    var emitsRowCreates = false

    /// A root node map with a path cursor: its rows are slot-addressed with row entries.
    var isSlotAddressed: Bool { false }

    /// A slot-addressed field's part of a full view: the map's object, then a create per row in
    /// slot order, from the table `staged` stages (`useStaged`) or from last-sent. Nil for any
    /// other field, and for one with nothing to view (unseeded, and not seeded by this plan).
    func viewPatches(staged: SyncStagedRows?, useStaged: Bool) throws -> [StatePatch]? { nil }

    /// For a field this plan seeds by its creates (`{}` plus a create per row): the live form of
    /// those patches, one set of the whole map, for the sync stream's digest. Otherwise nil.
    func liveDigestForm(staged: SyncStagedRows?) -> StatePatch? { nil }

    /// The last-sent value (tests).
    var lastSentForTesting: Any? { nil }

    /// The slot and generation of each row by its key string, for a slotted field (tests).
    var rowSlotsForTesting: [String: SyncRowSlotForTesting]? { nil }
}

/// A row's slot and generation in a slotted last-sent table (tests).
package struct SyncRowSlotForTesting: Equatable, Sendable {
    package let slot: Int32
    package let generation: UInt32

    package init(slot: Int32, generation: UInt32) {
        self.slot = slot
        self.generation = generation
    }
}

/// A root field written as a whole value: a top-level container gets its own copy. Containers
/// nested inside it (and inside a node map's rows) still share their buffers with the live state
/// until the next live write to them copies one; values stay correct under copy-on-write.
final class SyncValueRootSlot<State, V>: SyncRootSlot<State> {
    let read: (State) -> V?
    let differ: SyncValueDiffer<V>
    private(set) var last: V?

    init(name: String, read: @escaping (State) -> V?, differ: SyncValueDiffer<V>) {
        self.read = read
        self.differ = differ
        super.init(name: name)
    }

    override func stageSeed(_ state: State) throws -> SyncStagedWrite? {
        guard let value = read(state) else { return nil }
        _ = try differ.convert(value)
        return SyncStagedWrite { self.last = syncTableOwnedCopy(value) }
    }

    override var lastSentSnapshot: SnapshotValue? {
        last.flatMap { try? differ.convert($0) }
    }

    override var isPresent: Bool { last != nil }

    override func stageClear() -> SyncStagedWrite? {
        guard last != nil else { return nil }
        return SyncStagedWrite { self.last = nil }
    }

    override func diff(_ state: State, layout: AtomicLayoutTable.Node?, into out: inout SyncPatchList) throws -> SyncStagedWrite? {
        guard let value = read(state) else { return absent(into: &out) }
        guard let old = last else {
            // A node held by the root is a row of its own table; any other value a root field.
            out.append(StatePatch(path: path, operation: .set(try differ.convert(value)), split: cursor?.split), table: differ.ownTable ?? 0)
            return SyncStagedWrite { self.last = syncTableOwnedCopy(value) }
        }
        guard try differ.diff(value, old, at: position, layout: layout, table: 0, into: &out) else { return nil }
        return SyncStagedWrite { self.last = syncTableOwnedCopy(value) }
    }

    override var lastSentForTesting: Any? { last }
}

/// A root dictionary of nodes: last-sent is a slotted table, written row by row.
final class SyncNodeMapRootSlot<State, K: Hashable, N: StateNodeProtocol>: SyncRootSlot<State> {
    let read: (State) -> [K: N]?
    let differ: SyncNodeMapDiffer<K, N>
    private(set) var last = SyncSlottedTable<K, N>()
    private(set) var seeded = false

    init(name: String, read: @escaping (State) -> [K: N]?, differ: SyncNodeMapDiffer<K, N>) {
        self.read = read
        self.differ = differ
        super.init(name: name)
    }

    override var isSlotAddressed: Bool { cursor != nil }

    override func stageSeed(_ state: State) throws -> SyncStagedWrite? {
        guard let value = read(state) else { return nil }
        _ = try differ.convert(value)
        guard emitsRowCreates else {
            // Without row entries no view or drop reads the staged rows.
            let table = SyncSlottedTable(seeding: value, keyString: differ.keyString)
            return SyncStagedWrite {
                self.last = table
                self.seeded = true
            }
        }
        let rows = SyncStagedNodeMapRows<K, N>(seed: SyncSlottedTable(seeding: value, keyString: differ.keyString))
        return SyncStagedWrite(rows: rows) {
            // The seed as staged: without the rows a remake dropped from it.
            self.last = rows.seed!
            self.seeded = true
        }
    }

    override var lastSentSnapshot: SnapshotValue? {
        seeded ? try? differ.convert(last.dictionary) : nil
    }

    override var isPresent: Bool { seeded }

    override func stageClear() -> SyncStagedWrite? {
        guard seeded else { return nil }
        return SyncStagedWrite {
            self.last = SyncSlottedTable()
            self.seeded = false
        }
    }

    override func diff(_ state: State, layout: AtomicLayoutTable.Node?, into out: inout SyncPatchList) throws -> SyncStagedWrite? {
        guard let value = read(state) else { return absent(into: &out) }
        guard seeded else {
            guard emitsRowCreates, cursor != nil else {
                // The whole map is a field of the root row.
                out.append(StatePatch(path: path, operation: .set(try differ.convert(value)), split: cursor?.split), table: 0)
                return SyncStagedWrite {
                    self.last = SyncSlottedTable(seeding: value, keyString: self.differ.keyString)
                    self.seeded = true
                }
            }
            // Row entries: the map's object, then a create per row, numbered from 0 in the order
            // of the rows' path components (a seed's numbering), so each client binds every row.
            out.append(StatePatch(path: path, operation: .set(.object([:])), split: cursor?.split), table: 0)
            let empty = SyncSlottedTable<K, N>()
            var plan = SyncRowPlan<K, N>()
            try differ.diffRows(value, against: empty, at: position, layout: layout, into: &out, plan: &plan)
            let rows = SyncStagedNodeMapRows<K, N>(plan: plan, base: empty)
            rows.liveValue = try differ.convert(value)
            return SyncStagedWrite(rows: rows) {
                var table = empty
                table.commit(rows.plan!)
                self.last = table
                self.seeded = true
            }
        }
        var plan = SyncRowPlan<K, N>()
        try differ.diffRows(value, against: last, at: position, layout: layout, into: &out, plan: &plan)
        guard !plan.isEmpty else { return nil }
        guard emitsRowCreates else {
            // Without row entries no view or drop reads the staged rows.
            return SyncStagedWrite { self.last.commit(plan) }
        }
        let rows = SyncStagedNodeMapRows<K, N>(plan: plan, base: nil)
        return SyncStagedWrite(rows: rows) { self.last.commit(rows.plan!) }
    }

    override func viewPatches(staged: SyncStagedRows?, useStaged: Bool) throws -> [StatePatch]? {
        guard let cursor else { return nil }
        let table: SyncSlottedTable<K, N>
        let rows = staged as? SyncStagedNodeMapRows<K, N>
        if let seed = rows?.seed {
            // Seeded by this plan: nothing committed, so every view numbers it the same way.
            table = seed
        } else if useStaged, let rows, let plan = rows.plan {
            var copy = rows.base ?? last
            copy.commit(plan)
            table = copy
        } else if seeded {
            table = last
        } else {
            return nil
        }
        var patches = [StatePatch(path: path, operation: .set(.object([:])), split: cursor.split)]
        patches.reserveCapacity(table.count + 1)
        for slot in table.rows.indices {
            guard let key = table.keys[slot], let row = table.rows[slot] else { continue }
            let escaped = SyncEngine.escapedPathComponent(differ.keyString(key))
            let slot = Int32(slot)
            patches.append(StatePatch(
                path: path + "/" + escaped,
                operation: .set(try differ.node.convert(row)),
                split: cursor.descending(escaped)?.split?.asRow(slot, generation: table.generation(of: slot))
            ))
        }
        return patches
    }

    override func liveDigestForm(staged: SyncStagedRows?) -> StatePatch? {
        guard let value = (staged as? SyncStagedNodeMapRows<K, N>)?.liveValue else { return nil }
        return StatePatch(path: path, operation: .set(value), split: cursor?.split)
    }

    override var lastSentForTesting: Any? { seeded ? last.dictionary : nil }

    override var rowSlotsForTesting: [String: SyncRowSlotForTesting]? {
        guard seeded else { return nil }
        var result: [String: SyncRowSlotForTesting] = [:]
        for (key, slot) in last.index {
            result[differ.keyString(key)] = SyncRowSlotForTesting(slot: slot, generation: last.generation(of: slot))
        }
        return result
    }
}

/// A root slot's staged write: run by the commit. A root node map's also carries its staged rows.
struct SyncStagedWrite {
    var rows: SyncStagedRows?
    let commit: () -> Void

    init(rows: SyncStagedRows? = nil, commit: @escaping () -> Void) {
        self.rows = rows
        self.commit = commit
    }
}

/// A root node map's rows as one plan stages them, reachable until the commit: a row can be
/// dropped from them (`dropRow(slot:)`), and full views read them (`viewPatches`).
class SyncStagedRows {
    /// Drops the row in `slot` from the plan: a create is left out (its slot stays free), an
    /// update's write is discarded (last-sent keeps the row as clients have it), a seed's row is
    /// left out of the seed (its slot free, never taken). A delete carries no value and is kept.
    /// Returns whether the plan held a create, an update or a seed row in `slot`.
    func dropRow(slot: Int32) -> Bool { false }
}

final class SyncStagedNodeMapRows<K: Hashable, N>: SyncStagedRows {
    /// A diff's writes, applied to `base` (an empty table, for a field seeded by its creates) or
    /// to last-sent.
    fileprivate(set) var plan: SyncRowPlan<K, N>?
    fileprivate let base: SyncSlottedTable<K, N>?
    /// A seed's table (no patches came with it).
    fileprivate(set) var seed: SyncSlottedTable<K, N>?
    /// A field seeded by its creates: the whole map, today's form of those patches.
    fileprivate var liveValue: SnapshotValue?

    fileprivate init(plan: SyncRowPlan<K, N>, base: SyncSlottedTable<K, N>?) {
        self.plan = plan
        self.base = base
        self.seed = nil
    }

    fileprivate init(seed: SyncSlottedTable<K, N>) {
        self.plan = nil
        self.base = nil
        self.seed = seed
    }

    override func dropRow(slot: Int32) -> Bool {
        if var seed {
            // A seed's row reaches clients only through full views: leaving it out of the table
            // leaves it out of every view, and the next plan creates it.
            guard Int(slot) < seed.rows.count, seed.rows[Int(slot)] != nil else { return false }
            seed.leaveOutOfSeed(slot: slot)
            self.seed = seed
            return true
        }
        guard var plan else { return false }
        let before = plan.creates.count + plan.updates.count
        plan.creates.removeAll { $0.slot == slot }
        plan.updates.removeAll { $0.slot == slot }
        self.plan = plan
        return plan.creates.count + plan.updates.count < before
    }
}

/// A root field the typed diff doesn't describe: today's conversion and diff, with last-sent kept
/// as its snapshot.
final class SyncSnapshotRootSlot<State>: SyncRootSlot<State> {
    private var last: SnapshotValue?
    private let convert: (State) throws -> SnapshotValue?

    init(name: String, convert: @escaping (State) throws -> SnapshotValue?) {
        self.convert = convert
        super.init(name: name)
    }

    override func stageSeed(_ state: State) throws -> SyncStagedWrite? {
        guard let value = try convert(state) else { return nil }
        return SyncStagedWrite { self.last = value }
    }

    override var lastSentSnapshot: SnapshotValue? { last }

    override var lastSentForTesting: Any? { last }

    override var isPresent: Bool { last != nil }

    override func stageClear() -> SyncStagedWrite? {
        guard last != nil else { return nil }
        return SyncStagedWrite { self.last = nil }
    }

    override func diff(_ state: State, layout: AtomicLayoutTable.Node?, into out: inout SyncPatchList) throws -> SyncStagedWrite? {
        guard let value = try convert(state) else { return absent(into: &out) }
        // A fallback field's patches may address rows of any table: the list is sorted as today.
        guard let old = last else {
            out.append(StatePatch(path: path, operation: .set(value)), table: 0)
            out.needsSort = true
            return SyncStagedWrite { self.last = value }
        }
        // Takes every extraction, as today's cache does.
        let patches = SyncEngine.diffSnapshotValues(from: old, to: value, basePath: path, layout: layout)
        for patch in patches { out.append(patch, table: 0) }
        if !patches.isEmpty { out.needsSort = true }
        return SyncStagedWrite { self.last = value }
    }
}

/// A top-level container in its own buffer, so a later write to either copy doesn't copy the
/// other. The copy is shallow: nested containers and the fields of nodes are shared.
private func syncTableOwnedCopy<V>(_ value: V) -> V {
    guard let container = value as? any SyncTableOwnedCopy else { return value }
    return container.syncTableOwnedCopy() as! V
}

private protocol SyncTableOwnedCopy {
    func syncTableOwnedCopy() -> Self
}

extension Dictionary: SyncTableOwnedCopy {
    fileprivate func syncTableOwnedCopy() -> Self {
        var copy = Self(minimumCapacity: count)
        for (key, value) in self { copy[key] = value }
        return copy
    }
}

extension Array: SyncTableOwnedCopy {
    fileprivate func syncTableOwnedCopy() -> Self {
        var copy = Self()
        copy.reserveCapacity(count)
        copy.append(contentsOf: self)
        return copy
    }
}

extension Set: SyncTableOwnedCopy {
    fileprivate func syncTableOwnedCopy() -> Self {
        var copy = Self(minimumCapacity: count)
        for element in self { copy.insert(element) }
        return copy
    }
}

// MARK: - The broadcast diff

/// The writes to last-sent of one diff, applied at the sync's commit (`apply(_:)`); dropped on a
/// failed plan.
///
/// `@unchecked Sendable`: the writes capture the tables' slots, which belong to the one owner that
/// made the diff (the adapter). The value only travels inside that owner's sync plan, and only
/// `SyncTableBroadcastDiff.apply(_:)`, called by the same owner, runs the writes.
package struct SyncTableStaged: @unchecked Sendable {
    fileprivate var commits: [() -> Void] = []
    /// The staged rows of each slot-addressed root field this plan diffed or seeded, by name.
    fileprivate var rows: [String: SyncStagedRows] = [:]
    /// The tables whose diff or seed staged the writes; `apply` checks it in debug builds, since
    /// the compiler no longer does.
    fileprivate var owner: ObjectIdentifier?
    /// A seed is staged: the commit marks the tables seeded.
    fileprivate var seeds = false
    /// The fields this plan seeded: a later seed of the same plan (a joiner's view after the
    /// broadcast diff) leaves them as staged, so a row a remake dropped from a seed stays out.
    fileprivate var seededFields: Set<String> = []
    /// A sync plan's diff (or its first seed) ran against the tables, with or without a write:
    /// what a staged broadcast cache says about today's path.
    package fileprivate(set) var holdsBroadcastDiff = false

    package init() {}

    package var isEmpty: Bool { commits.isEmpty && !seeds }
}

/// The typed broadcast diff of a land's state: its broadcast root fields' last-sent values, and
/// the diff against them in canonical order (step 2 note, sections 2-4).
///
/// A root field whose conversion throws anywhere in its diff is dropped from that diff as today
/// (`ExtractionDrops`, scope broadcast): none of its patches, none of its writes to last-sent.
package final class SyncTableBroadcastDiff<State: StateNodeProtocol> {
    private var slots: [SyncRootSlot<State>] = []
    private let layout: AtomicLayoutTable
    private let order: CanonicalPatchOrder
    /// The walk can't give the canonical order for this state (a type outside the order, or no
    /// typed field description): every diff's patches are sorted, as today.
    package let alwaysSorts: Bool
    /// A seed was committed: the tables hold what clients were last sent, as a non-nil broadcast
    /// cache does today. A field left out of every seed so far (its conversion threw, or a seed
    /// was limited to other fields) is still unseeded, and its next diff sets it whole.
    package private(set) var isSeeded = false
    /// The kind of each broadcast root field (tests).
    package let kinds: [String: SyncTableFieldKind]
    /// Why each fallback field takes it (tests).
    package let fallbackReasons: [String: String]
    /// Leaf fields convert by their typed form (`TYPED_LEAF_VALUES`).
    package let typedLeafValues: Bool

    /// `pathCursor` is the root of the path trie of the encoder the patches go to
    /// (`PathHasher.rootCursor`), when it has one: the typed fields' patches then carry their
    /// split, so that encoder doesn't split their paths again.
    ///
    /// `typedLeafValues` (`TYPED_LEAF_VALUES`): a changed leaf of a known type registered with
    /// the standard conversion is converted by its typed form (`SyncLeafWritable`), with the
    /// same patches. `logger` receives the leaf fields' release-guard reports.
    package init(prototype: State? = nil, pathCursor: PathHasher.Cursor? = nil, typedLeafValues: Bool = false, logger: Logger? = nil) {
        self.typedLeafValues = typedLeafValues
        layout = AtomicLayoutTable.forState(State.self)
        order = CanonicalPatchOrder.forState(State.self)
        let builder = SyncTableBuilder(order: order, typedLeafValues: typedLeafValues, logger: logger)
        var kinds: [String: SyncTableFieldKind] = [:]
        var reasons: [String: String] = [:]
        if let fields = State._syncTableFields() {
            for field in fields where field.policy == .broadcast {
                let slot = field.build(builder).root()
                if field.kind != .fallback {
                    slot.cursor = pathCursor?.descending(SyncEngine.escapedPathComponent(field.name))
                }
                slots.append(slot)
                kinds[field.name] = field.kind
                reasons[field.name] = field.fallbackReason
            }
        } else {
            // Only a state without a typed field description needs an instance, for its field list.
            for field in (prototype ?? State()).getSyncFields() where field.policyType == .broadcast {
                let only: Set<String> = [field.name]
                slots.append(SyncSnapshotRootSlot<State>(name: field.name) { state in
                    try state.broadcastSnapshot(dirtyFields: only).values[field.name]
                })
                kinds[field.name] = .fallback
                reasons[field.name] = "\(State.self) has no typed field description"
            }
        }
        self.kinds = kinds
        self.fallbackReasons = reasons
        self.alwaysSorts = builder.hasUnorderedType || State._syncTableFields() == nil
        // Root fields in the canonical order's field order, so the walk emits in that order.
        slots.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    /// Seeds every field's last-sent from `state`; a field that doesn't convert is noted and
    /// stays unseeded, so its next diff sets it whole, as today's cache seed leaves it out.
    package func seed(_ state: State, drops: inout ExtractionDrops) {
        var staged = SyncTableStaged()
        stageSeed(state, fields: nil, drops: &drops, into: &staged)
        apply(staged)
    }

    /// Stages the seed of `fields` (nil: every field) from `state`. A sync plan's first diff seeds
    /// with every field (the adapter's `planSyncPhase` passes no field limit while the tables are
    /// unseeded, #954 5c), so a seed limited to some fields is a later seed of the same plan.
    package func stageSeed(_ state: State, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged) {
        for slot in slots where (fields?.contains(slot.name) ?? true) && !staged.seededFields.contains(slot.name) {
            staged.seededFields.insert(slot.name)
            do {
                if let write = try slot.stageSeed(state) {
                    staged.commits.append(write.commit)
                    if let rows = write.rows { staged.rows[slot.name] = rows }
                }
            } catch {
                drops.note(error, field: slot.name, scope: .broadcast)
            }
        }
        staged.seeds = true
        staged.owner = ObjectIdentifier(self)
    }

    /// A sync plan's broadcast diff, as `SyncEngine.computeBroadcastDiffFromSnapshot` against the
    /// cached baseline: unseeded tables are seeded from `fields` and yield no patch.
    package func planDiff(_ state: State, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged) -> [StatePatch] {
        staged.holdsBroadcastDiff = true
        guard isSeeded else {
            // One diff per plan, before any seed of it: a staged seed isn't visible to a diff.
            assert(!staged.seeds, "a plan's broadcast diff follows a seed staged by the same plan")
            stageSeed(state, fields: fields, drops: &drops, into: &staged)
            return []
        }
        let result = diff(state, fields: fields, drops: &drops)
        staged.commits += result.staged.commits
        staged.rows.merge(result.staged.rows) { _, new in new }
        staged.owner = ObjectIdentifier(self)
        #if DEBUG
        // The tests' diff fault stands for a bug in the diff that live and replay share: it
        // applies here as it does to the snapshot diff.
        if let fault = SyncEngineDiffFaultForTesting.current {
            return fault(lastSentSnapshot ?? StateSnapshot(values: [:]), result.patches)
        }
        #endif
        return result.patches
    }

    /// Row entries (`rowAddressing`): a slot-addressed field diffed from nothing emits the map's
    /// object and a create per row, not one set of the whole map. Off, the patches are today's.
    package var emitsRowCreates = false {
        didSet { for slot in slots { slot.emitsRowCreates = emitsRowCreates } }
    }

    /// The names of the root fields whose rows are slot-addressed (root node maps with a path
    /// cursor), by their path (`/monsters`).
    package var slotAddressedFields: [String: String] {
        Dictionary(uniqueKeysWithValues: slots.filter(\.isSlotAddressed).map { ($0.path, $0.name) })
    }

    /// Drops the row in `slot` of the root field at `path` from the writes `staged` holds
    /// (`SyncStagedRows.dropRow`). Returns whether a create or an update was dropped.
    @discardableResult
    /// `patches` (a broadcast diff) as the sync stream digests them: a field seeded by its creates
    /// (`{}` plus a create per row) as one set of the whole map, today's form, so the digest is
    /// the same with row addressing off or on.
    package func liveDigestForm(of patches: [StatePatch], staged: SyncTableStaged) -> [StatePatch] {
        guard !staged.rows.isEmpty else { return patches }
        var live: [String: StatePatch] = [:]
        for slot in slots where slot.isSlotAddressed {
            if let patch = slot.liveDigestForm(staged: staged.rows[slot.name]) { live[slot.path] = patch }
        }
        guard !live.isEmpty else { return patches }
        var result: [StatePatch] = []
        result.reserveCapacity(patches.count)
        var placed: Set<String> = []
        for patch in patches {
            // The root field's path: `/units` for `/units` and `/units/a/hp`.
            let rest = patch.path.utf8.dropFirst()
            let root = String(patch.path[..<(rest.firstIndex(of: UInt8(ascii: "/")) ?? patch.path.endIndex)])
            guard let replacement = live[root] else {
                result.append(patch)
                continue
            }
            if placed.insert(root).inserted { result.append(replacement) }
        }
        return result
    }

    package func dropRow(path: String, slot: Int32, from staged: SyncTableStaged) -> Bool {
        guard let name = slots.first(where: { $0.path == path })?.name else { return false }
        return staged.rows[name]?.dropRow(slot: slot) ?? false
    }

    /// The slot-addressed fields' part of a full view, by root path: each field's map object and
    /// a create per row in slot order (`SyncRootSlot.viewPatches`). `useStaged`: the tables as
    /// `staged` leaves them (committed, with the plan's creates, updates and deletes); otherwise
    /// last-sent. A field seeded by this plan is its seed either way. A field whose rows don't
    /// convert is left out, and keeps today's patches.
    package func viewPatches(staged: SyncTableStaged, useStaged: Bool) -> [String: [StatePatch]] {
        var result: [String: [StatePatch]] = [:]
        for slot in slots where slot.isSlotAddressed {
            if let patches = try? slot.viewPatches(staged: staged.rows[slot.name], useStaged: useStaged) {
                result[slot.path] = patches
            }
        }
        return result
    }

    /// What clients were last sent for the root field `name`, or nil when it is unseeded.
    package func lastSentSnapshot(of name: String) -> SnapshotValue? {
        slots.first { $0.name == name }?.lastSentSnapshot
    }

    /// Last-sent as a snapshot of the seeded broadcast fields, or nil before the first seed.
    package var lastSentSnapshot: StateSnapshot? {
        guard isSeeded else { return nil }
        var values: [String: SnapshotValue] = [:]
        for slot in slots {
            values[slot.name] = slot.lastSentSnapshot
        }
        return StateSnapshot(values: values)
    }

    /// The patches from last-sent to `state` for `fields` (nil: every field), in canonical order,
    /// with the writes to last-sent staged.
    package func diff(_ state: State, fields: Set<String>?, drops: inout ExtractionDrops) -> (patches: [StatePatch], staged: SyncTableStaged) {
        var list = SyncPatchList()
        var staged = SyncTableStaged()
        staged.owner = ObjectIdentifier(self)
        for slot in slots where fields?.contains(slot.name) ?? true {
            let emitted = list.entries.count
            let sorts = list.needsSort
            do {
                if let write = try slot.diff(state, layout: layout.root?.child(slot.name), into: &list) {
                    staged.commits.append(write.commit)
                    if let rows = write.rows { staged.rows[slot.name] = rows }
                }
            } catch {
                // The whole root field is dropped: none of its patches.
                list.entries.removeSubrange(emitted...)
                list.needsSort = sorts
                drops.note(error, field: slot.name, scope: .broadcast)
            }
        }
        if list.needsSort || alwaysSorts || SyncTableOrderForTesting.sorts {
            return (order.sorted(list.entries.map(\.patch)), staged)
        }
        // Already in canonical order within each table: group by table, nothing is compared.
        return (list.canonical(tableCount: max(order.types.count, 1)), staged)
    }


    /// A root field's last-sent value (tests).
    package func lastSentForTesting(_ name: String) -> Any? {
        slots.first { $0.name == name }?.lastSentForTesting
    }

    /// The slots of the root field `name`'s rows by key string, or nil when the field is not a
    /// seeded slotted table (tests).
    package func rowSlotsForTesting(_ name: String) -> [String: SyncRowSlotForTesting]? {
        slots.first { $0.name == name }?.rowSlotsForTesting
    }

    package func apply(_ staged: SyncTableStaged) {
        assert(staged.owner == nil || staged.owner == ObjectIdentifier(self), "staged writes applied to tables that didn't make them")
        for commit in staged.commits { commit() }
        if staged.seeds { isSeeded = true }
    }
}

// MARK: - The per-player diff (#514)

/// One plan's writes to the per-player boxes (`SyncTablePerPlayerDiff.apply(_:)`), per player.
/// It mirrors the lifecycle of today's staged per-player cache (`StagedCaches.perPlayer`): a
/// player's entry is kept, discarded (`discard(_:)`, a per-player encode failure) or committed
/// with the plan, and a failed plan drops all of it. A full view's reseed replaces the player's
/// entry, as it replaces the staged snapshot today.
///
/// `@unchecked Sendable`: as `SyncTableStaged`, the writes capture the boxes of the one owner
/// that made the diff, and only travel inside that owner's sync plan.
package struct SyncTablePerPlayerStaged: @unchecked Sendable {
    fileprivate struct Entry {
        let boxes: AnyObject
        /// The boxes are new (the player had none): the commit installs them.
        let installs: Bool
        var commits: [() -> Void]
    }

    fileprivate var entries: [PlayerID: Entry] = [:]
    fileprivate var owner: ObjectIdentifier?

    package init() {}

    package var isEmpty: Bool { entries.isEmpty }

    /// Whether this plan staged writes for `playerID`.
    package func holds(_ playerID: PlayerID) -> Bool { entries[playerID] != nil }

    /// Drops `playerID`'s staged writes: its boxes stay as committed (what its client has).
    package mutating func discard(_ playerID: PlayerID) {
        entries.removeValue(forKey: playerID)
    }
}

/// A player's boxes: one root slot per per-player root field, without path cursors, so no patch
/// carries a split or a row tag (row addressing's slots are the broadcast tables', section 7 of
/// the plan).
private final class SyncTablePlayerBoxes<State> {
    let slots: [SyncRootSlot<State>]

    init(slots: [SyncRootSlot<State>]) {
        self.slots = slots
    }
}

/// The typed per-player diff of a land's state (Notes/plans/2026-11-13-per-player-sync-tables.md):
/// per synced player, a box per player-dependent root field holding what that player's client
/// was last sent, and the diff of the player's view against it. It replaces today's per-player
/// snapshot cache and tree diff; the adapter decides which fields each plan diffs (today's
/// per-player mode) and when a player is seeded.
///
/// A root field whose conversion throws in a diff is dropped for that player from that diff:
/// none of its patches, none of its writes (`ExtractionDrops`, scope perPlayer).
package final class SyncTablePerPlayerDiff<State: StateNodeProtocol> {
    private var players: [PlayerID: SyncTablePlayerBoxes<State>] = [:]
    private let layout: AtomicLayoutTable
    private let order: CanonicalPatchOrder
    private let builder: SyncTableBuilder
    private let typed: Bool
    /// The per-player root field names, in path order (getSyncFields' classification).
    package let fieldNames: [String]
    /// How each per-player root field is diffed: a typed kind, or `.fallback` for the snapshot
    /// diff (every field of a type without a typed description).
    package let kinds: [String: SyncTableFieldKind]

    package init(prototype: State? = nil, typedLeafValues: Bool = false, logger: Logger? = nil) {
        layout = AtomicLayoutTable.forState(State.self)
        order = CanonicalPatchOrder.forState(State.self)
        builder = SyncTableBuilder(order: order, typedLeafValues: typedLeafValues, logger: logger)
        let names = (prototype ?? State()).getSyncFields()
            .filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }
            .map(\.name)
        fieldNames = names.sorted { ("/" + SyncEngine.escapedPathComponent($0)).utf8.lexicographicallyPrecedes(("/" + SyncEngine.escapedPathComponent($1)).utf8) }
        // Probe one description: a type without one takes the snapshot diff for every field.
        // A field's kind doesn't depend on the player.
        let probe = State._syncTablePerPlayerFields(for: PlayerID(""))
        typed = probe != nil
        var kinds: [String: SyncTableFieldKind] = [:]
        for name in names { kinds[name] = .fallback }
        for field in probe ?? [] where kinds[field.name] != nil { kinds[field.name] = field.kind }
        self.kinds = kinds
    }

    private func makeBoxes(for playerID: PlayerID) -> SyncTablePlayerBoxes<State> {
        var slots: [SyncRootSlot<State>] = []
        if let fields = State._syncTablePerPlayerFields(for: playerID) {
            for field in fields where fieldNames.contains(field.name) {
                slots.append(field.build(builder).root())
            }
        } else {
            for name in fieldNames {
                let only: Set<String> = [name]
                slots.append(SyncSnapshotRootSlot<State>(name: name) { state in
                    try state.snapshot(for: playerID, dirtyFields: only).values[name]
                })
            }
        }
        for slot in slots { slot.deletesWhenAbsent = true }
        slots.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        assert(slots.map(\.name) == fieldNames, "one slot per per-player field: \(slots.map(\.name)) against \(fieldNames)")
        return SyncTablePlayerBoxes(slots: slots)
    }

    /// Whether `playerID` has boxes, committed or staged by `staged`.
    package func hasBoxes(_ playerID: PlayerID, staged: SyncTablePerPlayerStaged) -> Bool {
        players[playerID] != nil || staged.holds(playerID)
    }

    /// A sync plan's per-player diff for `playerID`, as today's `computePerPlayerDiffFromSnapshot`:
    /// - `fields`: the per-player fields today's mode compares (nil: every field).
    /// - A player without boxes is seeded (no patches): with every field when `seedsAll` (the
    ///   one-pass extraction's seed), otherwise with `fields`. A field that throws stays unseeded.
    ///
    /// Always against the `.cached` baseline: the per-player tables exist only with the broadcast
    /// tables, which need the delta strategy, and a key reset keeps `.cached` and only retypes
    /// the update. The `.empty` baseline is the full-snapshot strategy's.
    /// Once per player per plan: a second call would diff against the committed boxes, not the
    /// plan's staged writes.
    package func planDiff(
        _ state: State,
        for playerID: PlayerID,
        fields: Set<String>?,
        seedsAll: Bool,
        drops: inout ExtractionDrops,
        into staged: inout SyncTablePerPlayerStaged
    ) -> [StatePatch] {
        assert(staged.entries[playerID] == nil, "the per-player diff of \(playerID) ran twice in one plan")
        staged.owner = ObjectIdentifier(self)
        if let boxes = players[playerID] {
            var entry = SyncTablePerPlayerStaged.Entry(boxes: boxes, installs: false, commits: [])
            let patches = diff(boxes, state, playerID: playerID, fields: fields, drops: &drops, commits: &entry.commits)
            staged.entries[playerID] = entry
            #if DEBUG
            // The tests' diff fault, as the broadcast tables and the snapshot diff apply it.
            if let fault = SyncEngineDiffFaultForTesting.current {
                return fault(lastSentSnapshot(for: playerID) ?? StateSnapshot(values: [:]), patches)
            }
            #endif
            return patches
        }
        let boxes = makeBoxes(for: playerID)
        var entry = SyncTablePerPlayerStaged.Entry(boxes: boxes, installs: true, commits: [])
        defer { staged.entries[playerID] = entry }
        // Today's first diff seeds the cache from the extraction and returns no patches.
        seed(boxes, state, playerID: playerID, fields: seedsAll ? nil : fields, clearsAbsent: false, drops: &drops, commits: &entry.commits)
        return []
    }

    private func diff(
        _ boxes: SyncTablePlayerBoxes<State>,
        _ state: State,
        playerID: PlayerID,
        fields: Set<String>?,
        drops: inout ExtractionDrops,
        commits: inout [() -> Void]
    ) -> [StatePatch] {
        var list = SyncPatchList()
        for slot in boxes.slots where fields?.contains(slot.name) ?? true {
            let emitted = list.entries.count
            let sorts = list.needsSort
            do {
                if let write = try slot.diff(state, layout: layout.root?.child(slot.name), into: &list) {
                    commits.append(write.commit)
                }
            } catch {
                // The whole root field is dropped for this player: none of its patches.
                list.entries.removeSubrange(emitted...)
                list.needsSort = sorts
                drops.note(error, field: slot.name, scope: .perPlayer(playerID))
            }
        }
        // A type outside the canonical order (known once its differs are built), or no typed
        // description: sorted, as the broadcast tables do.
        if list.needsSort || builder.hasUnorderedType || !typed || SyncTableOrderForTesting.sorts {
            return order.sorted(list.entries.map(\.patch))
        }
        return list.canonical(tableCount: max(order.types.count, 1))
    }

    /// Stages a seed of `fields` (nil: every field) on `boxes`. `clearsAbsent`: a field without a
    /// view becomes absent (a reseed); a field that throws keeps its committed value and presence.
    private func seed(
        _ boxes: SyncTablePlayerBoxes<State>,
        _ state: State,
        playerID: PlayerID,
        fields: Set<String>?,
        clearsAbsent: Bool,
        drops: inout ExtractionDrops,
        commits: inout [() -> Void]
    ) {
        for slot in boxes.slots where fields?.contains(slot.name) ?? true {
            do {
                if let write = try slot.stageSeed(state) {
                    commits.append(write.commit)
                } else if clearsAbsent, let clear = slot.stageClear() {
                    commits.append(clear.commit)
                }
            } catch {
                drops.note(error, field: slot.name, scope: .perPlayer(playerID))
            }
        }
    }

    /// A full view's reseed of `playerID` (`planFullViewUpdate`, which re-stages today's cache
    /// from an `.all` extraction): every field takes the view, a field without one becomes
    /// absent, and a field that throws keeps its committed value and presence, as today's
    /// re-stage falls back to the cached value. Replaces the player's earlier writes in the plan.
    package func stageReseed(_ state: State, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged) {
        staged.owner = ObjectIdentifier(self)
        let committed = players[playerID]
        let staging = staged.entries[playerID]
        let boxes = committed ?? (staging?.boxes as? SyncTablePlayerBoxes<State>) ?? makeBoxes(for: playerID)
        var entry = SyncTablePerPlayerStaged.Entry(boxes: boxes, installs: committed == nil, commits: [])
        seed(boxes, state, playerID: playerID, fields: nil, clearsAbsent: true, drops: &drops, commits: &entry.commits)
        staged.entries[playerID] = entry
    }

    /// The seed today's `lateJoinSnapshot` stages when the player has neither a staged nor a
    /// committed cache (the standalone firstSync): every field. Otherwise nothing.
    package func stageSeedIfAbsent(_ state: State, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged) {
        guard !hasBoxes(playerID, staged: staged) else { return }
        staged.owner = ObjectIdentifier(self)
        let boxes = makeBoxes(for: playerID)
        var entry = SyncTablePerPlayerStaged.Entry(boxes: boxes, installs: true, commits: [])
        seed(boxes, state, playerID: playerID, fields: nil, clearsAbsent: false, drops: &drops, commits: &entry.commits)
        staged.entries[playerID] = entry
    }

    /// What `playerID`'s client was last sent for the per-player field `name` (committed), or nil.
    package func lastSentSnapshot(of name: String, for playerID: PlayerID) -> SnapshotValue? {
        players[playerID]?.slots.first { $0.name == name }?.lastSentSnapshot
    }

    /// `playerID`'s committed boxes as a snapshot of the present fields, or nil without boxes
    /// (tests, and the per-player cache accessor).
    package func lastSentSnapshot(for playerID: PlayerID) -> StateSnapshot? {
        guard let boxes = players[playerID] else { return nil }
        var values: [String: SnapshotValue] = [:]
        for slot in boxes.slots {
            if let value = slot.lastSentSnapshot { values[slot.name] = value }
        }
        return StateSnapshot(values: values)
    }

    /// The players with committed boxes (tests).
    package var playersForTesting: Set<PlayerID> { Set(players.keys) }

    /// Forgets `playerID`'s boxes (a disconnect or a supersede): its next seed starts from empty.
    package func clear(_ playerID: PlayerID) {
        players.removeValue(forKey: playerID)
    }

    package func apply(_ staged: SyncTablePerPlayerStaged) {
        assert(staged.owner == nil || staged.owner == ObjectIdentifier(self), "staged per-player writes applied to tables that didn't make them")
        for (playerID, entry) in staged.entries {
            let boxes = entry.boxes as! SyncTablePlayerBoxes<State>
            if entry.installs { players[playerID] = boxes }
            for commit in entry.commits { commit() }
        }
    }
}

// MARK: - The tables with State erased (#1097 step 8)

/// `SyncTableBroadcastDiff`, with `State` erased: the realtime adapter, which isn't generic over
/// the land's state, holds one. The members that take the state take it as an existential and
/// cast it back to the table's `State` (the table was built for the land's state type).
package protocol SyncTableBroadcastDiffing: AnyObject {
    var kinds: [String: SyncTableFieldKind] { get }
    var typedLeafValues: Bool { get }
    var isSeeded: Bool { get }
    var lastSentSnapshot: StateSnapshot? { get }
    func lastSentSnapshot(of name: String) -> SnapshotValue?
    func rowSlotsForTesting(_ name: String) -> [String: SyncRowSlotForTesting]?
    func viewPatches(staged: SyncTableStaged, useStaged: Bool) -> [String: [StatePatch]]
    func liveDigestForm(of patches: [StatePatch], staged: SyncTableStaged) -> [StatePatch]
    func apply(_ staged: SyncTableStaged)
    func stageSeed(erased state: any StateNodeProtocol, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged)
    func planDiff(erased state: any StateNodeProtocol, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged) -> [StatePatch]
}

extension SyncTableBroadcastDiff: SyncTableBroadcastDiffing {
    package func stageSeed(erased state: any StateNodeProtocol, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged) {
        stageSeed(state as! State, fields: fields, drops: &drops, into: &staged)
    }

    package func planDiff(erased state: any StateNodeProtocol, fields: Set<String>?, drops: inout ExtractionDrops, into staged: inout SyncTableStaged) -> [StatePatch] {
        planDiff(state as! State, fields: fields, drops: &drops, into: &staged)
    }
}

/// `SyncTablePerPlayerDiff`, with `State` erased, as `SyncTableBroadcastDiffing` is.
package protocol SyncTablePerPlayerDiffing: AnyObject {
    var kinds: [String: SyncTableFieldKind] { get }
    var fieldNames: [String] { get }
    func lastSentSnapshot(of name: String, for playerID: PlayerID) -> SnapshotValue?
    func lastSentSnapshot(for playerID: PlayerID) -> StateSnapshot?
    func clear(_ playerID: PlayerID)
    func apply(_ staged: SyncTablePerPlayerStaged)
    func planDiff(
        erased state: any StateNodeProtocol,
        for playerID: PlayerID,
        fields: Set<String>?,
        seedsAll: Bool,
        drops: inout ExtractionDrops,
        into staged: inout SyncTablePerPlayerStaged
    ) -> [StatePatch]
    func stageReseed(erased state: any StateNodeProtocol, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged)
    func stageSeedIfAbsent(erased state: any StateNodeProtocol, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged)
}

extension SyncTablePerPlayerDiff: SyncTablePerPlayerDiffing {
    package func planDiff(
        erased state: any StateNodeProtocol,
        for playerID: PlayerID,
        fields: Set<String>?,
        seedsAll: Bool,
        drops: inout ExtractionDrops,
        into staged: inout SyncTablePerPlayerStaged
    ) -> [StatePatch] {
        planDiff(state as! State, for: playerID, fields: fields, seedsAll: seedsAll, drops: &drops, into: &staged)
    }

    package func stageReseed(erased state: any StateNodeProtocol, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged) {
        stageReseed(state as! State, for: playerID, drops: &drops, into: &staged)
    }

    package func stageSeedIfAbsent(erased state: any StateNodeProtocol, for playerID: PlayerID, drops: inout ExtractionDrops, into staged: inout SyncTablePerPlayerStaged) {
        stageSeedIfAbsent(state as! State, for: playerID, drops: &drops, into: &staged)
    }
}
