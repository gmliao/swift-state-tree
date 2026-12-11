// Sources/SwiftStateTree/Sync/SyncEngine.swift

import Foundation
import SwiftStateTurns

/// Snapshot generation mode for controlling which fields are included in the snapshot.
public enum SnapshotMode: Sendable {
    /// Include all fields (default, for late join scenarios).
    case all
    
    /// Include only specified fields (for optimization).
    case include(Set<String>)
    
    /// Include only dirty fields (for dirty tracking optimization).
    case dirtyTracking(Set<String>)
    
    /// The field set the mode limits an extraction or a diff to (nil: every field).
    package var fields: Set<String>? {
        switch self {
        case .all:
            return nil
        case .include(let fields), .dirtyTracking(let fields):
            return fields
        }
    }
}

/// SyncEngine filters StateNode according to SyncPolicy and outputs StateSnapshot.
///
/// Manages cache for efficient diff computation:
/// - Broadcast cache: Shared across all players
/// - Per-player cache: Individual cache per player
///
/// See [DESIGN_RUNTIME.md](../../../DESIGN_RUNTIME.md) for detailed documentation.
public struct SyncEngine: Sendable {
    /// What a diff is computed against.
    ///
    /// - `cached`: the previous snapshot held in the engine's cache; the cache is updated afterwards.
    /// - `empty`: compares against an empty snapshot so every present field becomes a `.set`;
    ///   the cache is used only to emit `.delete` for top-level fields that disappeared from the
    ///   view since the previous sync (replacement semantics), and is then replaced by the current
    ///   snapshot. Used by the full-snapshot sync strategy.
    public enum DiffBaseline: Sendable {
        case cached
        case empty
    }

    /// Cache for broadcast snapshot (shared across all players)
    private var lastBroadcastSnapshot: StateSnapshot? {
        get {
            assert(!broadcastCacheRetired, "the broadcast cache is read while the typed tables hold last-sent")
            return caches.broadcastCacheStorage
        }
        set {
            assert(!broadcastCacheRetired, "the broadcast cache is written while the typed tables hold last-sent")
            caches.broadcastCacheStorage = newValue
        }
    }

    /// The owner diffs broadcast fields on the typed tables (`SyncTableBroadcastDiff`), which
    /// hold what clients were last sent. The broadcast cache then stays nil and must be neither
    /// read nor written: debug builds stop on either (step 2 note, section 4).
    package var broadcastCacheRetired: Bool {
        get { caches.broadcastCacheRetired }
        set { caches.broadcastCacheRetired = newValue }
    }
    
    /// Cache for per-player snapshots (individual cache per player)
    private var lastPerPlayerSnapshots: [PlayerID: StateSnapshot] {
        get {
            assert(!perPlayerCacheRetired, "the per-player cache is read while the per-player tables hold last-sent")
            return caches.perPlayerCacheStorage
        }
        set {
            assert(!perPlayerCacheRetired, "the per-player cache is written while the per-player tables hold last-sent")
            caches.perPlayerCacheStorage = newValue
        }
    }

    /// The owner diffs per-player fields on the typed per-player tables
    /// (`SyncTablePerPlayerDiff`, #514), which hold what each client was last sent. The per-player
    /// cache then stays empty and must be neither read nor written: debug builds stop on either.
    package var perPlayerCacheRetired: Bool {
        get { caches.perPlayerCacheRetired }
        set { caches.perPlayerCacheRetired = newValue }
    }
    
    /// Track which players have received firstSync signal
    /// This is separate from cache population to handle lateJoin scenarios:
    /// - lateJoinSnapshot populates cache but doesn't mark as firstSync received
    /// - First generateDiff after lateJoin will return firstSync signal

    /// The engine's state: every cache and flag it keeps between syncs. Plain data, so a turn
    /// machine can hold it; the layout below is configuration and isn't part of it.
    @PlainData
    package struct Caches: Sendable {
        var broadcastCacheStorage: StateSnapshot? = nil
        var broadcastCacheRetired: Bool = false
        var perPlayerCacheStorage: [PlayerID: StateSnapshot] = [:]
        var perPlayerCacheRetired: Bool = false
        var hasReceivedFirstSync: Set<PlayerID> = []
    }

    /// The engine's state (see `Caches`).
    package var caches = Caches()

    /// The atomic values of the state type this engine diffs: a value at one of its paths is
    /// replaced as a whole. Taken from the state type at construction, so every engine of a type
    /// diffs with the same table.
    package let atomicLayout: AtomicLayoutTable

    /// Cache updates computed by a sync plan, written by `applyStaged(_:)` in the commit.
    ///
    /// The `staged:` functions read the staged value first and the engine's cache second, and
    /// write only here, so a plan behaves exactly as if it had updated the caches in place, while a
    /// plan that is discarded (it threw) leaves the engine unchanged. Staging moves a value instead
    /// of assigning it; it copies no snapshot that the in-place update would not copy.
    package struct StagedCaches: Sendable {
        package var broadcast: StateSnapshot?
        package var perPlayer: [PlayerID: StateSnapshot] = [:]
        package var firstSyncReceived: Set<PlayerID> = []

        package init() {}
    }

    /// Writes the caches a plan staged (the commit of a sync phase).
    package mutating func applyStaged(_ staged: StagedCaches) {
        if let broadcast = staged.broadcast {
            lastBroadcastSnapshot = broadcast
        }
        assert(!broadcastCacheRetired || staged.broadcast == nil, "a broadcast cache is staged while the typed tables hold last-sent")
        assert(!perPlayerCacheRetired || staged.perPlayer.isEmpty, "a per-player cache is staged while the per-player tables hold last-sent")
        for (playerID, snapshot) in staged.perPlayer {
            lastPerPlayerSnapshots[playerID] = snapshot
        }
        caches.hasReceivedFirstSync.formUnion(staged.firstSyncReceived)
    }

    /// Whether `playerID` received its firstSync, counting marks staged by the current plan.
    package func hasReceivedFirstSync(_ playerID: PlayerID, staged: StagedCaches) -> Bool {
        caches.hasReceivedFirstSync.contains(playerID) || staged.firstSyncReceived.contains(playerID)
    }

    /// The cached broadcast snapshot (the re-evaluation shadow reads it for dropped fields).
    package var cachedBroadcastSnapshot: StateSnapshot? {
        lastBroadcastSnapshot
    }

    /// The cached per-player snapshot of `playerID` (the re-evaluation shadow).
    package func cachedPerPlayerSnapshot(_ playerID: PlayerID) -> StateSnapshot? {
        lastPerPlayerSnapshots[playerID]
    }

    /// The cached broadcast snapshot (tests).
    package var cachedBroadcastSnapshotForTesting: StateSnapshot? {
        caches.broadcastCacheStorage
    }

    /// The cached per-player snapshot of `playerID` (tests).
    package func cachedPerPlayerSnapshotForTesting(_ playerID: PlayerID) -> StateSnapshot? {
        caches.perPlayerCacheStorage[playerID]
    }

    /// Whether `playerID` is marked as having received its firstSync (tests).
    package func hasReceivedFirstSyncForTesting(_ playerID: PlayerID) -> Bool {
        caches.hasReceivedFirstSync.contains(playerID)
    }

    /// An engine for `State`, diffing with its `AtomicLayoutTable`.
    ///
    /// Precondition: `State` passes registration's type name row (#602); see
    /// `AtomicLayoutTable.forState(_:)`, which traps otherwise.
    public init<State: StateNodeProtocol>(for stateType: State.Type) {
        self.atomicLayout = AtomicLayoutTable.forState(stateType)
    }

    /// Generate a full snapshot for a specific player or broadcast fields only.
    ///
    /// Used for late join scenarios. For incremental updates, use `generateDiff(for:from:useDirtyTracking:)`.
    /// **Note:** Does not populate cache. Use `lateJoinSnapshot(for:from:)` to also populate cache.
    ///
    /// - Parameters:
    ///   - playerID: Player ID. If `nil`, only broadcast fields are included.
    ///   - state: The StateNode instance.
    ///   - mode: Snapshot generation mode. Default is `.all`.
    /// - Returns: A `StateSnapshot` containing filtered fields based on sync policies.
    /// - Throws: `SyncError` if value conversion fails.
    public func snapshot<State: StateNodeProtocol>(
        for playerID: PlayerID? = nil,
        from state: State,
        mode: SnapshotMode = .all
    ) throws -> StateSnapshot {
        return try state.snapshot(for: playerID, dirtyFields: mode.fields)
    }
    
