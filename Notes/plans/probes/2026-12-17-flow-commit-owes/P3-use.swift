import lib
// Six links, the commit mid-chain, multi-statement closures, framed and frameless.
func framed(owing: Bool) -> [String] {
    Chain<Int>()
        .apply("a", yields: Int.self) { m, f, v in
            m.log.append("a"); f.n += 1
            return v + 1
        }
        .validate("b", yields: String.self) { m, f, v -> FlowVerdict<Int> in
            if m.log.isEmpty { return .refuse("empty") }
            return .accept(v + f.n)
        } apply: { m, f, v, plan in
            m.log.append("b"); f.n = plan
            return "\(v)"
        }
        .apply("c", yields: Int.self) { m, _, s in
            m.log.append(s)
            return s.count
        }
        .validate("commit", yields: Int.self, commits: .cancelContract) { m, _, v -> FlowVerdict<Int> in
            if m.log.count > 9 { return .refuse("long") }
            return .accept(v * 2)
        } apply: { m, f, v, plan in
            m.log.append("commit"); f.n = plan
            return FlowOwing(v + plan, owes: ["o1", "o2"])
        }
        .apply("e", yields: String.self) { m, f, v in
            m.log.append("e"); f.n += v
            return "\(f.n)"
        }
        .apply("f", yields: Int.self) { m, _, s in
            m.log.append("f")
            return s.count + m.log.count
        }
        .links
}
func frameless() -> [String] {
    Chain<Int>()
        .apply("a", yields: Int.self) { m, v in
            m.log.append("a")
            return v + 1
        }
        .apply("b", yields: Int.self) { m, v in
            m.log.append("b")
            return v * 3
        }
        .apply("commit", yields: Int.self, commits: .cancelContract) { m, v in
            m.log.append("commit")
            return FlowOwing(v, owes: ["o"])
        }
        .validate("d", yields: Int.self) { m, v -> FlowVerdict<Int> in
            m.log.isEmpty ? .refuse("e") : .accept(v)
        } apply: { m, v, plan in
            m.log.append("d")
            return v + plan
        }
        .apply("e", yields: String.self) { m, v in
            m.log.append("e")
            return "\(v)"
        }
        .apply("f", yields: Int.self) { m, s in
            m.log.append(s)
            return s.count
        }
        .links
}
print(framed(owing: true))
print(frameless())
