// P1b: the same, moved into a local first, then captured with `[c = consume c]`-free capture list.
final class Box: @unchecked Sendable { var spent = 0 }
struct Credit: ~Copyable, Sendable {
    let ref: Unmanaged<Box>
    var box: Box { ref.takeUnretainedValue() }
    consuming func spend() { box.spent += 1; discard self }
    deinit { box.spent -= 1 }
}
func run(_ c: consuming Credit) async {
    // Carried across an await in an async function instead of a Task closure.
    await Task.yield()
    c.spend()
}