    /// Generate a full snapshot and merge into an existing container.
    ///
    /// Allows reusing a `StateSnapshot` container to avoid repeated allocations.
    ///
    /// - Parameters:
    ///   - playerID: Player ID. If `nil`, only broadcast fields are included.
    ///   - state: The StateNode instance.
    ///   - into: Container to reuse. Values will be merged (overwriting existing values).
    ///   - mode: Snapshot generation mode. Default is `.all`.
    /// - Returns: The same container with merged values.
    /// - Throws: `SyncError` if value conversion fails.
    public func snapshot<State: StateNodeProtocol>(
        for playerID: PlayerID?,
        from state: State,
        into container: inout StateSnapshot,
        mode: SnapshotMode = .all
    ) throws -> StateSnapshot {
        let newSnapshot = try state.snapshot(for: playerID, dirtyFields: mode.fields)
        container.merge(newSnapshot, overwrite: true)
        return container
    }
    
    // MARK: - Snapshot Extraction
    
    /// Extract broadcast fields snapshot (shared across all players).
    ///
    /// **Important:** Extract once and reuse for all players to reduce serialization overhead.
    ///
    /// - Parameters:
    ///   - state: The StateNode instance.
    ///   - mode: Snapshot generation mode. Default is `.all`.
    /// - Returns: A `StateSnapshot` containing only broadcast fields.
    /// - Throws: `SyncError` if value conversion fails.
    public func extractBroadcastSnapshot<State: StateNodeProtocol>(
        from state: State,
        mode: SnapshotMode = .all
    ) throws -> StateSnapshot {
        return try state.broadcastSnapshot(dirtyFields: mode.fields)
    }
    
