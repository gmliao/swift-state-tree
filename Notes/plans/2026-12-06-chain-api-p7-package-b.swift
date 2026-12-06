// #954 P7, module B: imports A with `-package-name sst` (compiles) and with another or no package name (refused).
import A
enum K: Hashable { case a }
struct Host: FlowHostP { typealias Key = K }
let n = resumeFlow(Flow<Host>().then("x").then("y"), Host.self)
