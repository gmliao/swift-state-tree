// Tests/SwiftStateTreeTransportTests/AdapterErrorMappingTests.swift
//
// The code and message an action or a join failure is answered with (#554 X4), without an adapter.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

private struct MappingError: Error, LocalizedError, CustomStringConvertible {
    let text: String
    var errorDescription: String? { text }
    var description: String { "MappingError(\(text))" }
}

@Suite("The adapter's error mappings (#554)")
struct AdapterErrorMappingTests {
    @Test("An unregistered action names its type; any other action error is a handler error with its description")
    func actionErrors() {
        let unregistered = AdapterErrorMapping.mapActionError(LandError.actionNotRegistered, actionType: "Move")
        #expect(unregistered.code == .actionNotRegistered)
        #expect(unregistered.message == "Action not registered: Move")

        let otherLandError = AdapterErrorMapping.mapActionError(LandError.invalidActionType, actionType: "Move")
        #expect(otherLandError.code == .actionHandlerError)
        #expect(otherLandError.message == "\(LandError.invalidActionType)")

        let thrown = AdapterErrorMapping.mapActionError(MappingError(text: "boom"), actionType: "Move")
        #expect(thrown.code == .actionHandlerError)
        #expect(thrown.message == "MappingError(boom)")
    }

    @Test("A join failure whose description says full is a full room; any other is a deny with its description")
    func joinFailures() {
        let full = AdapterErrorMapping.mapJoinFailure(MappingError(text: "Land is FULL"))
        #expect(full.0 == .joinRoomFull)
        #expect(full.1 == "Room is full")

        let denied = AdapterErrorMapping.mapJoinFailure(MappingError(text: "not invited"))
        #expect(denied.0 == .joinDenied)
        #expect(denied.1 == "MappingError(not invited)")

        // The keeper's refusal of a join by name (#1097 step 6): the router's code and text.
        let alreadyJoined = AdapterErrorMapping.mapJoinFailure(JoinError.alreadyJoined)
        #expect(alreadyJoined.0 == .joinAlreadyJoined)
        #expect(alreadyJoined.1 == "The player is already joined from another session: retry after that session ends")
    }

    /// Every `JoinError` is answered on the adapter's own join path with the code and text the
    /// router sends for it: a custom refusal with its own message, a full room as a full room.
    /// `JoinError` isn't `LocalizedError`, so the text check for "full" never matches one of its
    /// cases; before this, `.custom("msg")` went out as `custom("msg")` and `.roomIsFull` as a
    /// plain deny.
    @Test("A JoinError is answered with the router's code and text for its case", arguments: [
        (JoinError.custom("Not on the guest list"), ErrorCode.joinDenied, "Not on the guest list"),
        // A custom refusal whose text says "full" still goes out with its own text, not as a full room.
        (.custom("Account fully suspended"), .joinDenied, "Account fully suspended"),
        (.roomIsFull, .joinRoomFull, "Land is full"),
        (.levelTooLow(required: 7), .joinDenied, "Level too low (required: 7)"),
        (.banned, .joinDenied, "You are banned from this land"),
        (.landShuttingDown, .joinDenied, "Land is shutting down, retry the join"),
        (.superseded, .joinDenied, "Join superseded by a newer join of the player"),
        (.alreadyJoined, .joinAlreadyJoined, "The player is already joined from another session: retry after that session ends"),
    ])
    func joinErrorCases(error: JoinError, code: ErrorCode, message: String) {
        let mapped = AdapterErrorMapping.mapJoinFailure(error)
        #expect(mapped.0 == code)
        #expect(mapped.1 == message)
    }
}
