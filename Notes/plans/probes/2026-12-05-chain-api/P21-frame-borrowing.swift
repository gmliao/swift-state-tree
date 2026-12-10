// Run by P21-frame-borrowing.sh: swiftc -swift-version 6 -parse-as-library, with -DWRITE_FRAME and -DWRITE_BOX variants
// P21 (rev 0.5.11): a pre-decision stage gets the host's frame `borrowing`. A stored
// `(M, borrowing Frame, Input)` closure takes the step's `inout` frame, `var side = frame.side`
// copies a field to a local and writes it, a frame write is refused, and a class field in the
// frame still takes a write (so the frame's reachable fields must be values).
final class Box { var n = 0 }
struct Side { var scopes: [String] = [] }
struct Frame { var side = Side(); var outputs: [String] = []; var box = Box() }
struct Model { var count = 0 }

struct Link {
    let validate: (Model, borrowing Frame, Int) -> Bool
    let apply: (inout Model, inout Frame, Int) -> Void
}

@main struct P21 {
    static func main() {
        let link = Link(
            validate: { m, frame, x in
                var side = frame.side
                side.scopes.append("scope")
                #if WRITE_FRAME
                frame.outputs.append("refused")
                #endif
                #if WRITE_BOX
                frame.box.n += 1
                #endif
                return m.count + x + side.scopes.count > 0
            },
            apply: { m, frame, x in m.count += x; frame.outputs.append("ok") }
        )
        var model = Model()
        var frame = Frame()
        if link.validate(model, frame, 1) { link.apply(&model, &frame, 1) }
        print(model.count, frame.outputs, frame.side.scopes.count, "box", frame.box.n)
    }
}
