# Applies survey probe P2 to the working tree (Sources only). Each anchor must match once.
import sys, shutil
root = sys.argv[1]; here = sys.argv[2]
shutil.copy(f"{here}/P2-LogWindowProbe.swift", f"{root}/Sources/SwiftStateTurns/_LogWindowProbe.swift")
def patch(rel, old, new):
    p = f"{root}/{rel}"; s = open(p).read()
    assert s.count(old) == 1, (rel, old[:60], s.count(old))
    open(p, "w").write(s.replace(old, new))
patch("Sources/SwiftStateTurns/TurnCore.swift", "        borrows = -1\n", "        borrows = -1\n        _LogWindowProbe.enterStep(String(describing: M.self))\n")
patch("Sources/SwiftStateTurns/TurnCore.swift", "        borrows = 0\n        if let binding {\n            binding.pop()",
      "        borrows = 0\n        _LogWindowProbe.leaveStep()\n        if let binding {\n            binding.pop()")
patch("Sources/SwiftStateTurns/TurnActor.swift", "        if refused { refusedOwed(taken) } else if !refusing || taken.isEmpty { runOwed(taken) }\n",
      "        _LogWindowProbe.enterOwed()\n        if refused { refusedOwed(taken) } else if !refusing || taken.isEmpty { runOwed(taken) }\n        _LogWindowProbe.leaveOwed()\n")
patch("Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift", """    var logLevel: Logger.Level {
        get { base.logLevel }""", """    var logLevel: Logger.Level {
        get { .trace }""")
patch("Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift", """        FlowTripwire.userCode("the transport adapter's log handler (\\(level): \\(message))")
        base.log(""", """        FlowTripwire.userCode("the transport adapter's log handler (\\(level): \\(message))")
        if let window = _LogWindowProbe.window() {
            _LogWindowProbe.record("\\(window)\\t\\(file.split(separator: \"/\").last ?? \"?\"):\\(line)\\t\\(function)\\t\\(level)\\t\\(message)")
        }
        guard level >= base.logLevel else { return }
        base.log(""")
print("applied")