    /// Extract per-player fields snapshot (differs per player).
    ///
    /// Must be called separately for each player. Excludes broadcast and serverOnly fields.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - state: The StateNode instance.
    ///   - mode: Snapshot generation mode. Default is `.all`.
    /// - Returns: A `StateSnapshot` containing only per-player fields for the specified player.
    /// - Throws: `SyncError` if value conversion fails.
    public func extractPerPlayerSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        mode: SnapshotMode = .all
    ) throws -> StateSnapshot {
        // Generate full snapshot for the player (with mode if provided)
        let fullSnapshot = try state.snapshot(for: playerID, dirtyFields: mode.fields)
        
        // Get sync field definitions to identify per-player fields
        let syncFields = state.getSyncFields()
        let perPlayerFieldNames = Set(
            syncFields.filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }
                .map { $0.name }
        )
        
        // Filter to only include per-player fields
        var perPlayerValues: [String: SnapshotValue] = [:]
        for (key, value) in fullSnapshot.values where perPlayerFieldNames.contains(key) {
            perPlayerValues[key] = value
        }
        
        return StateSnapshot(values: perPlayerValues)
    }
    
    /// Extract using state.snapshotForSync (one tree walk for broadcast + all per-player).
    ///
    /// Calls the state's snapshotForSync (macro-generated or hand-written), which does one pass
    /// over root fields and fills both broadcast and per-player snapshots.
    ///
    /// **Performance**: One tree walk instead of 1 broadcast + N per-player extractions (1+N tree walks).
    ///
    /// - Parameters:
    ///   - state: The StateNode instance (must have snapshotForSync implementation).
    ///   - playerIDs: All player IDs that need per-player snapshots.
    ///   - mode: Snapshot mode (e.g. `.all` or `.dirtyTracking(dirtyFields)`).
    /// - Returns: (broadcastSnapshot, perPlayerSnapshotByPlayerID).
    /// - Throws: `SyncError` if value conversion fails.
    public func extractWithSnapshotForSync<State: StateNodeProtocol>(
        from state: State,
        playerIDs: [PlayerID],
        mode: SnapshotMode = .all
    ) throws -> (broadcast: StateSnapshot, perPlayer: [PlayerID: StateSnapshot]) {
        return try state.snapshotForSync(playerIDs: playerIDs, dirtyFields: mode.fields)
    }
    
    // MARK: - Snapshot Comparison
    
    /// Compare two snapshots and generate patches.
    private func compareSnapshots(
        from oldSnapshot: StateSnapshot,
        to newSnapshot: StateSnapshot,
        onlyPaths: Set<String>? = nil
    ) -> [StatePatch] {
        compareSnapshots(
            from: oldSnapshot,
            to: newSnapshot,
            onlyPaths: onlyPaths,
            dirtyFields: nil
        )
    }
    
    /// Compare two snapshots and generate patches (with dirty tracking support).
    ///
    /// When `dirtyFields` is provided, only dirty fields are compared.
    private func compareSnapshots(
        from oldSnapshot: StateSnapshot,
        to newSnapshot: StateSnapshot,
        onlyPaths: Set<String>? = nil,
        dirtyFields: Set<String>?
    ) -> [StatePatch] {
        let patches = compareSnapshotsUnfaulted(from: oldSnapshot, to: newSnapshot, onlyPaths: onlyPaths, dirtyFields: dirtyFields)
        #if DEBUG
        if let fault = SyncEngineDiffFaultForTesting.current {
            return fault(oldSnapshot, patches)
        }
        #endif
        return patches
    }

    private func compareSnapshotsUnfaulted(
        from oldSnapshot: StateSnapshot,
        to newSnapshot: StateSnapshot,
        onlyPaths: Set<String>?,
        dirtyFields: Set<String>?
    ) -> [StatePatch] {
        var patches: [StatePatch] = []
        // Get all keys from both snapshots to detect additions, deletions, and changes
        let allKeys = Set(oldSnapshot.values.keys).union(Set(newSnapshot.values.keys))
        
        for key in allKeys {
            let path = "/\(key)"
            
            // Filter by onlyPaths if specified
            guard Self.diffConsidersTopLevelKey(key, onlyPaths: onlyPaths) else {
                continue
            }
            
            let oldValue = oldSnapshot.values[key]
            let newValue = newSnapshot.values[key]
            
            if let oldValue = oldValue, let newValue = newValue {
                // Both exist - compare recursively
                // If dirtyFields is provided, only compare if this field is dirty
                if let dirtyFields = dirtyFields {
                    if dirtyFields.contains(key) {
                        patches.append(contentsOf: Self.compareSnapshotValues(
                            from: oldValue,
                            to: newValue,
                            basePath: path,
                            layout: atomicLayout.root?.child(key),
                            onlyPaths: onlyPaths
                        ))
                    }
                    // If not dirty, skip comparison (assume unchanged)
                } else {
                    // No dirty tracking - compare all fields
                    patches.append(contentsOf: Self.compareSnapshotValues(
                        from: oldValue,
                        to: newValue,
                        basePath: path,
                        layout: atomicLayout.root?.child(key),
                        onlyPaths: onlyPaths
                    ))
                }
            } else if oldValue != nil && newValue == nil {
                // Deleted: field exists in old but not in new
                // If dirtyFields is provided, only consider it a delete if the field is dirty
                if let dirtyFields = dirtyFields {
                    if dirtyFields.contains(key) {
                        patches.append(StatePatch(path: path, operation: .delete))
                    }
                    // If not dirty, skip (assume unchanged, not deleted)
                } else {
                    // No dirty tracking - treat as delete
                    patches.append(StatePatch(path: path, operation: .delete))
                }
            } else if oldValue == nil, let newValue = newValue {
                // Added: field exists in new but not in old
                // If dirtyFields is provided, only add if field is dirty
                if let dirtyFields = dirtyFields {
                    if dirtyFields.contains(key) {
                        patches.append(StatePatch(path: path, operation: .set(newValue)))
                    }
                    // If not dirty, skip (shouldn't happen, but safe to skip)
                } else {
                    // No dirty tracking - treat as add
                    patches.append(StatePatch(path: path, operation: .set(newValue)))
                }
            }
        }
        
        return patches
    }
    
    /// Recursively compare two SnapshotValues and generate patches.
    ///
    /// Arrays are treated as atomic values (whole array replacement). `layout` is this value's
    /// position in the atomic layout table (`nil` when no atomic value is at or below it).
    private static func compareSnapshotValues(
        from oldValue: SnapshotValue,
        to newValue: SnapshotValue,
        basePath: String,
        layout: AtomicLayoutTable.Node?,
        onlyPaths: Set<String>? = nil
    ) -> [StatePatch] {
        var patches: [StatePatch] = []
        
        // If values are equal, no change. NaN equals NaN here: an unchanged NaN is not a change,
        // whether or not the field was marked dirty (live and replay mark different fields).
        // 0.0 and -0.0 are equal too, so a change from one to the other sends no patch.
        if SnapshotValue.sameValue(oldValue, newValue) {
            return patches
        }
        
        // Handle different types or changed values
        switch (oldValue, newValue) {
        case (.object(let oldObj), .object(let newObj)):
            // A declared atomic value (`AtomicSnapshotValue`) is replaced as a whole
            if layout?.isAtomic == true {
                // Treat as atomic: update the whole object
                if !SnapshotValue.sameFields(oldObj, newObj) {
                    patches.append(StatePatch(path: basePath, operation: .set(newValue)))
                }
                return patches
            }
            
            // Compare objects recursively - check all keys from both objects
            let allKeys = Set(oldObj.keys).union(Set(newObj.keys))
            
            for key in allKeys {
                let path = "\(basePath)/\(Self.escapeJsonPointer(key))"
                
                // Filter by onlyPaths if specified
                if let onlyPaths = onlyPaths, !Self.anyPathMatches(path, in: onlyPaths) {
                    continue
                }
                
                let oldVal = oldObj[key]
                let newVal = newObj[key]
                
                if let oldVal = oldVal, let newVal = newVal {
                    // Both exist - recurse to compare nested values
                    patches.append(contentsOf: Self.compareSnapshotValues(
                        from: oldVal,
                        to: newVal,
                        basePath: path,
                        layout: layout?.child(key),
                        onlyPaths: onlyPaths
                    ))
                } else if oldVal != nil && newVal == nil {
                    // Deleted
                    patches.append(StatePatch(path: path, operation: .delete))
                } else if oldVal == nil, let newVal = newVal {
                    // Added
                    patches.append(StatePatch(path: path, operation: .set(newVal)))
                }
            }
            
        case (.array(let oldArr), .array(let newArr)):
            // For arrays, treat as a whole value change for simplicity
            // More sophisticated diffing (e.g., element-by-element) can be added later
            if !SnapshotValue.sameValue(.array(oldArr), .array(newArr)) {
                patches.append(StatePatch(path: basePath, operation: .set(newValue)))
            }
            
        default:
            // Different types or primitive value changed
            patches.append(StatePatch(path: basePath, operation: .set(newValue)))
        }
        
        return patches
    }
    
    /// Merge a dirty-tracking extraction into the cached snapshot it was diffed against. A dirty
    /// field present in `current` takes its new value; a dirty field absent from it (removed, or
    /// hidden from this player by its sync policy, this cycle) leaves the cache, as the diff
    /// deleted it from the client. Kept, a stale value would make the next diff send a second
    /// delete, or send nothing when the field comes back with the value it had before.
    ///
    /// Only fields the diff considered leave: with `onlyPaths`, a field outside them was not
    /// deleted from the client, so it stays cached and a later diff still sends its delete.
    static func mergeDirtyFields(
        of current: StateSnapshot,
        dirtyFields: Set<String>,
        onlyPaths: Set<String>?,
        into cached: inout StateSnapshot
    ) {
        for (key, value) in current.values {
            cached.values[key] = value
        }
        for key in dirtyFields where current.values[key] == nil && diffConsidersTopLevelKey(key, onlyPaths: onlyPaths) {
            cached.values.removeValue(forKey: key)
        }
    }

    /// Whether a diff limited to `onlyPaths` compares the top-level field `key`: nil means every
    /// field; otherwise `/key` is listed, or lies under a listed path.
    static func diffConsidersTopLevelKey(_ key: String, onlyPaths: Set<String>?) -> Bool {
        guard let onlyPaths else { return true }
        let path = "/\(key)"
        return onlyPaths.contains(path) || onlyPaths.contains { path.hasPrefix($0 + "/") }
    }

    /// Today's diff of one value (`compareSnapshotValues`, every path considered), for the typed
    /// sync diff: it diffs a changed typed value by this, so its patches are today's.
    package static func diffSnapshotValues(
        from oldValue: SnapshotValue,
        to newValue: SnapshotValue,
        basePath: String,
        layout: AtomicLayoutTable.Node?
    ) -> [StatePatch] {
        compareSnapshotValues(from: oldValue, to: newValue, basePath: basePath, layout: layout)
    }

    /// `escapeJsonPointer`, for the typed sync diff's paths.
    package static func escapedPathComponent(_ key: String) -> String {
        escapeJsonPointer(key)
    }

    /// Escape a key for JSON Pointer format (RFC 6901).
    /// Short-circuit when key contains no special chars to avoid allocating strings for common keys (x, y, players, etc.).
    private static func escapeJsonPointer(_ key: String) -> String {
        if !key.contains("~"), !key.contains("/") { return key }
        return key.replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }
    
    /// Check if a path matches any path in the onlyPaths set (including prefix matches).
    private static func anyPathMatches(_ path: String, in onlyPaths: Set<String>) -> Bool {
        for allowedPath in onlyPaths {
            if path == allowedPath || path.hasPrefix(allowedPath + "/") {
                return true
            }
        }
        return false
    }
    
    /// Build `.delete` patches for top-level keys present in `cached` but absent from `current`.
    ///
    /// Used by the `.empty` diff baseline (full-snapshot sync strategy) to give the client-view
    /// equivalence that delta mode gets naturally from comparing against the real previous
    /// snapshot: a top-level field that disappears from a recipient's view (e.g. a conditional
    /// per-player field losing its value) must still produce an explicit delete, not silence.
    /// Keys are sorted for deterministic patch ordering. Respects `onlyPaths` the same way
    /// `compareSnapshots` does.
    private func deletePatchesForVanishedTopLevelKeys(
        cached: StateSnapshot?,
        current: StateSnapshot,
        onlyPaths: Set<String>?
    ) -> [StatePatch] {
        guard let cached else { return [] }
        let vanishedKeys = Set(cached.values.keys).subtracting(current.values.keys)
        guard !vanishedKeys.isEmpty else { return [] }

        var deletes: [StatePatch] = []
        for key in vanishedKeys.sorted() {
            let path = "/\(key)"
            if let onlyPaths = onlyPaths, !onlyPaths.contains(path) && !Self.anyPathMatches(path, in: onlyPaths) {
                continue
            }
            deletes.append(StatePatch(path: path, operation: .delete))
        }
        return deletes
    }

    // MARK: - Diff Computation
    
    /// Compute broadcast diff (shared across all players).
    ///
    /// Returns empty array on first call (cache population).
    private mutating func computeBroadcastDiff<State: StateNodeProtocol>(
        from state: State,
        onlyPaths: Set<String>?,
        mode: SnapshotMode = .all
    ) throws -> [StatePatch] {
        // Check if we have cached broadcast snapshot
        guard let lastBroadcast = lastBroadcastSnapshot else {
            // First time: always seed cache with a full snapshot to avoid missing fields when using dirty tracking
            // We extract full snapshot directly instead of extracting partial snapshot first to avoid redundant work
            lastBroadcastSnapshot = try extractBroadcastSnapshot(from: state, mode: .all)
            return []
        }
        
        // Generate current broadcast snapshot (using specified mode)
        let currentBroadcast = try extractBroadcastSnapshot(from: state, mode: mode)
        
        // Compare and generate patches (with mode if provided)
        let patches = compareSnapshots(
            from: lastBroadcast,
            to: currentBroadcast,
            onlyPaths: onlyPaths,
            dirtyFields: mode.fields
        )
        
        // Update cache by merging dirty fields into existing cache
        // This avoids generating a full snapshot when using dirty tracking
        if case .dirtyTracking(let dirtyFields) = mode, !dirtyFields.isEmpty, var cachedSnapshot = lastBroadcastSnapshot {
            // Merge only dirty fields into cached snapshot (more efficient than regenerating full snapshot)
            Self.mergeDirtyFields(of: currentBroadcast, dirtyFields: dirtyFields, onlyPaths: onlyPaths, into: &cachedSnapshot)
            lastBroadcastSnapshot = cachedSnapshot
        } else {
            // No dirty tracking or no cache, update cache with current snapshot
            lastBroadcastSnapshot = currentBroadcast
        }
        
        return patches
    }
    
    /// Compute per-player diff (individual for each player).
    ///
    /// Returns empty array on first call (cache population).
    private mutating func computePerPlayerDiff<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        onlyPaths: Set<String>?,
        mode: SnapshotMode = .all
    ) throws -> [StatePatch] {
        // ... implementation unchanged ...
        // If only broadcast fields are dirty, we can skip per-player diff when cache exists
        if case .dirtyTracking(let dirtyFields) = mode, dirtyFields.isEmpty, lastPerPlayerSnapshots[playerID] != nil {
            return []
        }
        
        // Check if we have cached per-player snapshot
        guard let lastPerPlayer = lastPerPlayerSnapshots[playerID] else {
            // First time: always seed cache with a full snapshot to avoid missing fields when using dirty tracking
            // We extract full snapshot directly instead of extracting partial snapshot first to avoid redundant work
            lastPerPlayerSnapshots[playerID] = try extractPerPlayerSnapshot(for: playerID, from: state, mode: .all)
            return []
        }
        
        // Generate current per-player snapshot (using specified mode)
        let currentPerPlayer = try extractPerPlayerSnapshot(for: playerID, from: state, mode: mode)
        
        // Compare and generate patches (with mode if provided)
        let patches = compareSnapshots(
            from: lastPerPlayer,
            to: currentPerPlayer,
            onlyPaths: onlyPaths,
            dirtyFields: mode.fields
        )
        
        // Update cache by merging dirty fields into existing cache
        // This avoids generating a full snapshot when using dirty tracking
        if case .dirtyTracking(let dirtyFields) = mode, !dirtyFields.isEmpty, var cachedSnapshot = lastPerPlayerSnapshots[playerID] {
            // Merge only dirty fields into cached snapshot (more efficient than regenerating full snapshot)
            Self.mergeDirtyFields(of: currentPerPlayer, dirtyFields: dirtyFields, onlyPaths: onlyPaths, into: &cachedSnapshot)
            lastPerPlayerSnapshots[playerID] = cachedSnapshot
        } else {
            // No dirty tracking or no cache, update cache with current snapshot
            lastPerPlayerSnapshots[playerID] = currentPerPlayer
        }
        
        return patches
    }
    
    /// Compute diff between two arbitrary snapshots.
    ///
    /// Used for generating initial state patches (diff from empty) or manual diffing.
    public func computeDiff(
        from oldSnapshot: StateSnapshot,
        to newSnapshot: StateSnapshot,
        onlyPaths: Set<String>? = nil
    ) -> [StatePatch] {
        compareSnapshots(
            from: oldSnapshot,
            to: newSnapshot,
            onlyPaths: onlyPaths
        )
    }
    
    /// The broadcast patches of one sync, ready to be merged with each recipient's per-player
    /// patches (`mergePatches(_:_:)`): built once per sync, not once per recipient (#392).
    ///
    /// No path is built until a recipient has per-player patches. When every broadcast patch
    /// carries a split of one hasher, the duplicates are found by split identity
    /// (`PatchSplit.pathIdentity`), which for the splits of one hasher is `String` equality on
    /// the paths; otherwise by the paths. The path index is built on the first merge with
    /// per-player patches and shared by the recipients after it. Used by one sync, on one task.
    package final class BroadcastMergeIndex {
        /// A patch's identity for the duplicate check: all of one list are of one case.
        private enum Key: Hashable {
            case split(PatchSplit.PathIdentity)
            case path(String)
        }

        /// The broadcast patches, the first at each path kept (`String` equality).
        package let patches: [StatePatch]
        /// Each kept patch's path → its position in `patches`, once a merge has needed it.
        private var pathPositions: [String: Int]?

        package init(_ broadcast: [StatePatch]) {
            var patches: [StatePatch] = []
            var seen = Set<Key>(minimumCapacity: broadcast.count)
            patches.reserveCapacity(broadcast.count)
            // A string-only patch, or splits of two hashers, could share a path across the two
            // kinds of key: then every patch is keyed by its path.
            let first = broadcast.first?.split
            let bySplit = first.map { first in
                broadcast.allSatisfy { patch in patch.split.map(first.hasOwner(of:)) ?? false }
            } ?? false
            for patch in broadcast {
                let key: Key = bySplit ? .split(patch.split!.pathIdentity) : .path(patch.path)
                if seen.insert(key).inserted { patches.append(patch) }
            }
            self.patches = patches
            #if DEBUG
            // The split identity keeps the patches `String` equality on the paths keeps.
            var seenPaths = Set<String>()
            let byPath = broadcast.filter { seenPaths.insert($0.debugRebuiltPath).inserted }
            assert(
                byPath.count == patches.count
                    && zip(byPath, patches).allSatisfy { $0.debugRebuiltPath.utf8.elementsEqual($1.debugRebuiltPath.utf8) },
                "the broadcast merge index's duplicates aren't String equality's"
            )
            #endif
        }

        /// Each kept patch's path → its position in `patches`, built on first use.
        fileprivate var positions: [String: Int] {
            if let pathPositions { return pathPositions }
            var built = [String: Int](minimumCapacity: patches.count)
            for (index, patch) in patches.enumerated() {
                let path = patch.path
                if built[path] == nil { built[path] = index }
            }
            pathPositions = built
            return built
        }

        /// Whether a merge has built the path index (tests).
        package var hasPathPositionsForTesting: Bool { pathPositions != nil }
    }

    /// Merge broadcast and per-player patches (per-player takes precedence).
    package func mergePatches(
        _ broadcast: [StatePatch],
        _ perPlayer: [StatePatch]
    ) -> [StatePatch] {
        mergePatches(BroadcastMergeIndex(broadcast), perPlayer)
    }

    /// Merge one sync's broadcast patches with a recipient's per-player patches, with `String`
    /// equality on paths: broadcast duplicates keep the first; a per-player patch replaces the
    /// first patch at its path, broadcast or an earlier per-player one, in place; a new path is
    /// appended in order.
    package func mergePatches(
        _ broadcast: BroadcastMergeIndex,
        _ perPlayer: [StatePatch]
    ) -> [StatePatch] {
        guard !perPlayer.isEmpty else { return broadcast.patches }
        var merged = broadcast.patches
        // This recipient's per-player paths added so far → their positions in `merged`.
        var added: [String: Int] = [:]
        for patch in perPlayer {
            let path = patch.path
            if let index = broadcast.positions[path] ?? added[path] {
                merged[index] = patch
            } else {
                added[path] = merged.count
                merged.append(patch)
            }
        }
        return merged
    }
    
    // MARK: - Diff Computation with Pre-extracted Snapshots
    
    /// Compute broadcast diff using pre-extracted snapshot.
    ///
    /// This method is useful when you've already extracted a broadcast snapshot
    /// and want to compute the diff without re-extracting. The snapshot should
    /// be extracted using `extractBroadcastSnapshot(from:mode:)` with the same mode.
    ///
    /// - Parameters:
    ///   - currentBroadcast: Pre-extracted broadcast snapshot.
    ///   - onlyPaths: Optional set of paths to limit diff calculation (JSON Pointer format).
    ///   - mode: Snapshot generation mode. Should match the mode used to extract the snapshot.
    ///   - baseline: What to compute the diff against. Default is `.cached`.
    /// - Returns: Array of patches representing the changes.
    public mutating func computeBroadcastDiffFromSnapshot(
        currentBroadcast: StateSnapshot,
        onlyPaths: Set<String>? = nil,
        mode: SnapshotMode = .all,
        baseline: DiffBaseline = .cached
    ) -> [StatePatch] {
        var staged = StagedCaches()
        let patches = computeBroadcastDiffFromSnapshot(
            currentBroadcast: currentBroadcast,
            onlyPaths: onlyPaths,
            mode: mode,
            baseline: baseline,
            staged: &staged
        )
        applyStaged(staged)
        return patches
    }

    /// `computeBroadcastDiffFromSnapshot`, with the cache update written to `staged`.
    package func computeBroadcastDiffFromSnapshot(
        currentBroadcast: StateSnapshot,
        onlyPaths: Set<String>? = nil,
        mode: SnapshotMode = .all,
        baseline: DiffBaseline = .cached,
        staged: inout StagedCaches
    ) -> [StatePatch] {
        let cached = staged.broadcast ?? lastBroadcastSnapshot
        if case .empty = baseline {
            let sets = compareSnapshots(from: StateSnapshot(values: [:]), to: currentBroadcast, onlyPaths: onlyPaths, dirtyFields: nil)
            let deletes = deletePatchesForVanishedTopLevelKeys(
                cached: cached,
                current: currentBroadcast,
                onlyPaths: onlyPaths
            )
            // Replacement semantics: the cache holds exactly the current view, never merged with
            // the previous one, so the next `.empty` call detects exactly what vanished this time.
            staged.broadcast = currentBroadcast
            return sets + deletes
        }

        // Check if we have cached broadcast snapshot
        guard var cachedSnapshot = cached else {
            // First time: seed the cache with the provided snapshot, which must hold every
            // broadcast field: a seed missing a field would make the next diff send it as new.
            // The adapter extracts every field for a plan that seeds (`planSyncPhase`, #954 5c),
            // as the replay verifier does.
            staged.broadcast = currentBroadcast
            return []
        }

        // Compare and generate patches
        let patches = compareSnapshots(
            from: cachedSnapshot,
            to: currentBroadcast,
            onlyPaths: onlyPaths,
            dirtyFields: mode.fields
        )

        // Update cache by merging dirty fields into existing cache
        if case .dirtyTracking(let dirtyFields) = mode, !dirtyFields.isEmpty {
            // Merge only dirty fields into cached snapshot
            Self.mergeDirtyFields(of: currentBroadcast, dirtyFields: dirtyFields, onlyPaths: onlyPaths, into: &cachedSnapshot)
            staged.broadcast = cachedSnapshot
        } else {
            // No dirty tracking, update cache with current snapshot
            staged.broadcast = currentBroadcast
        }

        return patches
    }

    /// Compute per-player diff using pre-extracted snapshot.
    private mutating func computePerPlayerDiffFromSnapshot(
        for playerID: PlayerID,
        currentPerPlayer: StateSnapshot,
        onlyPaths: Set<String>?,
        mode: SnapshotMode = .all,
        baseline: DiffBaseline = .cached
    ) -> [StatePatch] {
        var staged = StagedCaches()
        let patches = computePerPlayerDiffFromSnapshot(
            for: playerID,
            currentPerPlayer: currentPerPlayer,
            onlyPaths: onlyPaths,
            mode: mode,
            baseline: baseline,
            staged: &staged
        )
        applyStaged(staged)
        return patches
    }

    /// `computePerPlayerDiffFromSnapshot`, with the cache update written to `staged`.
    private func computePerPlayerDiffFromSnapshot(
        for playerID: PlayerID,
        currentPerPlayer: StateSnapshot,
        onlyPaths: Set<String>?,
        mode: SnapshotMode = .all,
        baseline: DiffBaseline = .cached,
        staged: inout StagedCaches
    ) -> [StatePatch] {
        let cached = staged.perPlayer[playerID] ?? lastPerPlayerSnapshots[playerID]
        if case .empty = baseline {
            let sets = compareSnapshots(from: StateSnapshot(values: [:]), to: currentPerPlayer, onlyPaths: onlyPaths, dirtyFields: nil)
            let deletes = deletePatchesForVanishedTopLevelKeys(
                cached: cached,
                current: currentPerPlayer,
                onlyPaths: onlyPaths
            )
            // Replacement semantics: the cache holds exactly the current view, never merged with
            // the previous one, so the next `.empty` call detects exactly what vanished this time.
            staged.perPlayer[playerID] = currentPerPlayer
            return sets + deletes
        }

        // If only broadcast fields are dirty, we can skip per-player diff when cache exists
        if case .dirtyTracking(let dirtyFields) = mode, dirtyFields.isEmpty, cached != nil {
            return []
        }

        // Check if we have cached per-player snapshot
        guard var cachedSnapshot = cached else {
            // First time: seed cache with the provided snapshot
            staged.perPlayer[playerID] = currentPerPlayer
            return []
        }

        // Compare and generate patches
        let patches = compareSnapshots(
            from: cachedSnapshot,
            to: currentPerPlayer,
            onlyPaths: onlyPaths,
            dirtyFields: mode.fields
        )

        // Update cache by merging dirty fields into existing cache
        if case .dirtyTracking(let dirtyFields) = mode, !dirtyFields.isEmpty {
            // Merge only dirty fields into cached snapshot
            Self.mergeDirtyFields(of: currentPerPlayer, dirtyFields: dirtyFields, onlyPaths: onlyPaths, into: &cachedSnapshot)
            staged.perPlayer[playerID] = cachedSnapshot
        } else {
            // No dirty tracking, update cache with current snapshot
            staged.perPlayer[playerID] = currentPerPlayer
        }

        return patches
    }

    // MARK: - Main Diff Generation
    
    /// Generate a diff update using pre-extracted snapshots with automatic dirty tracking.
    ///
    /// Allows locking state, extracting snapshots, unlocking, then computing diff.
    /// Ensures broadcast and per-player diffs use the same state version.
    ///
    /// **Automatic Dirty Tracking**: If `state.isDirty()` is `true`,
    /// automatically splits dirty fields into broadcast and per-player modes for optimization.
    /// This matches the behavior of `generateDiff(for:from:useDirtyTracking:)`.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - broadcastSnapshot: Pre-extracted broadcast snapshot (shared across all players).
    ///   - perPlayerSnapshot: Pre-extracted per-player snapshot (specific to this player).
    ///   - onlyPaths: Optional set of paths to limit diff calculation (JSON Pointer format).
    ///   - state: State for automatic dirty tracking. If dirty, automatically
    ///            splits dirty fields into broadcast and per-player modes.
    /// - Returns: `.firstSync([StatePatch])` on first call, `.diff([StatePatch])` with changes, or `.noChange`.
    /// - Throws: `SyncError` if value conversion fails.
    public mutating func generateDiffFromSnapshots<State: StateNodeProtocol>(
        for playerID: PlayerID,
        broadcastSnapshot: StateSnapshot,
        perPlayerSnapshot: StateSnapshot,
        onlyPaths: Set<String>? = nil,
        state: State
    ) throws -> StateUpdate {
        // Check if this is the first sync for this player
        // This is separate from cache check to handle lateJoin scenarios
        let isFirstSyncForPlayer = !caches.hasReceivedFirstSync.contains(playerID)
        
        // Automatically handle dirty tracking
        let broadcastMode: SnapshotMode
        let perPlayerMode: SnapshotMode
        
        if state.isDirty() {
            // Automatically use dirty tracking mode (same logic as generateDiff)
            let dirtyFields = state.getDirtyFields()
            let syncFields = state.getSyncFields()
            let broadcastFieldNames = Set(syncFields.filter { $0.policyType == .broadcast }.map { $0.name })
            let perPlayerFieldNames = Set(syncFields.filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }.map { $0.name })
            
            let broadcastFields = dirtyFields.intersection(broadcastFieldNames)
            let perPlayerFields = dirtyFields.intersection(perPlayerFieldNames)
            
            broadcastMode = broadcastFields.isEmpty ? .all : .dirtyTracking(broadcastFields)
            perPlayerMode = perPlayerFields.isEmpty ? .all : .dirtyTracking(perPlayerFields)
        } else {
            // No state provided or state is not dirty, use .all
            broadcastMode = .all
            perPlayerMode = .all
        }
        
        // Compute broadcast diff using pre-extracted snapshot
        let broadcastDiff = computeBroadcastDiffFromSnapshot(
            currentBroadcast: broadcastSnapshot,
            onlyPaths: onlyPaths,
            mode: broadcastMode
        )
        
        // Compute per-player diff using pre-extracted snapshot
        let perPlayerDiff = computePerPlayerDiffFromSnapshot(
            for: playerID,
            currentPerPlayer: perPlayerSnapshot,
            onlyPaths: onlyPaths,
            mode: perPlayerMode
        )
        
        // Merge patches (per-player takes precedence)
        let mergedPatches = mergePatches(broadcastDiff, perPlayerDiff)
        
        // Now that cache is populated, we can safely return firstSync signal
        if isFirstSyncForPlayer {
            caches.hasReceivedFirstSync.insert(playerID)  // Mark as received
            return .firstSync(mergedPatches)
        }
        
        // Return result
        if mergedPatches.isEmpty {
            return .noChange
        } else {
            return .diff(mergedPatches)
        }
    }

    /// Generate a player update using a precomputed broadcast diff.
    ///
    /// This is useful when broadcasting the same broadcast diff to multiple players in a single sync cycle.
    /// It avoids re-computing (and re-applying) broadcast cache updates per player, while still computing
    /// per-player diffs and maintaining firstSync semantics per player.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - broadcastDiff: Precomputed broadcast patches (same for all players).
    ///   - perPlayerSnapshot: Pre-extracted per-player snapshot for this player.
    ///   - perPlayerMode: Snapshot mode used to extract perPlayerSnapshot (for dirty tracking).
    ///   - onlyPaths: Optional set of paths to limit diff calculation (JSON Pointer format).
    ///   - baseline: What to compute the diff against. Default is `.cached`.
    /// - Returns: `.firstSync([StatePatch])` on first call, `.diff([StatePatch])` with changes, or `.noChange`.
    package mutating func generateUpdateFromBroadcastDiff(
        for playerID: PlayerID,
        broadcastDiff: [StatePatch],
        perPlayerSnapshot: StateSnapshot,
        perPlayerMode: SnapshotMode = .all,
        onlyPaths: Set<String>? = nil,
        baseline: DiffBaseline = .cached
    ) -> StateUpdate {
        var staged = StagedCaches()
        let update = generateUpdateFromBroadcastDiff(
            for: playerID,
            broadcastDiff: broadcastDiff,
            perPlayerSnapshot: perPlayerSnapshot,
            perPlayerMode: perPlayerMode,
            onlyPaths: onlyPaths,
            baseline: baseline,
            staged: &staged
        )
        applyStaged(staged)
        return update
    }

    /// `generateUpdateFromBroadcastDiff`, with the cache and firstSync updates written to `staged`.
    package func generateUpdateFromBroadcastDiff(
        for playerID: PlayerID,
        broadcastDiff: [StatePatch],
        perPlayerSnapshot: StateSnapshot,
        perPlayerMode: SnapshotMode = .all,
        onlyPaths: Set<String>? = nil,
        baseline: DiffBaseline = .cached,
        staged: inout StagedCaches
    ) -> StateUpdate {
        let isFirstSyncForPlayer = !caches.hasReceivedFirstSync.contains(playerID)
            && !staged.firstSyncReceived.contains(playerID)

        let perPlayerDiff = computePerPlayerDiffFromSnapshot(
            for: playerID,
            currentPerPlayer: perPlayerSnapshot,
            onlyPaths: onlyPaths,
            mode: perPlayerMode,
            baseline: baseline,
            staged: &staged
        )

        let mergedPatches = mergePatches(broadcastDiff, perPlayerDiff)

        if isFirstSyncForPlayer {
            staged.firstSyncReceived.insert(playerID)
            return .firstSync(mergedPatches)
        }

        if mergedPatches.isEmpty {
            return .noChange
        } else {
            return .diff(mergedPatches)
        }
    }

    /// `generateUpdateFromBroadcastDiff` with the player's per-player patches already computed
    /// (the per-player tables, #514): the firstSync mark and the merge as there.
    package func updateFromBroadcastDiff(
        for playerID: PlayerID,
        broadcastDiff: BroadcastMergeIndex,
        perPlayerDiff: [StatePatch],
        staged: inout StagedCaches
    ) -> StateUpdate {
        let isFirstSyncForPlayer = !caches.hasReceivedFirstSync.contains(playerID)
            && !staged.firstSyncReceived.contains(playerID)
        let mergedPatches = mergePatches(broadcastDiff, perPlayerDiff)
        if isFirstSyncForPlayer {
            staged.firstSyncReceived.insert(playerID)
            return .firstSync(mergedPatches)
        }
        return mergedPatches.isEmpty ? .noChange : .diff(mergedPatches)
    }

    /// Generate a per-player-only update using a pre-extracted per-player snapshot.
    ///
    /// Use this when broadcast patches are sent separately.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - perPlayerSnapshot: Pre-extracted per-player snapshot for this player.
    ///   - perPlayerMode: Snapshot mode used to extract perPlayerSnapshot (for dirty tracking).
    ///   - onlyPaths: Optional set of paths to limit diff calculation (JSON Pointer format).
    ///   - baseline: What to compute the diff against. Default is `.cached`.
    /// - Returns: `.diff([StatePatch])` with changes, or `.noChange` if none.
    package mutating func generatePerPlayerUpdateFromSnapshot(
        for playerID: PlayerID,
        perPlayerSnapshot: StateSnapshot,
        perPlayerMode: SnapshotMode = .all,
        onlyPaths: Set<String>? = nil,
        baseline: DiffBaseline = .cached
    ) -> StateUpdate {
        var staged = StagedCaches()
        let update = generatePerPlayerUpdateFromSnapshot(
            for: playerID,
            perPlayerSnapshot: perPlayerSnapshot,
            perPlayerMode: perPlayerMode,
            onlyPaths: onlyPaths,
            baseline: baseline,
            staged: &staged
        )
        applyStaged(staged)
        return update
    }

    /// `generatePerPlayerUpdateFromSnapshot`, with the cache update written to `staged`.
    package func generatePerPlayerUpdateFromSnapshot(
        for playerID: PlayerID,
        perPlayerSnapshot: StateSnapshot,
        perPlayerMode: SnapshotMode = .all,
        onlyPaths: Set<String>? = nil,
        baseline: DiffBaseline = .cached,
        staged: inout StagedCaches
    ) -> StateUpdate {
        let perPlayerDiff = computePerPlayerDiffFromSnapshot(
            for: playerID,
            currentPerPlayer: perPlayerSnapshot,
            onlyPaths: onlyPaths,
            mode: perPlayerMode,
            baseline: baseline,
            staged: &staged
        )

        if perPlayerDiff.isEmpty {
            return .noChange
        } else {
            return .diff(perPlayerDiff)
        }
    }

    /// Generate a diff update for a specific player.
    ///
    /// Computes differences between current state and cached snapshot, generating path-based patches.
    /// Automatically splits broadcast (shared) and per-player (individual) diffs for efficiency.
    ///
    /// The broadcast cache is shared: a call updates it, so calling this for each player in one
    /// cycle gives the broadcast changes to the first player only. For several players, compute
    /// the broadcast diff once (`computeBroadcastDiffFromSnapshot`) and build each player's
    /// update from it (`generateUpdateFromBroadcastDiff`), as the transport does.
    ///
    /// **Return Values:**
    /// - `.firstSync([StatePatch])` - First call (cache populated)
    /// - `.diff([StatePatch])` - Changes detected
    /// - `.noChange` - No changes
    ///
    /// When `useDirtyTracking` is `true`, only dirty fields are compared. Missing fields are only
    /// considered deletes if marked as dirty.
    ///
    /// See [DESIGN_SYNC_FIRSTSYNC.md](../../../DESIGN_SYNC_FIRSTSYNC.md) for detailed documentation.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - state: The current StateNode instance.
    ///   - onlyPaths: Optional set of paths to limit diff calculation (JSON Pointer format).
    ///   - useDirtyTracking: If `true`, only compare dirty fields. Default is `true`.
    /// - Returns: `.firstSync([StatePatch])`, `.diff([StatePatch])`, or `.noChange`.
    /// - Throws: `SyncError` if value conversion fails.
    public mutating func generateDiff<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        onlyPaths: Set<String>? = nil,
        useDirtyTracking: Bool = true
    ) throws -> StateUpdate {
        // Check if this is the first sync for this player
        // This is separate from cache check to handle lateJoin scenarios
        let isFirstSyncForPlayer = !caches.hasReceivedFirstSync.contains(playerID)
        
        // Get snapshot mode based on dirty tracking
        let snapshotMode: SnapshotMode
        if useDirtyTracking && state.isDirty() {
            let dirtyFields = state.getDirtyFields()
            snapshotMode = .dirtyTracking(dirtyFields)
        } else {
            snapshotMode = .all
        }
        
        // Split dirty fields by policy type for optimization
        let syncFields = state.getSyncFields()
        let broadcastFieldNames = Set(syncFields.filter { $0.policyType == .broadcast }.map { $0.name })
        let perPlayerFieldNames = Set(syncFields.filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }.map { $0.name })
        
        // Create mode-specific filters for broadcast and per-player
        let broadcastMode: SnapshotMode
        let perPlayerMode: SnapshotMode
        if case .dirtyTracking(let fields) = snapshotMode {
            let broadcastFields = fields.intersection(broadcastFieldNames)
            let perPlayerFields = fields.intersection(perPlayerFieldNames)
            broadcastMode = broadcastFields.isEmpty ? .all : .dirtyTracking(broadcastFields)
            perPlayerMode = perPlayerFields.isEmpty ? .all : .dirtyTracking(perPlayerFields)
        } else {
            broadcastMode = .all
            perPlayerMode = .all
        }
        
        // IMPORTANT: We must compute diffs BEFORE returning firstSync because:
        // 1. computeBroadcastDiff and computePerPlayerDiff populate the cache
        // 2. If we return early, cache won't be populated, causing infinite firstSync returns
        // 3. The cache needs to be set up so subsequent calls can generate proper diffs
        
        // Compute broadcast diff (shared across all players)
        // This will populate lastBroadcastSnapshot if it's the first time
        let broadcastDiff = try computeBroadcastDiff(
            from: state,
            onlyPaths: onlyPaths?.filter {
                if let fieldName = $0.split(separator: "/", omittingEmptySubsequences: true).first {
                    return broadcastFieldNames.contains(String(fieldName))
                }
                return false
            },
            mode: broadcastMode
        )
        
        // Compute per-player diff (individual for each player)
        // This will populate lastPerPlayerSnapshots[playerID] if it's the first time
        let perPlayerDiff = try computePerPlayerDiff(
            for: playerID,
            from: state,
            onlyPaths: onlyPaths?.filter {
                if let fieldName = $0.split(separator: "/", omittingEmptySubsequences: true).first {
                    return perPlayerFieldNames.contains(String(fieldName))
                }
                return false
            },
            mode: perPlayerMode
        )
        
        // Merge patches (per-player takes precedence)
        let mergedPatches = mergePatches(broadcastDiff, perPlayerDiff)
        
        // Now that cache is populated, we can safely return firstSync signal
        // Include patches to handle any changes between join and first diff generation
        if isFirstSyncForPlayer {
            caches.hasReceivedFirstSync.insert(playerID)  // Mark as received
            return .firstSync(mergedPatches)
        }
        
        // Return result
        if mergedPatches.isEmpty {
            return .noChange
        } else {
            return .diff(mergedPatches)
        }
    }
    
    // MARK: - Cache Management
    
    /// Warm up broadcast cache with initial state snapshot.
    ///
    /// Call after initial state is fully set up to reduce first player latency.
    /// **Important:** Only warms broadcast cache. Per-player caches are populated automatically on first `generateDiff`.
    ///
    /// - Parameter state: The initial StateNode instance (should be fully initialized).
    /// - Throws: `SyncError` if value conversion fails.
    public mutating func warmupCache<State: StateNodeProtocol>(
        from state: State
    ) throws {
        // Warm up broadcast cache if not already populated
        // Broadcast cache is shared across all players, so it can be pre-warmed at startup
        if lastBroadcastSnapshot == nil {
            lastBroadcastSnapshot = try extractBroadcastSnapshot(from: state, mode: .all)
        }
        // Note: Per-player caches are populated automatically when players first call generateDiff
    }
    
    /// Clear cache for a disconnected player.
    ///
    /// Next `generateDiff` call for this player will return `.firstSync([StatePatch])`.
    /// **Important:** Only call when player has disconnected.
    ///
    /// - Parameter playerID: The player ID whose cache should be cleared.
    public mutating func clearCacheForDisconnectedPlayer(_ playerID: PlayerID) {
        if !perPlayerCacheRetired { lastPerPlayerSnapshots.removeValue(forKey: playerID) }
        caches.hasReceivedFirstSync.remove(playerID)  // Also clear firstSync flag
    }
    
    /// Mark that a player has received initial sync (e.g., via lateJoinSnapshot).
    ///
    /// This prevents the next `generateDiff` call from returning `.firstSync` when there are no changes.
    /// **Important:** Only call after sending initial snapshot to the player.
    ///
    /// - Parameter playerID: The player ID that has received initial sync.
    public mutating func markFirstSyncReceived(for playerID: PlayerID) {
        caches.hasReceivedFirstSync.insert(playerID)
    }
    
    // MARK: - Cache Population Helper
    
    /// Populate cache for a player if not already populated.
    private mutating func populateCacheIfNeeded<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State
    ) throws {
        if lastBroadcastSnapshot == nil {
            lastBroadcastSnapshot = try extractBroadcastSnapshot(from: state, mode: .all)
        }
        
        if lastPerPlayerSnapshots[playerID] == nil {
            lastPerPlayerSnapshots[playerID] = try extractPerPlayerSnapshot(for: playerID, from: state, mode: .all)
        }
    }
    
    // MARK: - Late Join
    
    /// Generate a full snapshot for late join scenarios.
    ///
    /// Populates cache so subsequent `generateDiff` calls can detect changes.
    /// **Difference from `snapshot(for:from:)`:** This also populates cache.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - state: The StateNode instance.
    /// - Returns: A complete `StateSnapshot` containing all visible fields.
    /// - Throws: `SyncError` if value conversion fails.
    public mutating func lateJoinSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State
    ) throws -> StateSnapshot {
        let snapshot = try snapshot(for: playerID, from: state)
        try populateCacheIfNeeded(for: playerID, from: state)
        return snapshot
    }

    /// `lateJoinSnapshot(for:from:)`, with the cache population written to `staged`.
    package func lateJoinSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        staged: inout StagedCaches
    ) throws -> StateSnapshot {
        let snapshot = try snapshot(for: playerID, from: state)
        // An empty cache before the plan: replace whatever the plan staged (a broadcast diff seeds
        // an empty cache from its extraction, which may be dirty-only) with the full snapshot.
        if lastBroadcastSnapshot == nil {
            staged.broadcast = try extractBroadcastSnapshot(from: state, mode: .all)
        }
        if staged.perPlayer[playerID] == nil && lastPerPlayerSnapshots[playerID] == nil {
            staged.perPlayer[playerID] = try extractPerPlayerSnapshot(for: playerID, from: state, mode: .all)
        }
        return snapshot
    }
    
    /// Generate a full snapshot for late join and merge into an existing container.
    ///
    /// Allows reusing a `StateSnapshot` container to avoid repeated allocations.
    /// Also populates cache, similar to `lateJoinSnapshot(for:from:)`.
    ///
    /// - Parameters:
    ///   - playerID: The player ID.
    ///   - state: The StateNode instance.
    ///   - into: Container to reuse. Values will be merged (overwriting existing values).
    /// - Returns: The same container with merged values.
    /// - Throws: `SyncError` if value conversion fails.
    public mutating func lateJoinSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        into container: inout StateSnapshot
    ) throws -> StateSnapshot {
        let newSnapshot = try state.snapshot(for: playerID, dirtyFields: nil)
        container.merge(newSnapshot, overwrite: true)
        try populateCacheIfNeeded(for: playerID, from: state)
        return container
    }
}

