import lib
func run() {
    let a = Chain<Int>().apply("plain", yields: Int.self) { _, v in v + 1 }
    let b = Chain<Int>().apply("commitSingle", yields: Int.self, commits: .cancelContract) { _, v in v + 1 }
    let c = Chain<Int>().apply("commitMulti", yields: Int.self, commits: .cancelContract) { m, v in
        m.log.append("x")
        return v + 1
    }
    let d = Chain<Int>().apply("owingSingle", yields: Int.self, commits: .cancelContract) { _, v in FlowOwing(v + 1, owes: ["o"]) }
    let e = Chain<Int>().apply("owingMulti", yields: Int.self, commits: .cancelContract) { m, v in
        m.log.append("x")
        return FlowOwing(v + 1, owes: ["o"])
    }
    let f = Chain<Int>().apply("owingImplicit", yields: Int.self, commits: .cancelContract) { _, v in .init(v + 1, owes: ["o"]) }
    let g = Chain<Int>().apply("owingNone", yields: Int.self, commits: .cancelContract) { _, v in FlowOwing(v, owes: []) }
    print(a.links, b.links, c.links, d.links, e.links, f.links, g.links)
}
run()
