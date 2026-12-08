// probe: swiftc
// Question: in what order do `defer` blocks run when a function returns, and does a `defer` see
// the value the `return` already computed?
func run() -> Int {
    var log = [String]()
    defer { print("defer 1 (declared first, runs last): \(log)") }
    defer { log.append("two"); print("defer 2 (declared last, runs first): \(log)") }
    log.append("body")
    return log.count
}

print("returned \(run())")
