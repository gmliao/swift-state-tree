// The canary for the unspecialized-step detector (#1097 PR C). Delete this file with the detector.

import Foundation

/// The canary for the unspecialized-step detector (``TurnDiagnostics``) in KeeperStepBench's
/// fatal job (#1097 PR C). It is generic on purpose, and library code never instantiates it.
///
/// Since #1097 PR C, the keeper's core (`LiveLandTurns`) is concrete, so a bench run in the
/// detector's build that ends with no report proves nothing about the detector by itself. The
/// bench's `canary` mode instantiates this actor from its own module: a generic actor declared
/// here, instantiated elsewhere, which runs its step path unspecialized. So it must report in the
/// detector's build, once, and must not report where the detector is compiled out. Package
/// access only: not public API.
package actor TurnsUnspecializedCanary<Value: PlainData & Sendable>: TurnActor {
    package let core = TurnCore(
        TurnsUnspecializedCanaryMachine<Value>(), queueLimit: 16, maxReleasesPerBatch: 16, clock: SystemTurnClock()
    )

    package init() {}

    @concurrent package nonisolated func perform(_ effect: Never) async -> TurnsUnspecializedCanaryMachine<Value>.Input? {}

    package func flush(_ outputs: consuming [Never]) {}

    /// One step: stores `value` and answers it.
    package func ping(_ value: Value) async throws -> Value {
        try await sendAndWait(.ping(value), cancellation: .ignoresCancel)
    }
}

/// The canary's machine: one input, which stores its value and answers it.
@PlainData
package struct TurnsUnspecializedCanaryMachine<Value: PlainData & Sendable>: TurnMachine {
    /// Written by hand: `@TurnMachine` refuses a generic machine, and its opt-out says the
    /// machine is instantiated only in its own module, which the canary isn't (the bench
    /// instantiates it from another module on purpose).
    package static func _turnMachineCheck() {}

    package enum Input: Sendable {
        case ping(Value)
    }

    package typealias Effect = Never
    package typealias Output = Never
    package typealias Key = Int
    package typealias Reply = Value

    package var last: Value?

    package init() {
        last = nil
    }

    package mutating func handle(_ input: Input, _ turn: inout Turn<TurnsUnspecializedCanaryMachine<Value>>) {
        switch input {
        case .ping(let value):
            last = value
            if let caller = turn.input { turn.reply(to: caller, .success(value)) }
        }
    }
}
