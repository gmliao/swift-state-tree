Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
ta = 'TransportAdapter'
assert 'guard let credit = reserveMail()' in lines(ta,3184,3187)
assert '!attemptEnd.advance(to: .keeperStarted)' in lines(ta,3192,3194)
assert 'keeper.makeJoin(' in lines(ta,3210,3218)
assert 'if ended, next == .keeperStarted' in lines('JoinTimeout',218,225)
assert 'deinit { mailbox.release(self) }' in lines('SwiftStateTurns/TurnMailbox',278,285)
def decide(ledger, credit, advance):
    if ledger=='none': return 'refuse', []
    if not credit: return 'no credit', []
    if not advance: return 'release credit', []
    return 'commit', ['start', ('map', None if ledger=='unknown' else ledger)]
from itertools import product
for ledger,c,a in product(['none','unknown',7],[False,True],[False,True]):
    status,commands = decide(ledger,c,a)
    assert len(commands)==(2 if ledger!='none' and c and a else 0)
    print(ledger,c,a,status,commands)
assert decide('unknown',True,True)!=decide('none',True,True)
```