// MARK: - Benchmark/Testing Extensions

extension SyncEngine {
    /// Mirror-based implementation of extractBroadcastSnapshot (for benchmarking comparison).
    ///
    /// Uses runtime reflection (Mirror). The default `extractBroadcastSnapshot` uses macro-generated
    /// code which is much faster. **Only use for performance comparison, not in production code.**
    ///
    /// - Parameter state: The StateNode instance.
    /// - Returns: A `StateSnapshot` containing only broadcast fields.
    public func extractBroadcastSnapshotMirrorVersion<State: StateNodeProtocol>(
        from state: State
    ) throws -> StateSnapshot {
        // Get all sync fields and filter for broadcast policy
        let syncFields = state.getSyncFields()
        let broadcastFields = syncFields.filter { $0.policyType == .broadcast }
        
        // Use reflection to access broadcast field values directly from StateNode
        // For property wrappers, we need to extract wrappedValue
        let mirror = Mirror(reflecting: state)
        var broadcastValues: [String: SnapshotValue] = [:]
        
        for field in broadcastFields {
            // Property wrapper fields may be stored with underscore prefix (_fieldName)
            // or as the field name directly, depending on macro implementation
            let possibleLabels = [field.name, "_\(field.name)"]
            
            for label in possibleLabels {
                if let child = mirror.children.first(where: { $0.label == label }) {
                    var value = child.value
                    
                    // Extract wrappedValue from property wrapper if needed
                    // Sync<T> wraps the actual value, we need to unwrap it
                    let valueMirror = Mirror(reflecting: value)
                    let valueTypeName = String(describing: type(of: value))
                    
                    // Check if this is a Sync property wrapper
                    // Sync stores _wrappedValue (Value) and _isDirty (Bool); its policy is
                    // per declaration (#520). Find _wrappedValue by its label
                    if valueTypeName.contains("Sync<") || valueTypeName.hasPrefix("Sync<") {
                        // This is a Sync property wrapper - find _wrappedValue explicitly
                        if let wrappedChild = valueMirror.children.first(where: { $0.label == "_wrappedValue" }) {
                            value = wrappedChild.value
                        } else {
                            // If _wrappedValue not found, this is an error
                            throw SyncError.unsupportedValue(
                                "Failed to extract _wrappedValue from Sync property wrapper. " +
                                "Type: \(valueTypeName), available children: \(valueMirror.children.map { $0.label ?? "nil" })"
                            )
                        }
                    } else if let wrappedChild = valueMirror.children.first(where: { $0.label == "wrappedValue" }) {
                        // Fallback: try wrappedValue (for other property wrappers)
                        value = wrappedChild.value
                    }
                    // If none of the above, value is already the unwrapped value (not a property wrapper)
                    
                    // Convert value to SnapshotValue
                    // For broadcast fields, we directly use the raw value without player filtering
                    let snapshotValue = try SnapshotValue.make(from: value)
                    broadcastValues[field.name] = snapshotValue
                    break // Found and processed, move to next field
                }
            }
        }
        
        return StateSnapshot(values: broadcastValues)
    }
}

