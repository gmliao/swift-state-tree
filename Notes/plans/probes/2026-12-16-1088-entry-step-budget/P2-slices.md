# Leave the next item at the head

Apply this Python 3 edit from the repository root to the preceding probe tree. Run the two Swift commands in the paired output. The original assertion is expected to fail because it reads the total after completion. The additional test directly observes actor progress.

```python
from pathlib import Path
d=Path('Sources/SwiftStateTurns')
p=d/'TurnCore.swift'
s=p.read_text()
if p.is_file():
 s=s.replace('    @usableFromInline var inSegment = false','''    @usableFromInline var probeSteps = 0
    @usableFromInline var probeSlices = 0
    package var probeStats: (Int, Int) { (probeSlices, 0) }
    @usableFromInline var inSegment = false''').replace('    @inlinable func enterStep(_ input: M.Input?) {','''    @inlinable func enterStep(_ input: M.Input?) {
        probeSteps += 1''')
 p.write_text(s)
 p=d/'TurnActor.swift'
 s=p.read_text().replace('    @inlinable func beginEntry() {','''    @inlinable func beginEntry() {
        self.core.probeSteps = 0''').replace('            // The mailbox before every step,','''            if core.probeSteps >= 4096 && (!core.queued.isEmpty || !core.rt.abandoned.isEmpty || !core.rt.outputs.isEmpty) {
                core.probeSlices += 1
                scheduleContinuation()
                break
            }
            // The mailbox before every step,''').replace('            var progressed = false','''            if core.probeSteps >= 4096 && !core.rt.outputs.isEmpty { return }
            var progressed = false''')
 p.write_text(s)
 p=Path('Tests/SwiftStateTurnsTests/CoreFairnessTests.swift')
 s=p.read_text().replace('        #expect(steps <= Self.entryBudget', r'''        let stats = await chain.stats
        print("CAP via=\(via) final=\(steps) slices=\(stats.0) hits=\(stats.1)")
        #expect(steps <= Self.entryBudget''')
 i=s.index('\n}',s.index('    func loopInsideOneEntry'))
 s=s[:i]+r'''

    @Test("An independent actor job reads the count while the chain is live",
          arguments: [BudgetChainMachine.Via.selfSend, .selfQuery, .abandonLoop])
    func otherWork(via: BudgetChainMachine.Via) async {
        let chain = BudgetChainActor()
        let observer = Task.detached {
            guard await chain.started.wait() else { return -1 }
            return await chain.steps
        }
        let result = try? await chain.sendAndWait(.start(cap: 150_000, via: via), cancellation: .cancelsCall)
        let n = await observer.value
        let stats = await chain.stats
        print("READ via=\(via) observed=\(n) final=\(result ?? -1) slices=\(stats.0)")
        #expect(n > 0 && n < 150_000)
        #expect(result == 150_000)
    }'''+s[i:]
 s=s.replace('    var steps: Int { core.read','    var stats: (Int, Int) { core.probeStats }\n    var steps: Int { core.read')
 p.write_text(s)
```
