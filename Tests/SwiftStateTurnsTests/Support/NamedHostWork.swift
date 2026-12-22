import Foundation
@testable import SwiftStateTurns

/// #1743 MF: host work items an owed command begins or ends by name, each name with a category
/// of its own, so a settle check can ask for one category while another is open.
final class NamedHostWork: @unchecked Sendable {
    private let lock = NSLock()
    private var categories: [String: HostWorkCategory] = [:]
    private var open: [String: HostWork] = [:]

    func category(_ name: String) -> HostWorkCategory {
        lock.withLock {
            if let category = categories[name] { return category }
            let category = HostWorkCategory()
            categories[name] = category
            return category
        }
    }

    func begin<A: TurnActor>(_ name: String, on actor: isolated A) {
        let work = actor.beginHostWork(category: category(name))
        lock.withLock { open[name] = work }
    }

    func end<A: TurnActor>(_ name: String, on actor: isolated A) {
        guard let work = lock.withLock({ open.removeValue(forKey: name) }) else { return }
        actor.endHostWork(work)
    }
}