// MARK: - Extraction that drops fields whose conversion throws

/// Top-level fields a sync plan's extraction left out because their snapshot conversion threw.
/// Tests only (debug builds): a fault in every top-level diff (`compareSnapshots`) of the tasks
/// that bind it, live and replay alike, standing in for a diff-engine bug that both sides share.
/// Receives the old snapshot and the patches, returns the patches to use.
package enum SyncEngineDiffFaultForTesting {
    @TaskLocal package static var current: (@Sendable (StateSnapshot, [StatePatch]) -> [StatePatch])?
}

package struct ExtractionDrops: Sendable {
    /// Dropped field extractions (one per field and extracted snapshot).
    package var count = 0
    /// The broadcast fields dropped (from the broadcast snapshot).
    package var broadcastFields: Set<String> = []
    /// The per-player fields dropped, per player (from that player's per-player snapshot).
    package var perPlayerFields: [PlayerID: Set<String>] = [:]
    /// The fields dropped from whole views (late join), in the order first dropped.
    package var viewFields: [String] = []
    /// The first conversion error, for the dropped-updates log.
    package var firstError: String?
    /// The field of the first conversion error.
    package var firstField: String?

    package init() {}

    /// Where a dropped field was extracted: each scope's diff is filtered by its own set.
    enum Scope {
        case broadcast
        case perPlayer(PlayerID)
        /// A whole view (late join), diffed from empty for a joiner: not recorded per scope.
        case view
    }

    mutating func note(_ error: any Error, field: String, scope: Scope) {
        count += 1
        switch scope {
        case .broadcast: broadcastFields.insert(field)
        case .perPlayer(let playerID): perPlayerFields[playerID, default: []].insert(field)
        case .view: viewFields.append(field)
        }
        if firstError == nil {
            firstError = "field \(field): \(error)"
            firstField = field
        }
    }
}

