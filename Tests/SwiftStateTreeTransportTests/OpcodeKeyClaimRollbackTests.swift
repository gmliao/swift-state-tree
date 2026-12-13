// Tests/SwiftStateTreeTransportTests/OpcodeKeyClaimRollbackTests.swift
//
// #1059: a frame the opcode encoders throw on sent nothing, so the dynamic-key slots it claimed
// are rolled back. The scope's next diff defines its keys again instead of sending a bare slot
// the receiver can't resolve.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@Suite("Opcode encoders roll back a thrown frame's key claims (#1059)")
struct OpcodeKeyClaimRollbackTests {
    private static let pathHashes: [String: UInt32] = ["players.*": 7]

    private static func encoder(_ kind: String) -> any StateUpdateEncoder {
        kind == "json"
            ? OpcodeJSONStateUpdateEncoder(pathHasher: PathHasher(pathHashes: pathHashes))
            : TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack, pathIndex: false, fieldMerge: false)
                .makeStateUpdateEncoder(pathHashes: pathHashes)
    }

    /// A value nested past every encoding's bound: its frame throws.
    private static var tooDeep: SnapshotValue {
        var value = SnapshotValue.int(1)
        for _ in 0..<80 { value = .array([value]) }
        return value
    }

    @Test("After a frame that throws, the same scope's next diff defines the key it claimed", arguments: ["json", "messagepack"])
    func thrownFrameLeavesTheKeyUndefined(kind: String) throws {
        let encoder = Self.encoder(kind)
        let player = PlayerID("viewer")
        #expect(throws: (any Error).self, "the deep frame didn't throw") {
            try encoder.encode(update: .diff([StatePatch(path: "/players/alice", operation: .set(Self.tooDeep))]), landID: "rollback", playerID: player)
        }
        let next = try encoder.encode(update: .diff([StatePatch(path: "/players/alice", operation: .set(.int(2)))]), landID: "rollback", playerID: player)
        if kind == "json" {
            // Slot 0, defined: `[0,"alice"]`, not a bare `0`.
            #expect(String(decoding: next, as: UTF8.self) == #"[2,[7,[0,"alice"],1,2]]"#, "\(String(decoding: next, as: UTF8.self))")
        } else {
            let hex = next.map { String(format: "%02x", $0) }.joined()
            #expect(hex.contains("616c696365"), "the diff carries no definition of \"alice\": \(hex)")
        }
    }

    @Test("Keys a frame before the thrown one defined stay defined", arguments: ["json", "messagepack"])
    func earlierDefinitionsSurvive(kind: String) throws {
        let encoder = Self.encoder(kind)
        let player = PlayerID("viewer")
        _ = try encoder.encode(update: .diff([StatePatch(path: "/players/bob", operation: .set(.int(1)))]), landID: "rollback", playerID: player)
        #expect(throws: (any Error).self) {
            try encoder.encode(update: .diff([
                StatePatch(path: "/players/bob", operation: .set(.int(3))),
                StatePatch(path: "/players/alice", operation: .set(Self.tooDeep)),
            ]), landID: "rollback", playerID: player)
        }
        let next = try encoder.encode(update: .diff([
            StatePatch(path: "/players/alice", operation: .set(.int(2))),
            StatePatch(path: "/players/bob", operation: .set(.int(4))),
        ]), landID: "rollback", playerID: player)
        if kind == "json" {
            // bob keeps slot 0 as a bare slot; alice gets slot 1 with its definition.
            let text = String(decoding: next, as: UTF8.self)
            #expect(text.contains(#"[1,"alice"]"#), "\(text)")
            #expect(!text.contains(#""bob""#), "bob was defined again: \(text)")
        } else {
            let hex = next.map { String(format: "%02x", $0) }.joined()
            #expect(hex.contains("616c696365"), "\(hex)")
            #expect(!hex.contains("626f62"), "bob was defined again: \(hex)")
        }
    }
}
