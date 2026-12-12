import Foundation

// MARK: - Re-evaluation Record Data Structures

/// Recorded resolver output with type information for re-evaluation validation.
public struct ReevaluationRecordedResolverOutput: Codable, Sendable {
    /// Type identifier of the resolver output (e.g., "SlowDeterministicOutput")
    public let typeIdentifier: String
    /// The actual resolver output value as AnyCodable
    public let value: AnyCodable
    
    public init(typeIdentifier: String, value: AnyCodable) {
        self.typeIdentifier = typeIdentifier
        self.value = value
    }
}

/// Metadata describing the land instance and initialization parameters for a re-evaluation record.
public struct ReevaluationRecordMetadata: Codable, Sendable {
    public let landID: String
    public let landType: String
    public let createdAt: Date

    /// Land creation parameters (e.g., mapId, gameMode, difficulty).
    public let metadata: [String: String]

    /// Optional identifier for the land definition used to create this land.
    public let landDefinitionID: String?

    /// Optional hash of the initial state for debugging/verification.
    public let initialStateHash: String?

    /// Optional extended configuration (e.g., tick interval, sync settings).
    public let landConfig: [String: AnyCodable]?

    /// Optional RNG seed used for deterministic random number generation.
    /// This is critical for deterministic re-evaluation when RNG is used in game logic.
    public var rngSeed: UInt64? { rngSeedCoding?.value }
    /// The seed a replay of this record uses: the recorded seed, which is the one the live land
    /// used, or the seed derived from `landID` when the record has none. A configured RNG
    /// service's seed is the live seed. (Before #751, `LandKeeper.setLandID` replaced one equal
    /// to the `definition.id`-derived seed; the setter is gone.)
    public var replayRngSeed: UInt64 { rngSeed ?? DeterministicSeed.fromLandID(landID) }
    /// Written as 16 hex digits (a JSON number above 2^53 does not survive JavaScript readers);
    /// a number, as older records wrote it, is still read.
    private let rngSeedCoding: SyncHashCoding?

    /// Optional rule variant identifier (reserved for future Rule Re-evaluation).
    public let ruleVariantId: String?

    /// Optional rule parameters overlay (reserved for future Rule Re-evaluation).
    public let ruleParams: [String: AnyCodable]?

    /// Record format version. The recorder writes `ReevaluationRecordVersion.current` whatever a
    /// caller passes (`ReevaluationRecorder.setMetadata`): the build decides how hashes are
    /// defined, so the version must be the writer's. A conversion that keeps its source's
    /// version (`setMetadata(_:keepingVersion: true)`) and records built directly carry another.
    public let version: String?

    /// Optional extensions for future land-specific data.
    public let extensions: [String: AnyCodable]?
    
    /// Hardware information where the record was created.
    /// Used to verify deterministic behavior across different CPU architectures.
    public let hardwareInfo: HardwareInfo?

    /// Whether the live run recorded its sync stream (`syncOutputs`, `syncMarkers`): true with
    /// in-turn sync on, false with it off, nil in records older than 2.1. A reader tells "no sync
    /// outputs because none were recorded" from "recorded, and there were none" by it.
    public let recordsSyncStream: Bool?

    /// How the live adapter planned its syncs, for the sync-output verifier; nil without a sync
    /// stream, and in records older than 2.2.
    public let syncConfig: ReevaluationSyncConfig?

    /// The land's record schema fingerprint (`ReevaluationSchemaFingerprint`, #521 D15): replay
    /// refuses a record whose fingerprint differs from the current definition's, and one without
    /// it. Nil in records before 3.6, and in a record whose keeper had none.
    public let schemaFingerprint: String?

    /// The encoding of the recorded actions' and client events' payload bytes, unless an entry
    /// names its own (#700 K1a): the encoding of the decoder the land's transport uses live. Nil in
    /// records before 3.7; a 3.7 record without it means `json`, which a keeper with no transport
    /// writes. A server input's bytes are canonical MessagePack, whatever this says.
    public let payloadEncoding: RecordPayloadEncoding?

    /// Whether the record's numbers were read from JSON (#1203): true in the metadata of a record
    /// read from JSON bytes, and in a 3.x record converted from one, which keeps it
    /// (`ReevaluationRecorder.setMetadata(_:keepingVersion:)`); nil in a recording, whose numbers
    /// keep the float/integer split. A JSON number doesn't keep it (`2.0` reads back as `2`), so a
    /// replay of such a record decodes an integer into a `Double` or a `Float` when it converts
    /// exactly (`ReevaluationSource.readsJSONRecord`), as replay from the JSON record does. An
    /// optional key, written by no recording: a reader that doesn't know it replays the record
    /// strictly, as before it existed.
    public let numbersFromJSON: Bool?

    /// The encoding of an entry that names none: `payloadEncoding`, or `json` when absent.
    package var effectivePayloadEncoding: RecordPayloadEncoding { payloadEncoding ?? .json }

    public init(
        landID: String,
        landType: String,
        createdAt: Date,
        metadata: [String: String],
        landDefinitionID: String? = nil,
        initialStateHash: String? = nil,
        landConfig: [String: AnyCodable]? = nil,
        rngSeed: UInt64? = nil,
        ruleVariantId: String? = nil,
        ruleParams: [String: AnyCodable]? = nil,
        version: String? = nil,
        extensions: [String: AnyCodable]? = nil,
        hardwareInfo: HardwareInfo? = nil,
        recordsSyncStream: Bool? = nil,
        syncConfig: ReevaluationSyncConfig? = nil,
        schemaFingerprint: String? = nil,
        payloadEncoding: RecordPayloadEncoding? = nil,
        numbersFromJSON: Bool? = nil
    ) {
        self.landID = landID
        self.landType = landType
        self.createdAt = createdAt
        self.metadata = metadata
        self.landDefinitionID = landDefinitionID
        self.initialStateHash = initialStateHash
        self.landConfig = landConfig
        self.rngSeedCoding = rngSeed.map(SyncHashCoding.init)
        self.ruleVariantId = ruleVariantId
        self.ruleParams = ruleParams
        self.version = version
        self.extensions = extensions
        self.hardwareInfo = hardwareInfo
        self.recordsSyncStream = recordsSyncStream
        self.syncConfig = syncConfig
        self.schemaFingerprint = schemaFingerprint
        self.payloadEncoding = payloadEncoding
        self.numbersFromJSON = numbersFromJSON
    }

    /// This metadata with `version` set to the version this build writes, and the recorder's
    /// schema fingerprint in place of the caller's when it has one.
    /// A recording's numbers are this build's, so `numbersFromJSON` is dropped.
    func stampedWithCurrentVersion(schemaFingerprint recorderFingerprint: String? = nil) -> ReevaluationRecordMetadata {
        copy(version: ReevaluationRecordVersion.current, schemaFingerprint: recorderFingerprint ?? schemaFingerprint, numbersFromJSON: nil)
    }

    /// This metadata with `version` set to `version`, and the recorder's schema fingerprint in
    /// place of the caller's when it has one. `numbersFromJSON` is kept: for a conversion.
    func stamped(version: String?, schemaFingerprint recorderFingerprint: String? = nil) -> ReevaluationRecordMetadata {
        copy(version: version, schemaFingerprint: recorderFingerprint ?? schemaFingerprint, numbersFromJSON: numbersFromJSON)
    }

