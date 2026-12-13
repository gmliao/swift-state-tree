// P1e: a ~Copyable credit holding its mailbox by a strong reference can't `discard self`.
final class Box: @unchecked Sendable { var spent = 0 }
struct Credit: ~Copyable, Sendable {
    let box: Box
    consuming func spend() { box.spent += 1; discard self }
    deinit { box.spent -= 1 }
}