extension SyncEngine {
    /// `extract(fields)`; if it throws, each candidate field (within `fields`) is extracted alone
    /// and the fields that throw are dropped (`drops`). A dropped field takes its cached value
    /// (`fallback`), so a diff against the cache yields nothing for it, neither a change nor a
    /// removal, and the cache keeps what clients were last sent; without a cached value it is
    /// left out. Like a patch that does not encode, the field stays stale until it extracts again.
    ///
    /// Against the `.empty` baseline (full-snapshot strategy) the cached value would become a real
    /// `.set` of an older value: callers leave the patches of the scope's dropped fields
    /// (`broadcastFields`, or the player's `perPlayerFields`) out of such a diff.
    /// The cached value is still needed there, since an `.empty` diff deletes the top-level keys
    /// that vanished since the cache.
    private static func extractDroppingThrowingFields(
        candidates: [String],
        fields: Set<String>?,
        fallback: (String) -> SnapshotValue?,
        scope: ExtractionDrops.Scope,
        drops: inout ExtractionDrops,
        _ extract: (Set<String>?) throws -> StateSnapshot
    ) -> StateSnapshot {
        if let snapshot = try? extract(fields) {
            return snapshot
        }
        var values: [String: SnapshotValue] = [:]
        for name in candidates where fields?.contains(name) ?? true {
            do {
                for (key, value) in try extract([name]).values {
                    values[key] = value
                }
            } catch {
                drops.note(error, field: name, scope: scope)
                if let cached = fallback(name) {
                    values[name] = cached
                }
            }
        }
        return StateSnapshot(values: values)
    }

