import lib
// Must not compile: a link that isn't the commit can't owe.
let refused = Chain<Int>().apply("notCommit", yields: Int.self) { _, v in FlowOwing(v, owes: ["o"]) }
