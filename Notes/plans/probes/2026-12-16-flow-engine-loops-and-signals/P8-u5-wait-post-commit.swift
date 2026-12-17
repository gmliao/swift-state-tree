import P8Lib
let f = flow("Plain", call: Int.self)
    .commit("c", yields: Int.self) { m, c in c }
    .step("s", yields: Int.self) { m, wake, answer in .wait("k") }