    /// This metadata as a record read from JSON bytes holds it: `numbersFromJSON` set.
    func readFromJSON() -> ReevaluationRecordMetadata {
        copy(version: version, schemaFingerprint: schemaFingerprint, numbersFromJSON: true)
    }

    private func copy(version: String?, schemaFingerprint: String?, numbersFromJSON: Bool?) -> ReevaluationRecordMetadata {
        ReevaluationRecordMetadata(
            landID: landID,
            landType: landType,
            createdAt: createdAt,
            metadata: metadata,
            landDefinitionID: landDefinitionID,
            initialStateHash: initialStateHash,
            landConfig: landConfig,
            rngSeed: rngSeed,
            ruleVariantId: ruleVariantId,
            ruleParams: ruleParams,
            version: version,
            extensions: extensions,
            hardwareInfo: hardwareInfo,
            recordsSyncStream: recordsSyncStream,
            syncConfig: syncConfig,
            schemaFingerprint: schemaFingerprint,
            payloadEncoding: payloadEncoding,
            numbersFromJSON: numbersFromJSON
        )
    }

    private enum CodingKeys: String, CodingKey {
        case landID, landType, createdAt, metadata, landDefinitionID, initialStateHash, landConfig
        case rngSeedCoding = "rngSeed"
        case ruleVariantId, ruleParams, version, extensions, hardwareInfo, recordsSyncStream, syncConfig
        case schemaFingerprint, payloadEncoding, numbersFromJSON
    }
}

/// The live adapter's sync planning, as the verifier must reproduce it.
public struct ReevaluationSyncConfig: Codable, Sendable, Equatable {
    /// Opcode 107: the broadcast update and the queued events go in one merged frame, and the
    /// per-player scope holds only per-player patches. Otherwise each player gets one combined
    /// update (broadcast patches included) and events are not queued.
    public let mergedBroadcastFrame: Bool
    /// The full-snapshot strategy: every plan diffs against an empty baseline.
    public let fullSnapshot: Bool

    public init(mergedBroadcastFrame: Bool, fullSnapshot: Bool) {
        self.mergedBroadcastFrame = mergedBroadcastFrame
        self.fullSnapshot = fullSnapshot
    }
}

/// A record whose version a reader cannot read (different major, missing or malformed).
public enum ReevaluationRecordVersionError: Error, Equatable, Sendable, CustomStringConvertible {
    case incompatible(recorded: String?, required: String)
    /// The major version matches, but the record is older than the oldest version this build
    /// reads (`ReevaluationRecordVersion.minimumSupported`): re-record it with the current server.
    case unsupported(recorded: String, minimum: String)

    public var description: String {
        switch self {
        case let .incompatible(recorded, required):
            return "incompatible record version \(recorded ?? "missing") (this build reads \(required))"
        case let .unsupported(recorded, _):
            return ReevaluationRecordVersion.unsupportedReason(recorded: recorded) ?? "unsupported record version \(recorded)"
        }
    }
}

/// What a recorded state or initialize hash covers.
public enum ReevaluationHashDefinition: Sendable, Equatable {
    /// Every `@Sync` field at every depth, whatever its policy (`fullStateSnapshot()`); not
    /// `@Internal` properties. Records from 2.4 on.
    case fullState
    /// The broadcast view, `snapshot(for: nil)`: what the hash covered before 2.4.
    case broadcastView
}

/// Record format versions, `"<major>.<minor>"`.
///
/// Readers accept a record with their major version from `minimumSupported` on: a newer minor adds
/// keys an older reader ignores. A record older than `minimumSupported` is unsupported (re-record
/// it); a different major, or a missing or malformed version, is incompatible.
public enum ReevaluationRecordVersion {
    /// The version this package writes. 2.1 adds the sync stream (`syncOutputs`, `syncMarkers`,
    /// `recordsSyncStream`) and the initialize record; 2.2 adds what the sync-output verifier
    /// needs (`syncConfig`, `perPlayerUnverified`, `perPlayerUncommitted`, `resetsKeyScopes`,
    /// `eventsThroughSequence`). A 2.1 record is still read; its sync outputs are not verified.
    /// 2.3 marks hashes computed with nested state nodes' own `@Sync` policies applied (#175);
    /// an older record's state and sync-output hashes are not comparable with this build's.
    /// 2.4 records full-state hashes (`ReevaluationHashDefinition.fullState`, #180) and
    /// `stateHashUnavailable`; older records hold broadcast-view hashes and are verified
    /// against those. 2.5 writes `PlayerID`, `ClientID`, `SessionID` and `LandID` as strings,
    /// and a dictionary keyed by one as an object, in recorded payloads and events (#154). In
    /// the state hash, `PlayerID` was already a string, but `ClientID`, `SessionID` and `LandID`
    /// leaves were objects before 2.5, so a state holding one hashes differently from 2.4.
    /// 2.6 sends a `.masked` field below a `.broadcast` field, masked, in broadcast snapshots
    /// and diffs (#179); it was left out before. Nothing else changed, the state hash included,
    /// so 2.5 is still read; a 2.5 record of a state with that shape replays with sync-output
    /// mismatches, which are not marked as not comparable (no example land has the shape).
    /// 3.0 changes the file, not the content: an append-only log of canonical MessagePack
    /// records (`ReevaluationRecordLog`, #245) instead of one JSON document. Every 2.6 rule
    /// holds for 3.x, and 2.5 and 2.6 files are still read. 3.1 records a tickless land's
    /// passes (`ReevaluationTickFrame.passes`, #325, #321): each pass's inputs in apply order and
    /// the sequence counter before it. A 3.0 record is still read and replays as before.
    /// 3.2 records server inputs (`ReevaluationTickFrame.serverInputs`, #387). A 3.1 record has
    /// none and replays as before. From 3.2 on, a reader refuses a newer minor
    /// (`isReadable`, `ReevaluationRecordLogError.newerMinor`); a 3.1 build reads a 3.2 record
    /// and ignores its server inputs.
    /// 3.3 writes map keys and `PlayerID`s in NFC (#446). Nothing changes for text that is NFC
    /// already (all ASCII is), so a 3.2 record is still read; one that holds text in another
    /// form can hash differently on replay, and a state hash mismatch there is reported as not
    /// comparable (`hashIncomparability(recorded:holdsNonNFCText:)`).
    /// 3.4 numbers a tickless land's passes (`ReevaluationRecordedPass.ordinal`), records the
    /// pass a sync output or marker read the state after (`afterPass`, #563), and records the
    /// failure that ended the land (`ReevaluationTickFrame.landFailure`, #535 D9). A 3.3 record
    /// is still read: its tickless sync outputs can't be located among the passes, and are
    /// reported as not verified.
    /// 3.5 records the inputs whose handler refused them (`validate` threw, #586): `rejected` on
    /// a tickless land's pass and on a tick land's frame, omitted when empty. Replay compares
    /// them from 3.5 on (`rejectedMinor`).
    /// 3.6 records the land's schema fingerprint (`ReevaluationRecordMetadata.schemaFingerprint`,
    /// #521 D15). Replay refuses a record before 3.6 (`minimumReplayable`), and one whose
    /// fingerprint is missing or differs from the current definition's; readers that don't replay
    /// still read from `minimumSupported` on.
    /// 3.7 records each action's and client event's payload as the bytes its live decoder read
    /// (`ReevaluationRecordedAction.payload`, #700 K1a), with the encoding in the header
    /// (`ReevaluationRecordMetadata.payloadEncoding`) or on an entry whose encoding differs.
    /// Replay decodes those bytes with that encoding's live decoder, so it refuses a record before
    /// 3.7 (`minimumReplayable`), whose payloads are trees; readers that don't replay still read it.
    /// 3.8 records why a lifecycle event's resolvers failed
    /// (`ReevaluationRecordedLifecycleEvent.resolverFailure`, #1326): a leave whose OnLeave
    /// resolvers failed applies with the failure, and replay runs the same handler. A 3.7 record
    /// has no failures, so replay still accepts it (`minimumReplayable` stays 3.7).
    public static let current = "3.\(resolverFailureMinor)"

