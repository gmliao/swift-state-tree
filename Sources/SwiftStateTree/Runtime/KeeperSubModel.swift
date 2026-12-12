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
}

extension KeeperModel {
    /// Tests: the sub-models' invariants at a step's end (#1382). Every machine entry opens with
    /// `defer { reportSubModels(…) }` (`scripts/lint-submodels.py`, rule `entry`), so every step
    /// kind reports, whatever way it exits. Unset, it is one optional load: `route` is a
    /// non-escaping autoclosure, built only when the hook is set. The hooks come through
    /// `withTestHooksIfBound`, never the side store itself (ModelHoldsLintTests' side-store rule).
    func reportSubModels(_ behavior: KeeperBehavior, route: @autoclosure () -> String) {
        guard let report = withTestHooksIfBound(behavior, { $0.subModelReport }) ?? nil else { return }
        report(subModelReport(route: route()))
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
