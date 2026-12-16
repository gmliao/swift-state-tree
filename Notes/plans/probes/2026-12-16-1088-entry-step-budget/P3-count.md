# Count one overrun without trapping

Apply this Python 3 edit from the repository root to the preceding probe tree. Run the two Swift commands in the paired output. The original assertion is expected to fail because it reads the total after completion. The additional test directly observes actor progress.

```python
from pathlib import Path
d=Path('Sources/SwiftStateTurns')
p=d/'TurnCore.swift'
s=p.read_text()
if p.is_file():
 s=s.replace('    package var probeStats: (Int, Int) { (probeSlices, 0) }','''    @usableFromInline var probeTotal = 0
    @usableFromInline var probeHits = 0
    package var probeStats: (Int, Int) { (probeSlices, probeHits) }''').replace('        probeSteps += 1','''        probeSteps += 1
        probeTotal += 1
        if probeTotal == 1_048_577 { probeHits += 1 }''')
 p.write_text(s)
 p=d/'TurnActor.swift'
 s=p.read_text().replace('        self.core.probeSteps = 0','''        if self.core.queued.isEmpty && self.core.rt.abandoned.isEmpty && self.core.rt.outputs.isEmpty {
            self.core.probeTotal = 0
        }
        self.core.probeSteps = 0''')
 p.write_text(s)
```