    /// The first 3.x minor whose records carry `rejected` (#586): from it a missing list means
    /// nothing was rejected, and replay compares it.
    public static let rejectedMinor = 5

    /// The first 3.x minor that records the schema fingerprint (#521 D15).
    public static let fingerprintMinor = 6

    /// The first 3.x minor that records payloads as bytes (#700 K1a).
    public static let payloadBytesMinor = 7

    /// The first 3.x minor that records a lifecycle event's resolver failure (#1326).
    public static let resolverFailureMinor = 8

    /// The oldest version replay accepts: records before 3.6 carry no schema fingerprint, so they
    /// can't be shown to match the code (`ReevaluationRecordFingerprintError.missing`), and a 3.6
    /// record's payloads are trees, which replay no longer decodes
    /// (`ReevaluationRecordFingerprintError.payloadsNotReplayable`).
    public static let minimumReplayable = "3.\(payloadBytesMinor)"

    /// The first 2.x minor this build reads. Records before 2.5 hold identifiers as `{rawValue}`
    /// objects, which no longer decode (#154); they are not converted, but rejected as
    /// unsupported (not comparable, never a mismatch): re-record them with the current server.
    public static let minimumSupportedMinor = 5

    /// The oldest version this build reads.
    public static let minimumSupported = "2.\(minimumSupportedMinor)"

    /// Why a 2.x record written as `recorded` cannot be read by this build (it is older than
    /// `minimumSupported`), or nil when it can be (or is incompatible).
    public static func unsupportedReason(recorded: String?) -> String? {
        guard let recorded, let parsed = parse(recorded),
              parsed.major == 2, parsed.minor < minimumSupportedMinor
        else { return nil }
        return "unsupported record version \(recorded) (this build reads \(minimumSupported) and later); re-record with the current server"
    }

    /// The first minor whose state and initialize hashes cover the full state (#180).
    public static let fullStateHashMinor = 4

    /// The hash a record written as `recorded` holds: the full state from 2.4 on, the broadcast
    /// view before. A missing or malformed version (an incompatible record) maps to the
    /// current definition.
    public static func hashDefinition(recorded: String?) -> ReevaluationHashDefinition {
        isBefore(recorded, minor: fullStateHashMinor) ? .broadcastView : .fullState
    }

    /// The first minor whose state and sync-output hashes this build can reproduce: before it,
    /// a `@SnapshotConvertible` state node in a `[String: X]` / `[PlayerID: X]` map was
    /// converted with every field, server-only ones included (#175).
    public static let nestedNodePoliciesMinor = 3

    /// Why a state hash mismatch in a record written as `recorded` does not mean a replay
    /// difference, or nil when it does. Only a record older than 2.3 of a land whose state type
    /// has the shape #175 changed (`hashChangedByNestedNodePolicies`) qualifies; every other
    /// mismatch is a real failure. Only meaningful for a compatible record (`isCompatible`).
    public static func hashIncomparability(recorded: String?, stateType: any StateNodeProtocol.Type) -> String? {
        guard isBefore(recorded, minor: nestedNodePoliciesMinor),
              hashChangedByNestedNodePolicies(stateType)
        else { return nil }
        return "recorded before #175 (record \(recorded ?? "?")), hash not comparable"
    }

    /// The first 3.x minor whose map keys and `PlayerID`s are NFC on the wire and in hashes (#446).
    public static let nfcKeysMinor = 3

    /// The first 3.x minor that numbers a tickless land's passes and records the pass each sync
    /// output and marker read after (#563), and the failure that ended the land (#535 D9).
    public static let passOrdinalMinor = 4

    /// Why a state hash mismatch in a record written as `recorded` does not mean a replay
    /// difference, or nil when it does: the record is older than 3.3 and holds text that is not
    /// NFC (`ReevaluationSource.getHoldsNonNFCText()`), which this build converts where it is a
    /// map key or a `PlayerID`. Every other mismatch is a real failure.
    public static func hashIncomparability(recorded: String?, holdsNonNFCText: Bool) -> String? {
        guard holdsNonNFCText, let parsed = recorded.flatMap(parse),
              parsed.major < 3 || (parsed.major == 3 && parsed.minor < nfcKeysMinor)
        else { return nil }
        return "recorded before #446 (record \(recorded ?? "?")) with text that is not NFC, hash not comparable"
    }

    /// Whether `stateType` has, at any depth, a state node that is also `SnapshotValueConvertible`
    /// (`@SnapshotConvertible`) as the value of a `[String: X]` or `[PlayerID: X]` map, reached
    /// through `.broadcast` fields only: the only shape whose broadcast view, and so whose state
    /// hash, #175 changed. Fields of other policies are not in that view, or (masked, custom)
    /// not followed, so a mismatch there stays a failure. Decided from the type, not from a
    /// recording.
    public static func hashChangedByNestedNodePolicies(_ stateType: any StateNodeProtocol.Type) -> Bool {
        var visited: Set<ObjectIdentifier> = []
        return containsChangedShape(stateType, visited: &visited)
    }

    private static func containsChangedShape(_ type: Any.Type, visited: inout Set<ObjectIdentifier>) -> Bool {
        if let wrapped = OptionalTypeHelper.wrappedType(of: type) {
            return containsChangedShape(wrapped, visited: &visited)
        }
        if let valueType = SchemaHelper.dictionaryValueType(from: type) {
            let keyType = SchemaHelper.dictionaryKeyType(from: type)
            let stringKeyed = keyType == String.self || keyType == PlayerID.self
            if stringKeyed, valueType is any StateNodeProtocol.Type, valueType is any SnapshotValueConvertible.Type {
                return true
            }
            return containsChangedShape(valueType, visited: &visited)
        }
        if let elementType = SchemaHelper.arrayElementType(from: type) {
            return containsChangedShape(elementType, visited: &visited)
        }
        if let nodeType = type as? any StateNodeProtocol.Type {
            guard visited.insert(ObjectIdentifier(nodeType)).inserted else { return false }
            return nodeType.getFieldMetadata().contains {
                $0.policy == .broadcast && containsChangedShape($0.type, visited: &visited)
            }
        }
        return false
    }

