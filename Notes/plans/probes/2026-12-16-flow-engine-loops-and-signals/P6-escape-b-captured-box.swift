// (b) A deliberate bypass (D5's known hole): the token swapped into a captured locked box.
import Foundation
import Lib4
final class Box: @unchecked Sendable {
    let lock = NSLock()
    var token: Token?
}
func make(_ box: Box) -> Int {
    build(Int.self) { m, _, step, wake, answer in
        _ = consume wake
        var moved = consume answer
        box.lock.withLock { swap(&box.token, &moved) }
        _ = consume moved
        return 0
    }
}
