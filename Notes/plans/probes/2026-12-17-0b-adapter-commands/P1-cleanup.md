Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
ta = 'TransportAdapter'
am = 'AdapterMachine'
old = lines(ta,2465,2517)
edges = ['takeRouterAnswer(', 'failInTurnJoin(', 'invalidateMembership(', 'unregisterSession(', 'sessionTickets.end(', 'endInboundQueue(', 'lagQuery("endSyncLag"', 'lagQuery("endActions"', 'outboundWriter.enqueue(', 'endedSessions.insert(']
assert [old.index(x) for x in edges] == sorted(old.index(x) for x in edges)
assert 'waiter.resolve(' in lines(ta,2208,2226)
assert 'coreSend("cancelFlipTimeout"' in lines(ta,752,762)
assert 'lagQuery("endInboundQueue"' in lines(ta,690,694)
print('Before unbind: waiter may send cancelFlipTimeout. After unbind: three queries.')
assert 'inout Turn<AdapterMachine>' in lines(am,566,566)
assert 'var lag:' in lines(am,309,309)
assert 'endActions(sessionID, &turn)' in lines(am,573,576)
assert 'endInboundQueue(sessionID)' in lines(am,573,576)
assert 'turn.end(.flipTimer(arm))' in lines(am,439,440)
# Build the proposed single answer body from the actual primitive operations.
ops = [lines(am,440,440).strip(), 'let count = ' + lines(am,576,576).split('.count(')[1][:-1],
       lines(am+'+Lag',93,93).strip(), '_ = ' + lines(am,574,574).split('.count(')[1][:-1],
       'turn.owe(close)']
assert 'removeValue' in ops[2]
def check(body):
    text = '\n'.join(body)
    return all(text.count(x)==1 for x in ['endInboundQueue(', 'lag.removeValue(', 'endActions(', 'turn.owe(']) and body[-1]=='turn.owe(close)' and not any(x in text for x in ['lagQuery(', 'coreSend(', 'send(', 'await ', 'checkedQuery('])
assert check(ops)
assert all(not check(ops[:i]+ops[i+1:]) for i in range(1,5))
assert not check(ops[::-1]) and not check(['coreSend(x)']+ops)
print('One proposed answer, arm present:', *ops, sep='\n')
print('Missing cleanup, missing or early close and hidden send rejected')
```