    /// Whether a record written as `recorded` can be read by a reader that requires `required`:
    /// the same major, and readable (`isReadable`). Callers that name a version (a server's
    /// `REEVALUATION_REPLAY_REQUIRED_RECORD_VERSION`, the replay start's `expectedRecordVersion`)
    /// use this, so a server requiring 3.0 refuses a 2.6 record.
    public static func isCompatible(recorded: String?, required: String) -> Bool {
        guard let recorded,
              let recordedMajor = parse(recorded)?.major,
              let requiredMajor = parse(required)?.major
        else { return false }
        return recordedMajor == requiredMajor && isReadable(recorded: recorded)
    }

    /// Whether this build reads a record written as `recorded`: 2.5 and later 2.x, and 3.x up
    /// to `current`. A newer 3.x minor may hold keys this build would ignore (3.2's server
    /// inputs) or hashes it computes differently (3.3's NFC keys), so it is refused (#387);
    /// builds before 3.2 read every 3.x.
    public static func isReadable(recorded: String?) -> Bool {
        guard let recorded, let parsed = parse(recorded) else { return false }
        switch parsed.major {
        case 2: return parsed.minor >= minimumSupportedMinor
        case 3: return parsed.minor <= (parse(current)?.minor ?? 0)
        default: return false
        }
    }

    /// Whether `recorded` is older than 3.`minor` (any 2.x is). A missing or malformed version
    /// is not.
    package static func isBefore3(_ recorded: String?, minor: Int) -> Bool {
        guard let parsed = recorded.flatMap(parse) else { return false }
        return parsed.major < 3 || (parsed.major == 3 && parsed.minor < minor)
    }

    /// Whether `recorded` is a 2.x version before `2.<minor>` (3.x has every 2.x change).
    /// A missing or malformed version is not.
    static func isBefore(_ recorded: String?, minor: Int) -> Bool {
        guard let parsed = recorded.flatMap(parse) else { return false }
        return parsed.major < 2 || (parsed.major == 2 && parsed.minor < minor)
    }

    /// The minor version of `version` (0 when it has none), nil when missing or malformed.
    public static func minor(of version: String?) -> Int? {
        version.flatMap(parse)?.minor
    }

    private static func parse(_ version: String) -> (major: Int, minor: Int)? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let major = Int(parts[0])
        else { return nil }
        let minor = parts.count == 2 ? Int(parts[1]) : 0
        return minor.map { (major, $0) }
    }
}

/// Recorded lifecycle event for re-evaluation (initialize/join/leave).
public struct ReevaluationRecordedLifecycleEvent: Codable, Sendable {
    public let kind: String // "initialize" | "join" | "leave" | "landCreated"
    public let sequence: Int64
    public let tickId: Int64
    public let playerID: String?
    public let clientID: String?
    public let sessionID: String?
    public let deviceID: String?
    public let isGuest: Bool?
    public let metadata: [String: String]
    public let resolverOutputs: [String: ReevaluationRecordedResolverOutput]
    public let resolvedAtTick: Int64
    /// Why the event's resolvers failed (#1326, record 3.8): a leave applied with OnLeaveFailed,
    /// or with OnLeave and `ctx.resolverFailure`. Replay runs the same handler with it, without
    /// the resolvers. Omitted when `nil`, so a record without failures encodes as before.
    public var resolverFailure: ResolverFailure? = nil

    public init(
        kind: String,
        sequence: Int64,
        tickId: Int64,
        playerID: String?,
        clientID: String?,
        sessionID: String?,
        deviceID: String?,
        isGuest: Bool?,
        metadata: [String: String],
        resolverOutputs: [String: ReevaluationRecordedResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.kind = kind
        self.sequence = sequence
        self.tickId = tickId
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.isGuest = isGuest
        self.metadata = metadata
        self.resolverOutputs = resolverOutputs
        self.resolvedAtTick = resolvedAtTick
    }
}

/// Values of the shared sequence counter captured at fixed points of a live tick.
///
/// Live mode numbers actions, client events, lifecycle events and emitted server events
/// from one counter. Inputs take numbers when they arrive (possibly ticks before they run,
/// or without ever being recorded), so re-evaluation cannot derive the counter from the
/// recorded inputs alone. These watermarks let re-evaluation restore it exactly.
public struct ReevaluationSequenceWatermarks: Sendable, Equatable {
    /// Counter value right before pending inputs are processed in the tick.
    public let beforeInputs: Int64?
    /// Counter value right before the tick handler runs.
    public let beforeTickHandler: Int64?

    public init(beforeInputs: Int64?, beforeTickHandler: Int64?) {
        self.beforeInputs = beforeInputs
        self.beforeTickHandler = beforeTickHandler
    }
}

/// One live application of inputs on a tickless land (record format 3.1, #325, #321).
///
/// Live, a tickless land applies its inputs in passes (an input turn, or a legacy pass), in the
/// order their resolvers finished, which is not sequence order. Replay applies a frame's passes
/// in record order, each one's inputs in the listed order, after restoring the sequence counter.
public struct ReevaluationRecordedPass: Codable, Sendable, Equatable {
    /// The shared sequence counter right before the pass applied its first input.
    public let sequenceBefore: Int64
    /// The applied inputs' sequence numbers, in apply order, across actions, client events and
    /// lifecycle events: one counter numbers all three, so a sequence names one input.
    public let inputs: [Int64]
    /// The pass's number on its land, from 1 (record format 3.4, #563): the number a sync output
    /// read after it records as `afterPass`. Nil in an older record.
    public let ordinal: Int64?
    /// The inputs of `inputs` whose handler refused them (`validate` threw), in apply order
    /// (record format 3.5, #586). Nil when none was, and in an older record.
    public let rejected: [Int64]?

    public init(sequenceBefore: Int64, inputs: [Int64], ordinal: Int64? = nil, rejected: [Int64]? = nil) {
        self.sequenceBefore = sequenceBefore
        self.inputs = inputs
        self.ordinal = ordinal
        self.rejected = rejected
    }
}

/// A single tick frame of recorded inputs and outputs for deterministic re-evaluation.
public struct ReevaluationTickFrame: Codable, Sendable {
    public let tickId: Int64
    /// Optional per-tick state hash recorded in live mode (ground truth).
    public let stateHash: String?
    public let actions: [ReevaluationRecordedAction]
    public let clientEvents: [ReevaluationRecordedClientEvent]
    public let lifecycleEvents: [ReevaluationRecordedLifecycleEvent]
    /// Server events emitted during this tick (for verification).
    public let serverEvents: [ReevaluationRecordedServerEvent]
    /// Sequence counter right before pending inputs were processed (ticked lands only; nil in older records).
    public let sequenceBeforeInputs: Int64?
    /// Sequence counter right before the tick handler ran (ticked lands only; nil in older records).
    public let sequenceBeforeTickHandler: Int64?
    /// Sync outputs whose plan read state after this tick (`observedTickId`), in any order: the
    /// stream order is `streamIndex`. Outputs with `observedTickId == -1` are in frame 0.
    /// Empty in records older than 2.1 and in records without a sync stream.
    public let syncOutputs: [ReevaluationRecordedSyncOutput]
    /// Seed, clear and initialize markers merged into this frame, ordered by `streamIndex`.
    public let syncMarkers: [ReevaluationRecordedSyncMarker]
    /// Frame 0 only, in records from 2.1: what OnInitialize did.
    public let initialize: ReevaluationRecordedInitialize?
    /// A tickless land's passes, in live order (3.1 on; empty for tick lands and older records).
    public let passes: [ReevaluationRecordedPass]
    /// Server inputs applied in this tick (3.2 on, #387; empty in older records).
    public let serverInputs: [ReevaluationRecordedServerInput]
    /// The failure that ended the land (3.4 on, #535 D9), in the frame of its tick (frame 0 on
    /// a tickless land, with its pass). Replay stops at its position. Nil otherwise.
    public let landFailure: LandFailure?
    /// A tick land's inputs whose handler refused them (`validate` threw), in apply order
    /// (record format 3.5, #586). Empty when none was, in an older record, and on a tickless
    /// land (its passes carry them).
    public let rejected: [Int64]

