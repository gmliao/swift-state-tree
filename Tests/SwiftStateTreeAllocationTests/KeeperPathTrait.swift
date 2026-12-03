// Tests/SwiftStateTreeAllocationTests/KeeperPathTrait.swift
//
// `.actorPath`: runs a test, or every test of a suite, with live keepers built on today's actor
// path (`LandKeeperTesting.path = .actor`). The differential compares the turn core against that
// path, so its suites keep it as their reference after the cutover (#700 K2-2 4d-5) until K2-3
// deletes it. A case that needs a live keeper on the core sets `.core` itself (`withValue`
// inside wins). Each test target that uses the trait has its own copy of this file (the trait
// needs Testing, which the shared support target doesn't import).

import Testing
@testable import SwiftStateTree

struct KeeperActorPathTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await LandKeeperTesting.$path.withValue(.actor) {
            try await function()
        }
    }
}

extension Trait where Self == KeeperActorPathTrait {
    /// Live keepers built on the actor path (`LandKeeperTesting.path = .actor`) for a test or
    /// every test of a suite: the differential's reference.
    static var actorPath: Self { Self() }
}
