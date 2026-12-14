// probe: swiftc -parse-as-library, output varies
// P1: a field-level diff of a value-type model, two ways. (a) what a macro would generate:
// one comparison per stored property, named at compile time. (b) Mirror reflection, as
// `KeeperModel.subModelReport` reads sub-models today. Both must name the same fields; (b)
// needs each field Equatable at run time (it compares `String(describing:)` here, the only
// generic option without the conformance), which is the cost and the gap this probe shows.

struct Joining: Equatable { var player: String; var slot: Int32? }

struct Model {
    var tick: Int = 0
    var joining: [String: Joining] = [:]
    var ended: Set<String> = []
    var note: String? = nil

    // (a) The generated form: one line per stored property.
    static func changedFields(_ old: Model, _ new: Model) -> [String] {
        var out: [String] = []
        if old.tick != new.tick { out.append("tick") }
        if old.joining != new.joining { out.append("joining") }
        if old.ended != new.ended { out.append("ended") }
        if old.note != new.note { out.append("note") }
        return out
    }
}

// (b) Reflection: labels from Mirror, values compared by description.
func mirrorChangedFields<T>(_ old: T, _ new: T) -> [String] {
    let a = Mirror(reflecting: old).children, b = Mirror(reflecting: new).children
    return zip(a, b).compactMap { l, r in
        String(describing: l.value) == String(describing: r.value) ? nil : l.label
    }
}

@main struct Probe {
    static func main() {
        let old = Model()
        var new = old
        new.joining["s1"] = Joining(player: "p", slot: 0)
        new.ended.insert("s0")
        print("generated:", Model.changedFields(old, new))
        print("mirror:   ", mirrorChangedFields(old, new))

        // sets: reflection by description reports a false change; the generated `!=` doesn't.
        var x = Model(), y = Model()
        for i in 0..<64 { x.ended.insert("k\(i)") }
        for i in (0..<64).reversed() { y.ended.insert("k\(i)") }
        print("equal sets, generated reports:", Model.changedFields(x, y))
        print("equal sets, set == :", x.ended == y.ended)
        print("equal sets, mirror reports:", mirrorChangedFields(x, y))
        // A Dictionary whose value type has no Equatable conformance: the generated form needs
        // the conformance to compile; reflection compiles without it, by description only.
        print("description of a nested value:", String(describing: Joining(player: "p", slot: nil)))
    }
}