    public init(
        tickId: Int64,
        stateHash: String? = nil,
        actions: [ReevaluationRecordedAction],
        clientEvents: [ReevaluationRecordedClientEvent],
        lifecycleEvents: [ReevaluationRecordedLifecycleEvent],
        serverEvents: [ReevaluationRecordedServerEvent] = [],
        sequenceBeforeInputs: Int64? = nil,
        sequenceBeforeTickHandler: Int64? = nil,
        syncOutputs: [ReevaluationRecordedSyncOutput] = [],
        syncMarkers: [ReevaluationRecordedSyncMarker] = [],
        initialize: ReevaluationRecordedInitialize? = nil,
        passes: [ReevaluationRecordedPass] = [],
        serverInputs: [ReevaluationRecordedServerInput] = [],
        landFailure: LandFailure? = nil,
        rejected: [Int64] = []
    ) {
        self.tickId = tickId
        self.stateHash = stateHash
        self.actions = actions
        self.clientEvents = clientEvents
        self.lifecycleEvents = lifecycleEvents
        self.serverEvents = serverEvents
        self.sequenceBeforeInputs = sequenceBeforeInputs
        self.sequenceBeforeTickHandler = sequenceBeforeTickHandler
        self.syncOutputs = syncOutputs
        self.syncMarkers = syncMarkers
        self.initialize = initialize
        self.passes = passes
        self.serverInputs = serverInputs
        self.landFailure = landFailure
        self.rejected = rejected
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tickId = try container.decode(Int64.self, forKey: .tickId)
        stateHash = try container.decodeIfPresent(String.self, forKey: .stateHash)
        actions = try container.decode([ReevaluationRecordedAction].self, forKey: .actions)
        clientEvents = try container.decode([ReevaluationRecordedClientEvent].self, forKey: .clientEvents)
        lifecycleEvents = try container.decode([ReevaluationRecordedLifecycleEvent].self, forKey: .lifecycleEvents)
        serverEvents = try container.decodeIfPresent([ReevaluationRecordedServerEvent].self, forKey: .serverEvents) ?? []
        sequenceBeforeInputs = try container.decodeIfPresent(Int64.self, forKey: .sequenceBeforeInputs)
        sequenceBeforeTickHandler = try container.decodeIfPresent(Int64.self, forKey: .sequenceBeforeTickHandler)
        syncOutputs = try container.decodeIfPresent([ReevaluationRecordedSyncOutput].self, forKey: .syncOutputs) ?? []
        syncMarkers = try container.decodeIfPresent([ReevaluationRecordedSyncMarker].self, forKey: .syncMarkers) ?? []
        initialize = try container.decodeIfPresent(ReevaluationRecordedInitialize.self, forKey: .initialize)
        passes = try container.decodeIfPresent([ReevaluationRecordedPass].self, forKey: .passes) ?? []
        serverInputs = try container.decodeIfPresent([ReevaluationRecordedServerInput].self, forKey: .serverInputs) ?? []
        landFailure = try container.decodeIfPresent(LandFailure.self, forKey: .landFailure)
        rejected = try container.decodeIfPresent([Int64].self, forKey: .rejected) ?? []
    }

    /// The frame's sequence watermarks, or nil when the frame carries none (older records, tickless lands).
    public var sequenceWatermarks: ReevaluationSequenceWatermarks? {
        guard sequenceBeforeInputs != nil || sequenceBeforeTickHandler != nil else { return nil }
        return ReevaluationSequenceWatermarks(
            beforeInputs: sequenceBeforeInputs,
            beforeTickHandler: sequenceBeforeTickHandler
        )
    }

    /// Copy with replaced contents; the watermarks are carried over unless new values are given.
    func replacing(
        stateHash: String?? = nil,
        actions: [ReevaluationRecordedAction]? = nil,
        clientEvents: [ReevaluationRecordedClientEvent]? = nil,
        lifecycleEvents: [ReevaluationRecordedLifecycleEvent]? = nil,
        serverEvents: [ReevaluationRecordedServerEvent]? = nil,
        sequenceBeforeInputs: Int64? = nil,
        sequenceBeforeTickHandler: Int64? = nil,
        syncOutputs: [ReevaluationRecordedSyncOutput]? = nil,
        syncMarkers: [ReevaluationRecordedSyncMarker]? = nil,
        initialize: ReevaluationRecordedInitialize? = nil,
        passes: [ReevaluationRecordedPass]? = nil,
        serverInputs: [ReevaluationRecordedServerInput]? = nil,
        landFailure: LandFailure? = nil,
        rejected: [Int64]? = nil
    ) -> ReevaluationTickFrame {
        ReevaluationTickFrame(
            tickId: tickId,
            stateHash: stateHash ?? self.stateHash,
            actions: actions ?? self.actions,
            clientEvents: clientEvents ?? self.clientEvents,
            lifecycleEvents: lifecycleEvents ?? self.lifecycleEvents,
            serverEvents: serverEvents ?? self.serverEvents,
            sequenceBeforeInputs: sequenceBeforeInputs ?? self.sequenceBeforeInputs,
            sequenceBeforeTickHandler: sequenceBeforeTickHandler ?? self.sequenceBeforeTickHandler,
            syncOutputs: syncOutputs ?? self.syncOutputs,
            syncMarkers: syncMarkers ?? self.syncMarkers,
            initialize: initialize ?? self.initialize,
            passes: passes ?? self.passes,
            serverInputs: serverInputs ?? self.serverInputs,
            landFailure: landFailure ?? self.landFailure,
            rejected: rejected ?? self.rejected
        )
    }

    private enum CodingKeys: String, CodingKey {
        case tickId, stateHash, actions, clientEvents, lifecycleEvents, serverEvents
        case sequenceBeforeInputs, sequenceBeforeTickHandler
        case syncOutputs, syncMarkers, initialize, passes, serverInputs, landFailure, rejected
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tickId, forKey: .tickId)
        try container.encodeIfPresent(stateHash, forKey: .stateHash)
        try container.encode(actions, forKey: .actions)
        try container.encode(clientEvents, forKey: .clientEvents)
        try container.encode(lifecycleEvents, forKey: .lifecycleEvents)
        try container.encode(serverEvents, forKey: .serverEvents)
        try container.encodeIfPresent(sequenceBeforeInputs, forKey: .sequenceBeforeInputs)
        try container.encodeIfPresent(sequenceBeforeTickHandler, forKey: .sequenceBeforeTickHandler)
        // Omitted when empty, so frames without a sync stream stay as before.
        if !syncOutputs.isEmpty { try container.encode(syncOutputs, forKey: .syncOutputs) }
        if !syncMarkers.isEmpty { try container.encode(syncMarkers, forKey: .syncMarkers) }
        try container.encodeIfPresent(initialize, forKey: .initialize)
        // Omitted when empty, so tick lands' frames stay as before.
        if !passes.isEmpty { try container.encode(passes, forKey: .passes) }
        // Omitted when empty, so frames without server inputs stay as before.
        if !serverInputs.isEmpty { try container.encode(serverInputs, forKey: .serverInputs) }
        try container.encodeIfPresent(landFailure, forKey: .landFailure)
        // Omitted when empty, so a frame with nothing rejected stays as before.
        if !rejected.isEmpty { try container.encode(rejected, forKey: .rejected) }
    }
}

