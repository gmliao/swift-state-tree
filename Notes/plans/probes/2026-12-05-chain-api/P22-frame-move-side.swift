// P22: run by P22-frame-move-side.sh (swiftc -swift-version 6 -O -parse-as-library: -typecheck, -emit-sil, an -O run and an -Onone run)
// P22 (rev 0.5.12): the keeper's side has no cheap empty value (its shared references), so the
// frame can't take it by `swap`. Option (a): the step body's `inout side` is consumed into the
// frame (`consume`), the engine runs, and the side is reinitialized from the frame. The frame
// holds it as an Optional behind `_read`/`_modify`, so a body reads and writes it in place.
// Rev 0.5.14 (the maintainer's #161): the frame has its own outputs, empty at each entry; the host
// appends them to the step's outputs on a committed entry and drops them on a settled one.
final class Shared { var hits = 0 }
struct Side {
    let shared: Shared            // a reference with no default: no empty Side to swap in
    var scopes: [String] = []
}
struct Outputs { var effects: [Int] = [] }
struct Frame {
    var held: Side?
    var outputs = Outputs()
    var side: Side {
        _read { yield held! }
        _modify { yield &held! }
    }
}
struct Model { var count = 0 }

struct Link {
    let validate: (Model, borrowing Frame, Int) -> Bool
    let apply: (inout Model, inout Frame, Int) -> Void
}

struct Turn: ~Copyable { var steps = 0; mutating func record() { steps += 1 } }

extension Model {
    // The engine's entry: the frame inout, the turn inout.
    mutating func entry(_ link: Link, _ x: Int, _ frame: inout Frame, _ turn: inout Turn) {
        turn.record()
        if link.validate(self, frame, x) { link.apply(&self, &frame, x) }
    }
}

// The keeper's frame function: a non-escaping body over the model, side and outputs.
func step(_ model: inout Model, _ side: inout Side, _ outputs: inout Outputs,
          _ body: (inout Model, inout Side, inout Outputs) -> Void) {
    body(&model, &side, &outputs)
}

// `withFlowFrame` (rev 0.5.14, the maintainer's #161): moves the side in; the frame has its own
// outputs, empty at each entry. After the engine, the side is reinitialized; a committed entry
// appends the frame's outputs to the step's, a settled entry (x < 0 here) drops them.
func withFlowFrame(_ model: inout Model, _ side: inout Side, _ outputs: inout Outputs,
                   _ turn: inout Turn, _ link: Link, _ x: Int) {
    step(&model, &side, &outputs) { m, side, outputs in
        var frame = Frame(held: consume side)
        m.entry(link, x, &frame, &turn)
        side = frame.held.take()!
        if x >= 0 { outputs.effects.append(contentsOf: frame.outputs.effects) }
    }
}

// Case 1: every exit reinitializes the consumed side, including an early return between the
// consume and the reinit. Default: each exit reinitializes it explicitly. -D DEFER_REINIT: one
// reinitializing `defer` instead. -D MISSING_REINIT: the early return doesn't reinitialize it.
func withFlowFrameEarlyExit(_ model: inout Model, _ side: inout Side, _ outputs: inout Outputs,
                            _ turn: inout Turn, _ link: Link, _ x: Int) -> Bool {
    step(&model, &side, &outputs) { m, side, outputs in
        var frame = Frame(held: consume side)
#if MISSING_REINIT
        if x == 99 { return }
        m.entry(link, x, &frame, &turn)
        side = frame.held.take()!
#elseif DEFER_REINIT
        defer { side = frame.held.take()! }
        if x == 99 { return }
        m.entry(link, x, &frame, &turn)
#else
        if x == 99 {                   // the early exit between the consume and the reinit
            side = frame.held.take()!
            return
        }
        m.entry(link, x, &frame, &turn)
        side = frame.held.take()!
        outputs.effects.append(contentsOf: frame.outputs.effects)
#endif
    }
    return true
}

func base<T>(_ a: [T]) -> UnsafeRawPointer? {
    a.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
}

@main struct P22 {
    static func main() {
        let link = Link(
            validate: { m, frame, x in
                var local = frame.side          // CanJoin's read-only scope: a local copy
                local.scopes.append("scope")
                return m.count + x + local.scopes.count > 0 || x < 0
            },
            apply: { m, frame, x in
                m.count += 1
                frame.side.scopes.append("applied")   // in place, through _modify
                frame.side.shared.hits += 1
                frame.outputs.effects.append(x)
            }
        )
        var model = Model()
        var side = Side(shared: Shared())
        var outputs = Outputs(effects: [100])         // an earlier item's output
        var turn = Turn()
        side.scopes.reserveCapacity(8)
        let before = side.scopes.withUnsafeBufferPointer { $0.baseAddress }
        withFlowFrame(&model, &side, &outputs, &turn, link, 1)
        let after = side.scopes.withUnsafeBufferPointer { $0.baseAddress }
        print("committed: model \(model.count), side \(side.scopes), hits \(side.shared.hits), outputs \(outputs.effects), turn \(turn.steps)")
        print("side buffer kept (no copy): \(before == after)")
        withFlowFrame(&model, &side, &outputs, &turn, link, -1)
        print("settled: outputs \(outputs.effects) (the earlier item's kept, the settled entry's dropped)")

        // Case 2: copy counter. Buffers reserved, so an append that keeps its buffer made no copy.
        side.scopes.reserveCapacity(64)
        outputs.effects.reserveCapacity(64)
        let sideBefore = base(side.scopes), outputsBefore = base(outputs.effects)
        var copies = 0
        for i in 2...9 {
            withFlowFrame(&model, &side, &outputs, &turn, link, i)
            if base(side.scopes) != sideBefore { copies += 1 }
            if base(outputs.effects) != outputsBefore { copies += 1 }
        }
        print("copy counter over 8 committed entries (side scopes and outputs buffers): \(copies)")

        // Case 1 at run time: the early exit returns the side and the outputs intact.
        let scopesBefore = side.scopes.count, effectsBefore = outputs.effects.count
        _ = withFlowFrameEarlyExit(&model, &side, &outputs, &turn, link, 99)
        print("early exit: side back with \(side.scopes.count - scopesBefore) new scopes, outputs back with \(outputs.effects.count - effectsBefore) new effects, side buffer kept: \(base(side.scopes) == sideBefore)")
        _ = withFlowFrameEarlyExit(&model, &side, &outputs, &turn, link, 10)
        print("no early exit: side \(side.scopes.count) scopes, outputs \(outputs.effects.count) effects, turn \(turn.steps), copies after: \(base(side.scopes) == sideBefore ? 0 : 1)")
    }
}
