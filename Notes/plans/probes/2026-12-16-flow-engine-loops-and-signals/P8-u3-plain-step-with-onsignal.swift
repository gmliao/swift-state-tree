import P8Lib
let f = flow("Plain", call: Int.self)
    .step("s", yields: Int.self) { m, wake, answer in .keep() } onSignal: { m, signal, answer in .keep() }