/// Everything one keeper turn recorded for a tick, submitted with
/// `ReevaluationRecorder.recordTick(_:)`.
public struct ReevaluationTickRecord: Sendable {
    public let tickId: Int64
    public var actions: [ReevaluationRecordedAction]
    public var clientEvents: [ReevaluationRecordedClientEvent]
    public var lifecycleEvents: [ReevaluationRecordedLifecycleEvent]
    public var serverEvents: [ReevaluationRecordedServerEvent]
    public var stateHash: String?
    public var stateSnapshot: StateSnapshot?
    public var sequenceBeforeInputs: Int64?
    public var sequenceBeforeTickHandler: Int64?
    public var syncOutputs: [ReevaluationRecordedSyncOutput]
    public var syncMarkers: [ReevaluationRecordedSyncMarker]
    public var initialize: ReevaluationRecordedInitialize?
    /// A tickless land's passes in this record, in live order (`ReevaluationRecordedPass`).
    public var passes: [ReevaluationRecordedPass]
    /// Server inputs applied in this record's turn (#387).
    public var serverInputs: [ReevaluationRecordedServerInput]
    /// The failure that ended the land (#535 D9), recorded once, in the failing segment.
    public var landFailure: LandFailure?
    /// A tick land's refused inputs in this record (#586; a tickless land's are on its pass).
    public var rejected: [Int64]

    public init(
        tickId: Int64,
        actions: [ReevaluationRecordedAction] = [],
        clientEvents: [ReevaluationRecordedClientEvent] = [],
        lifecycleEvents: [ReevaluationRecordedLifecycleEvent] = [],
        serverEvents: [ReevaluationRecordedServerEvent] = [],
        stateHash: String? = nil,
        stateSnapshot: StateSnapshot? = nil,
        sequenceBeforeInputs: Int64? = nil,
        sequenceBeforeTickHandler: Int64? = nil,
        syncOutputs: [ReevaluationRecordedSyncOutput] = [],
        syncMarkers: [ReevaluationRecordedSyncMarker] = [],
        initialize: ReevaluationRecordedInitialize? = nil,
        passes: [ReevaluationRecordedPass] = [],
        serverInputs: [ReevaluationRecordedServerInput] = [],
        landFailure: LandFailure? = nil,
        rejected: [Int64] = []
    ) {
        self.tickId = tickId
        self.actions = actions
        self.clientEvents = clientEvents
        self.lifecycleEvents = lifecycleEvents
        self.serverEvents = serverEvents
        self.stateHash = stateHash
        self.stateSnapshot = stateSnapshot
        self.sequenceBeforeInputs = sequenceBeforeInputs
        self.sequenceBeforeTickHandler = sequenceBeforeTickHandler
        self.syncOutputs = syncOutputs
        self.syncMarkers = syncMarkers
        self.initialize = initialize
        self.passes = passes
        self.serverInputs = serverInputs
        self.landFailure = landFailure
        self.rejected = rejected
    }
}

extension ReevaluationTickRecord {
    /// No inputs, server events, hash or watermarks.
    public var isEmpty: Bool {
        actions.isEmpty && clientEvents.isEmpty && lifecycleEvents.isEmpty && serverEvents.isEmpty
            && stateHash == nil && sequenceBeforeInputs == nil && sequenceBeforeTickHandler == nil
            && syncOutputs.isEmpty && syncMarkers.isEmpty && initialize == nil && passes.isEmpty
            && serverInputs.isEmpty && landFailure == nil && rejected.isEmpty
    }
}

extension ReevaluationTickFrame {
    /// This frame with `record` merged in: lists (passes included) appended, hash and
    /// watermarks set when present.
    func merging(_ record: ReevaluationTickRecord) -> ReevaluationTickFrame {
        replacing(
            stateHash: record.stateHash.map { .some($0) },
            actions: actions + record.actions,
            clientEvents: clientEvents + record.clientEvents,
            lifecycleEvents: lifecycleEvents + record.lifecycleEvents,
            serverEvents: serverEvents + record.serverEvents,
            sequenceBeforeInputs: record.sequenceBeforeInputs,
            sequenceBeforeTickHandler: record.sequenceBeforeTickHandler,
            syncOutputs: syncOutputs + record.syncOutputs,
            syncMarkers: syncMarkers + record.syncMarkers,
            initialize: record.initialize,
            passes: passes + record.passes,
            serverInputs: serverInputs + record.serverInputs,
            landFailure: record.landFailure,
            rejected: rejected + record.rejected
        )
    }
}

/// Recorded action for re-evaluation.
public struct ReevaluationRecordedAction: Codable, Sendable {
    public let kind: String // "action"
    public let sequence: Int64
    public let typeIdentifier: String
    /// The payload's bytes as the live decoder read them (#700 K1a, format 3.7), in
    /// `payloadEncoding`: `bin` in the record, base64 in its JSON view. Empty in a record before
    /// 3.7, whose payload is a tree (`legacyPayload`).
    public let payload: Data
    /// The encoding of `payload`. The record leaves it out when it equals the header's
    /// (`ReevaluationRecordMetadata.payloadEncoding`, `json` when absent), and a reader fills it in
    /// from the header in force when the entry is read. Nil in a record before 3.7.
    public let payloadEncoding: RecordPayloadEncoding?
    /// The payload tree of a record before 3.7: read and listed, never replayed
    /// (`ReevaluationRecordVersion.minimumReplayable`).
    package let legacyPayload: AnyCodable?
    public let playerID: String
    public let clientID: String
    public let sessionID: String
    public let resolverOutputs: [String: ReevaluationRecordedResolverOutput]
    public let resolvedAtTick: Int64
    
