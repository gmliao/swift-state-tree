// The keeper's sub-models (#1382, Notes/design/keeper-submodels.md): a struct inside
// `KeeperModel` that owns one group's data and keeps its invariants. Its fields change only
// through its own methods; inputs come in as parameters and effects go out as return values; it
// holds no `KeeperTurnSide`, `KeeperBehavior`, logger or probe.

import SwiftStateTurns

/// A keeper sub-model. Conform with `@PlainData @SubModel`, never by hand.
package protocol KeeperSubModel: Sendable {
    /// The invariants that don't hold, one line each; empty when all hold. Read at the end of
    /// every core step when a test hook is installed (`KeeperSubModelReport`).
    func invariantViolations() -> [String]
}

/// Writes the `KeeperSubModel` conformance, and refuses a stored property that isn't `let`,
/// `private var` or `private(set) var`, and a type without `@PlainData` beside it. Keep the
/// sub-model in a file of its own, with no `fileprivate`: then the compiler rejects every write
/// from outside its methods.
@attached(extension, conformances: KeeperSubModel)
package macro SubModel() = #externalMacro(module: "SwiftStateTreeMacros", type: "SubModelMacro")

/// What a core step's end reports to the test hook: every sub-model the model stores and its
/// broken invariants. `found` lets a test assert the set (a sub-model nested in another struct,
/// held as an optional, or missing its conformance isn't found).
package struct KeeperSubModelReport: Sendable {
    /// The step's route (the input's name, or `query`).
    package let route: String
    /// The labels of the model's stored properties that are sub-models.
    package let found: [String]
    /// `<label>: <violation>`, one per broken invariant.
    package let violations: [String]
    /// The model-level invariants that tie sub-models and the rest of the model together
    /// (`crossInvariantViolations`), `model: <violation>` each. Report-only: no harness fails on
    /// them until each holds at every step end on the path that checks it.
    package var crossViolations: [String] = []
}

extension KeeperModel {
    /// Tests: the sub-models' invariants at a step's end (#1382). Every machine entry opens with
    /// `defer { reportSubModels(…) }` (`scripts/lint-submodels.py`, rule `entry`), so every step
    /// kind reports, whatever way it exits. Unset, it is one optional load: `route` is a
    /// non-escaping autoclosure, built only when the hook is set. The hooks come through
    /// `withTestHooksIfBound`, never the side store itself (ModelHoldsLintTests' side-store rule).
    func reportSubModels(_ behavior: KeeperBehavior, route: @autoclosure () -> String) {
        guard let report = withTestHooksIfBound(behavior, { $0.subModelReport }) ?? nil else { return }
        var built = subModelReport(route: route())
        built.crossViolations = crossInvariantViolations(behavior).map { "model: \($0)" }
        report(built)
    }

    /// The model-level invariants (#1382 §6, layer 2; #1335 F4a). Checked only where they
    /// hold by construction:
    /// - X1 (on the leave flow path): every leave in flight has an owner that ends it, a pending
    ///   leave input of its player or a leave flow's unresolved window of that entry. On the
    ///   drive, a running OnLeave effect owns it, which the model doesn't hold.
    /// - X2 (on both leave paths): every join attempt in membership is held by a live join flow
    ///   instance's `reservation`, and every such hold names an attempt membership has. The join
    ///   is a flow on both paths: its intake begins the attempt and acquires the reservation in
    ///   one apply, and the instance's exit releases it (`flowReleaseAcquired` → `endAttempt`).
    func crossInvariantViolations(_ behavior: KeeperBehavior) -> [String] {
        var violations: [String] = []
        var holders: Set<UInt64> = []
        for record in flows.records.values {
            guard let call = record.call as? KeeperJoinFlowCall, record.acquired.contains("reservation") else { continue }
            holders.insert(call.attempt)
        }
        let attempts = Set(membership.joinAttempts.keys)
        for number in attempts.subtracting(holders).sorted() {
            violations.append("X2: join attempt \(number) (\(membership.joinAttempts[number]?.requested.rawValue ?? "?")) has no join flow instance holding its reservation")
        }
        for number in holders.subtracting(attempts).sorted() {
            violations.append("X2: a join flow instance holds attempt \(number)'s reservation, which membership has no record of")
        }
        if behavior.leaveFlowIndex != nil {
            let pendingLeaves = Set(pendingItems.compactMap { item -> PlayerID? in
                guard case let .lifecycle(lifecycle) = item, lifecycle.kind == .leave else { return nil }
                return lifecycle.playerID
            })
            let windows = Set(membership.leaveFlowWindows.values.filter { !$0.resolved }.map { "\($0.player.rawValue)@\($0.generation)" })
            for (player, generation) in membership.leavesInFlight.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                if !pendingLeaves.contains(player) && !windows.contains("\(player.rawValue)@\(generation)") {
                    violations.append("X1: \(player.rawValue)'s leave in flight (entry \(generation)) has no owner: no pending leave input, no leave flow's window")
                }
            }
        }
        return violations
    }

    /// Reads every sub-model among the model's direct stored properties. Reflection: only called
    /// when a test hook is installed.
    func subModelReport(route: String) -> KeeperSubModelReport {
        var found: [String] = []
        var violations: [String] = []
        for child in Mirror(reflecting: self).children {
            guard let label = child.label, let subModel = child.value as? any KeeperSubModel else { continue }
            found.append(label)
            violations += subModel.invariantViolations().map { "\(label): \($0)" }
        }
        return KeeperSubModelReport(route: route, found: found, violations: violations)
    }
}
