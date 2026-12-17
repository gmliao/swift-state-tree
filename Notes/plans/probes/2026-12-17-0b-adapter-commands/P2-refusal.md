Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
rt = 'SwiftStateTree/Runtime/'
turn = 'SwiftStateTurns/TurnActor'
parts = [
 ('TransportAdapter',7133,7136,'keeper.notePendingFailure'),
 ('LandOutputGate',19,21,'lock.withLock'),
 (rt+'LandKeeper',445,457,'liveTurns.post('),
 (rt+'KeeperCredits',134,155,'credit.post('),
 ('SwiftStateTurns/TurnMailbox',278,281,'mailbox.spend'),
 (turn,174,179,'mailbox.append'),
 (turn,190,193,'mailbox.reserve')]
def synchronous(body):
    return all('await ' not in line and ' async ' not in line and '.send(' not in line
               for line in body.splitlines() if not line.strip().startswith('//')
               and 'Task { await self.ownJob(.edgeWake) }' not in line)
for file,start,end,edge in parts:
    body = lines(file,start,end)
    assert edge in body and synchronous(body)
    print(f'{file}.swift:{start}-{end} {edge} synchronous')
assert 'outputGate.close' in lines('TransportAdapter',7133,7136)
assert 'credits.claimFailure' in lines(rt+'LandKeeper',445,457)
assert not synchronous(lines('TransportAdapter',7141,7144))
print('Awaited submit rejected. Both mailbox wake sites launch a separate job.')
```