    public init(
        kind: String,
        sequence: Int64,
        typeIdentifier: String,
        payload: Data,
        payloadEncoding: RecordPayloadEncoding?,
        playerID: String,
        clientID: String,
        sessionID: String,
        resolverOutputs: [String: ReevaluationRecordedResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.init(
            kind: kind, sequence: sequence, typeIdentifier: typeIdentifier, payload: payload,
            payloadEncoding: payloadEncoding, legacyPayload: nil, playerID: playerID, clientID: clientID,
            sessionID: sessionID, resolverOutputs: resolverOutputs, resolvedAtTick: resolvedAtTick
        )
    }

    package init(
        kind: String,
        sequence: Int64,
        typeIdentifier: String,
        payload: Data,
        payloadEncoding: RecordPayloadEncoding?,
        legacyPayload: AnyCodable?,
        playerID: String,
        clientID: String,
        sessionID: String,
        resolverOutputs: [String: ReevaluationRecordedResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.kind = kind
        self.sequence = sequence
        self.typeIdentifier = typeIdentifier
        self.payload = payload
        self.payloadEncoding = payloadEncoding
        self.legacyPayload = legacyPayload
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.resolverOutputs = resolverOutputs
        self.resolvedAtTick = resolvedAtTick
    }

    private enum CodingKeys: String, CodingKey {
        case kind, sequence, typeIdentifier, payload, payloadEncoding, playerID, clientID, sessionID
        case resolverOutputs, resolvedAtTick
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let payload = try RecordedPayloadField.decode(from: c, forKey: .payload)
        self.init(
            kind: try c.decode(String.self, forKey: .kind),
            sequence: try c.decode(Int64.self, forKey: .sequence),
            typeIdentifier: try c.decode(String.self, forKey: .typeIdentifier),
            payload: payload.bytes,
            payloadEncoding: try c.decodeIfPresent(RecordPayloadEncoding.self, forKey: .payloadEncoding),
            legacyPayload: payload.legacy,
            playerID: try c.decode(String.self, forKey: .playerID),
            clientID: try c.decode(String.self, forKey: .clientID),
            sessionID: try c.decode(String.self, forKey: .sessionID),
            resolverOutputs: try c.decode([String: ReevaluationRecordedResolverOutput].self, forKey: .resolverOutputs),
            resolvedAtTick: try c.decode(Int64.self, forKey: .resolvedAtTick)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(typeIdentifier, forKey: .typeIdentifier)
        try RecordedPayloadField.encode(bytes: payload, legacy: legacyPayload, into: &c, forKey: .payload)
        try c.encodeIfPresent(payloadEncoding, forKey: .payloadEncoding)
        try c.encode(playerID, forKey: .playerID)
        try c.encode(clientID, forKey: .clientID)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(resolverOutputs, forKey: .resolverOutputs)
        try c.encode(resolvedAtTick, forKey: .resolvedAtTick)
    }

    /// This entry with `payloadEncoding` set to `encoding`.
    package func with(payloadEncoding encoding: RecordPayloadEncoding?) -> Self {
        Self(
            kind: kind, sequence: sequence, typeIdentifier: typeIdentifier, payload: payload,
            payloadEncoding: encoding, legacyPayload: legacyPayload, playerID: playerID, clientID: clientID,
            sessionID: sessionID, resolverOutputs: resolverOutputs, resolvedAtTick: resolvedAtTick
        )
    }
}

/// A recorded action's or client event's `payload` field: `bin` (3.7) or a tree (before 3.7).
enum RecordedPayloadField {
    /// The bytes, or the tree of a record before 3.7. In canonical MessagePack the two can't be
    /// confused: only a `bin` decodes as `CanonicalBinary`. In JSON a 3.7 payload is a base64
    /// string and a tree before 3.7 is the payload's object, since every payload type is a struct.
    static func decode<K: CodingKey>(
        from container: KeyedDecodingContainer<K>, forKey key: K
    ) throws -> (bytes: Data, legacy: AnyCodable?) {
        if let binary = try? container.decode(CanonicalBinary.self, forKey: key) {
            return (binary.bytes, nil)
        }
        return (Data(), try container.decode(AnyCodable.self, forKey: key))
    }

    static func encode<K: CodingKey>(
        bytes: Data, legacy: AnyCodable?, into container: inout KeyedEncodingContainer<K>, forKey key: K
    ) throws {
        if let legacy {
            try container.encode(legacy, forKey: key)
        } else {
            try container.encode(CanonicalBinary(bytes), forKey: key)
        }
    }
}

/// A recorded server input (#387, record format 3.2): applied with the system identity, so no
/// player, client or session is recorded.
public struct ReevaluationRecordedServerInput: Codable, Sendable, Equatable {
    public let kind: String // "serverInput"
    public let sequence: Int64
    public let typeIdentifier: String
    /// The payload's canonical MessagePack bytes, the bytes live decoded (#700 K1a, K1-Q4 (a)),
    /// whatever the header's `payloadEncoding` says: `bin` in the record, base64 in its JSON view.
    /// Empty in a record before 3.7, whose payload is a tree (`legacyPayload`).
    public let payload: Data
    /// The payload tree of a record before 3.7: read and listed, never replayed.
    package let legacyPayload: AnyCodable?
    public let resolvedAtTick: Int64

    public init(sequence: Int64, typeIdentifier: String, payload: Data, resolvedAtTick: Int64) {
        self.init(sequence: sequence, typeIdentifier: typeIdentifier, payload: payload, legacyPayload: nil, resolvedAtTick: resolvedAtTick)
    }

    package init(sequence: Int64, typeIdentifier: String, payload: Data, legacyPayload: AnyCodable?, resolvedAtTick: Int64) {
        self.kind = "serverInput"
        self.sequence = sequence
        self.typeIdentifier = typeIdentifier
        self.payload = payload
        self.legacyPayload = legacyPayload
        self.resolvedAtTick = resolvedAtTick
    }

    private enum CodingKeys: String, CodingKey {
        case kind, sequence, typeIdentifier, payload, resolvedAtTick
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let payload = try RecordedPayloadField.decode(from: c, forKey: .payload)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.sequence = try c.decode(Int64.self, forKey: .sequence)
        self.typeIdentifier = try c.decode(String.self, forKey: .typeIdentifier)
        self.payload = payload.bytes
        self.legacyPayload = payload.legacy
        self.resolvedAtTick = try c.decode(Int64.self, forKey: .resolvedAtTick)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(typeIdentifier, forKey: .typeIdentifier)
        try RecordedPayloadField.encode(bytes: payload, legacy: legacyPayload, into: &c, forKey: .payload)
        try c.encode(resolvedAtTick, forKey: .resolvedAtTick)
    }

    /// Equal when every recorded field is: the payload's bytes too, and a payload read as a tree
    /// (a record before 3.7) never equals one held as bytes.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.sequence == rhs.sequence && lhs.typeIdentifier == rhs.typeIdentifier
            && lhs.payload == rhs.payload && lhs.resolvedAtTick == rhs.resolvedAtTick
            && legacyPayloadsEqual(lhs.legacyPayload, rhs.legacyPayload)
    }

    /// Two trees compare by their canonical bytes; a tree and no tree differ. A tree that has no
    /// canonical bytes (a `Set`, NaN, or one too deep) equals nothing, itself included: it errs
    /// toward "different", so two trees that can't be compared never pass as the same.
    private static func legacyPayloadsEqual(_ lhs: AnyCodable?, _ rhs: AnyCodable?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (l?, r?):
            guard let left = try? CanonicalMessagePack.encode(l), let right = try? CanonicalMessagePack.encode(r) else {
                return false
            }
            return left == right
        default: return false
        }
    }
}

/// Recorded client event for re-evaluation.
public struct ReevaluationRecordedClientEvent: Codable, Sendable {
    public let kind: String // "clientEvent"
    public let sequence: Int64
    public let typeIdentifier: String
    /// As `ReevaluationRecordedAction.payload`.
    public let payload: Data
    /// As `ReevaluationRecordedAction.payloadEncoding`.
    public let payloadEncoding: RecordPayloadEncoding?
    /// As `ReevaluationRecordedAction.legacyPayload`.
    package let legacyPayload: AnyCodable?
    public let playerID: String
    public let clientID: String
    public let sessionID: String
    public let resolvedAtTick: Int64
    