    /// `extractBroadcastSnapshot(from:mode:)`, dropping the fields whose conversion throws.
    ///
    /// `broadcastLastSent`, when given, stands for the broadcast cache (the typed tables hold
    /// last-sent): a dropped field takes its value, and the cache isn't read.
    package func extractBroadcastSnapshot<State: StateNodeProtocol>(
        from state: State,
        mode: SnapshotMode,
        drops: inout ExtractionDrops,
        broadcastLastSent: ((String) -> SnapshotValue?)? = nil
    ) -> StateSnapshot {
        let names = state.getSyncFields().filter { $0.policyType == .broadcast }.map(\.name)
        let cache = broadcastLastSent == nil ? lastBroadcastSnapshot : nil
        return Self.extractDroppingThrowingFields(
            candidates: names,
            fields: mode.fields,
            fallback: { broadcastLastSent?($0) ?? cache?.values[$0] },
            scope: .broadcast,
            drops: &drops
        ) { fields in
            try state.broadcastSnapshot(dirtyFields: fields)
        }
    }

    /// `extractPerPlayerSnapshot(for:from:mode:)`, dropping the fields whose conversion throws.
    package func extractPerPlayerSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        mode: SnapshotMode,
        drops: inout ExtractionDrops
    ) -> StateSnapshot {
        let names = state.getSyncFields()
            .filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }
            .map(\.name)
        let cache = lastPerPlayerSnapshots[playerID]
        return Self.extractDroppingThrowingFields(
            candidates: names,
            fields: mode.fields,
            fallback: { cache?.values[$0] },
            scope: .perPlayer(playerID),
            drops: &drops
        ) { fields in
            try self.extractPerPlayerSnapshot(
                for: playerID,
                from: state,
                mode: fields.map { .include($0) } ?? .all
            )
        }
    }

    /// `extractWithSnapshotForSync(from:playerIDs:mode:)`, dropping the fields whose conversion
    /// throws. If the one-pass extraction throws, it falls back to the separate broadcast and
    /// per-player extractions, which filter every field by `mode` and so can be retried per field.
    package func extractWithSnapshotForSync<State: StateNodeProtocol>(
        from state: State,
        playerIDs: [PlayerID],
        mode: SnapshotMode,
        drops: inout ExtractionDrops
    ) -> (broadcast: StateSnapshot, perPlayer: [PlayerID: StateSnapshot]) {
        if let extracted = try? state.snapshotForSync(playerIDs: playerIDs, dirtyFields: mode.fields) {
            return extracted
        }
        let broadcast = extractBroadcastSnapshot(from: state, mode: mode, drops: &drops)
        var perPlayer: [PlayerID: StateSnapshot] = [:]
        perPlayer.reserveCapacity(playerIDs.count)
        for playerID in playerIDs {
            perPlayer[playerID] = extractPerPlayerSnapshot(for: playerID, from: state, mode: mode, drops: &drops)
        }
        return (broadcast, perPlayer)
    }

    /// `lateJoinSnapshot(for:from:staged:)`, dropping the fields whose conversion throws (a
    /// dropped field takes the value the caches hold, if any).
    ///
    /// `broadcastLastSent`, when given, stands for the broadcast cache: the typed tables hold what
    /// clients were last sent for a broadcast field, the caller seeds them, and the broadcast
    /// cache is neither read nor staged here. `perPlayerLastSent`, when given, stands for the
    /// player's per-player cache in the same way (the per-player tables, #514): the caller seeds
    /// them.
    package func lateJoinSnapshot<State: StateNodeProtocol>(
        for playerID: PlayerID,
        from state: State,
        staged: inout StagedCaches,
        drops: inout ExtractionDrops,
        broadcastLastSent: ((String) -> SnapshotValue?)? = nil,
        perPlayerLastSent: ((String) -> SnapshotValue?)? = nil
    ) -> StateSnapshot {
        let names = state.getSyncFields().filter { $0.policyType != .serverOnly }.map(\.name)
        let broadcastCache = broadcastLastSent == nil ? lastBroadcastSnapshot : nil
        let perPlayerCache = perPlayerLastSent == nil ? lastPerPlayerSnapshots[playerID] : nil
        let snapshot = Self.extractDroppingThrowingFields(
            candidates: names,
            fields: nil,
            fallback: { broadcastLastSent?($0) ?? broadcastCache?.values[$0] ?? perPlayerLastSent?($0) ?? perPlayerCache?.values[$0] },
            scope: .view,
            drops: &drops
        ) { fields in
            try state.snapshot(for: playerID, dirtyFields: fields)
        }
        if broadcastLastSent == nil, lastBroadcastSnapshot == nil {
            staged.broadcast = extractBroadcastSnapshot(from: state, mode: .all, drops: &drops)
        }
        if perPlayerLastSent == nil, staged.perPlayer[playerID] == nil && lastPerPlayerSnapshots[playerID] == nil {
            staged.perPlayer[playerID] = extractPerPlayerSnapshot(for: playerID, from: state, mode: .all, drops: &drops)
        }
        return snapshot
    }
}
