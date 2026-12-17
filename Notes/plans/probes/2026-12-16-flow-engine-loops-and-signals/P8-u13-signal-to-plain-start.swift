// MUST NOT compile: a plain flow's start takes no signal.
import P8Lib
var set = FlowSet()
let plainStart = set.add(flow("Plain", call: Int.self).onDrain { _ in }.end())
_ = Host().signal(plainStart, instance: 0, 1)
