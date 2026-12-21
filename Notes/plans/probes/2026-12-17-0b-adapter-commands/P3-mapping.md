Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
w = 'WebSocketTransport'
o = 'OutboundWriter'
assert 'membershipSessionIDs(' in lines('TransportAdapter+Outbound',185,196)
assert 'playerSessions[playerID]' in lines(w,512,516)
assert 'playerSessions[playerID, default: []].insert' in lines(w,749,759)
assert 'queue.generation != connectionGeneration' in lines(w,717,720)
assert 'commitMapping(' in lines(w,704,707)
assert 'for await element in stream' in lines(o,210,226)
assert 'guard !frames.isEmpty else { return .accepted }' in lines(o,240,247)
assert 'elements - counters.frameElements' in lines(o,320,324)
print('Public read uses playerSessions. Empty frame enqueue elides the element. Close count conflates markers.')
def trace(captured, live):
    queue = ['before', 'map', 'after']
    active = False
    observations = [active] # public send while queued
    for element in queue:
        if element == 'map':
            active = live is not None and (captured is None or captured == live)
        else:
            observations.append(active)
    return observations
for pair in [(1,1),(1,2),(None,2),(1,None)]:
    print(pair, 'queued, before, after:', trace(*pair))
assert trace(1,1)==[False,False,True]
assert trace(1,2)!=trace(None,2)
assert not any(trace(1,None))
```