    public init(
        kind: String,
        sequence: Int64,
        typeIdentifier: String,
        payload: Data,
        payloadEncoding: RecordPayloadEncoding?,
        playerID: String,
        clientID: String,
        sessionID: String,
        resolvedAtTick: Int64
    ) {
        self.init(
            kind: kind, sequence: sequence, typeIdentifier: typeIdentifier, payload: payload,
            payloadEncoding: payloadEncoding, legacyPayload: nil, playerID: playerID, clientID: clientID,
            sessionID: sessionID, resolvedAtTick: resolvedAtTick
        )
    }

    package init(
        kind: String,
        sequence: Int64,
        typeIdentifier: String,
        payload: Data,
        payloadEncoding: RecordPayloadEncoding?,
        legacyPayload: AnyCodable?,
        playerID: String,
        clientID: String,
        sessionID: String,
        resolvedAtTick: Int64
    ) {
        self.kind = kind
        self.sequence = sequence
        self.typeIdentifier = typeIdentifier
        self.payload = payload
        self.payloadEncoding = payloadEncoding
        self.legacyPayload = legacyPayload
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.resolvedAtTick = resolvedAtTick
    }

    private enum CodingKeys: String, CodingKey {
        case kind, sequence, typeIdentifier, payload, payloadEncoding, playerID, clientID, sessionID, resolvedAtTick
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let payload = try RecordedPayloadField.decode(from: c, forKey: .payload)
        self.init(
            kind: try c.decode(String.self, forKey: .kind),
            sequence: try c.decode(Int64.self, forKey: .sequence),
            typeIdentifier: try c.decode(String.self, forKey: .typeIdentifier),
            payload: payload.bytes,
            payloadEncoding: try c.decodeIfPresent(RecordPayloadEncoding.self, forKey: .payloadEncoding),
            legacyPayload: payload.legacy,
            playerID: try c.decode(String.self, forKey: .playerID),
            clientID: try c.decode(String.self, forKey: .clientID),
            sessionID: try c.decode(String.self, forKey: .sessionID),
            resolvedAtTick: try c.decode(Int64.self, forKey: .resolvedAtTick)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(typeIdentifier, forKey: .typeIdentifier)
        try RecordedPayloadField.encode(bytes: payload, legacy: legacyPayload, into: &c, forKey: .payload)
        try c.encodeIfPresent(payloadEncoding, forKey: .payloadEncoding)
        try c.encode(playerID, forKey: .playerID)
        try c.encode(clientID, forKey: .clientID)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(resolvedAtTick, forKey: .resolvedAtTick)
    }

    /// This entry with `payloadEncoding` set to `encoding`.
    package func with(payloadEncoding encoding: RecordPayloadEncoding?) -> Self {
        Self(
            kind: kind, sequence: sequence, typeIdentifier: typeIdentifier, payload: payload,
            payloadEncoding: encoding, legacyPayload: legacyPayload, playerID: playerID, clientID: clientID,
            sessionID: sessionID, resolvedAtTick: resolvedAtTick
        )
    }
}

/// Recorded server event for re-evaluation.
public struct ReevaluationRecordedServerEvent: Codable, Sendable {
    public let kind: String // "serverEvent"
    public let sequence: Int64
    public let tickId: Int64
    public let typeIdentifier: String
    public let payload: AnyCodable
    public let target: ReevaluationEventTargetRecord
    
    public init(
        kind: String,
        sequence: Int64,
        tickId: Int64,
        typeIdentifier: String,
        payload: AnyCodable,
        target: ReevaluationEventTargetRecord
    ) {
        self.kind = kind
        self.sequence = sequence
        self.tickId = tickId
        self.typeIdentifier = typeIdentifier
        self.payload = payload
        self.target = target
    }
}

/// Serializable representation of EventTarget.
public struct ReevaluationEventTargetRecord: Codable, Sendable {
    public let kind: String // "all" | "player" | "client" | "session" | "players"
    public let ids: [String]
    
    public init(kind: String, ids: [String]) {
        self.kind = kind
        self.ids = ids
    }
    
    /// Convert EventTarget to ReevaluationEventTargetRecord.
    public static func from(_ target: EventTarget) -> ReevaluationEventTargetRecord {
        switch target {
        case .all:
            return ReevaluationEventTargetRecord(kind: "all", ids: [])
        case .player(let playerID):
            return ReevaluationEventTargetRecord(kind: "player", ids: [playerID.rawValue])
        case .client(let clientID):
            return ReevaluationEventTargetRecord(kind: "client", ids: [clientID.rawValue])
        case .session(let sessionID):
            return ReevaluationEventTargetRecord(kind: "session", ids: [sessionID.rawValue])
        case .players(let playerIDs):
            return ReevaluationEventTargetRecord(kind: "players", ids: playerIDs.map { $0.rawValue })
        }
    }

    /// The recorded target as an `EventTarget`, for replay (#641). It accepts exactly what
    /// `from(_:)` writes: `all` with no IDs; `player`, `client` or `session` with one ID; and
    /// `players` with any number of IDs, where none is a target with no recipients, as it was
    /// live. Anything else didn't come from a live run and throws
    /// `ReevaluationRecordContentError.malformedEventTarget`, so replay never widens a targeted
    /// event to every client.
    public func eventTarget() throws -> EventTarget {
        switch (kind, ids.count) {
        case ("all", 0):
            return .all
        case ("player", 1):
            return .player(PlayerID(ids[0]))
        case ("client", 1):
            return .client(ClientID(ids[0]))
        case ("session", 1):
            return .session(SessionID(ids[0]))
        case ("players", _):
            return .players(ids.map { PlayerID($0) })
        default:
            throw ReevaluationRecordContentError.malformedEventTarget(kind: kind, idCount: ids.count)
        }
    }
}

private enum OptionalTypeHelper {
    static func wrappedType(of type: Any.Type) -> Any.Type? {
        (type as? any OptionalTypeProbe.Type)?.wrappedType
    }
}

extension ReevaluationTickRecord {
    /// This record with each action's and client event's `payloadEncoding` left out where it equals
    /// `header`, as the record writes it (#700 K1a).
    package func payloadEncodings(strippedAgainst header: RecordPayloadEncoding) -> ReevaluationTickRecord {
        var record = self
        record.actions = actions.map { $0.payloadEncoding == header ? $0.with(payloadEncoding: nil) : $0 }
        record.clientEvents = clientEvents.map { $0.payloadEncoding == header ? $0.with(payloadEncoding: nil) : $0 }
        return record
    }

    /// This record with each 3.7 entry's missing `payloadEncoding` filled in from `header`, the
    /// header in force where the record was read. A tree from before 3.7 keeps none.
    package func payloadEncodings(resolvedAgainst header: RecordPayloadEncoding) -> ReevaluationTickRecord {
        var record = self
        record.actions = actions.map { $0.payloadEncoding == nil && $0.legacyPayload == nil ? $0.with(payloadEncoding: header) : $0 }
        record.clientEvents = clientEvents.map { $0.payloadEncoding == nil && $0.legacyPayload == nil ? $0.with(payloadEncoding: header) : $0 }
        return record
    }
}
