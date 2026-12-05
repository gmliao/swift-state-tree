// Tests/SwiftStateTreeTests/ActionHandlerIndexTests.swift
//
// #700 K1b-1, F9: a queued action names its handler by a position in the land's handlers. The
// position is meaningful only in this process, so the type isn't Codable (pinned here, in the
// package: the must-not-compile harness builds an external package, which can't name a package
// type). An index outside the handlers is skipped at apply, with a log, as a missing handler is.

import Foundation
import Testing
@testable import SwiftStateTree

@Payload
struct HandlerIndexCodableControl: ActionPayload {
    typealias Response = HandlerIndexAck
    let n: Int
}

@Payload
struct HandlerIndexAck: ResponsePayload {
    let n: Int
}

@StateNodeBuilder
struct HandlerIndexState: StateNodeProtocol {
    @Sync(.broadcast)
    var applied: [Int] = []

    public init() {}
}

@Suite("A queued action's handler index (#700 K1b-1, F9)")
struct ActionHandlerIndexTests {
    @Test("The index isn't Codable; a Codable type passes the same casts")
    func handlerIndexIsNotCodable() {
        #expect(!(ActionHandlerIndex.self is any Encodable.Type))
        #expect(!(ActionHandlerIndex.self is any Decodable.Type))
        // Positive control: the casts do find a conformance when there is one.
        #expect(HandlerIndexCodableControl.self is any Encodable.Type)
        #expect(HandlerIndexCodableControl.self is any Decodable.Type)
    }

}

