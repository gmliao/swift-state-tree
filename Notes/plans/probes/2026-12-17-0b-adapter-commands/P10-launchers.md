Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
assert 'let task = Task {' in lines('SwiftStateTree/Runtime/LandKeeper',1642,1655)
assert 'self.consumer = Task {' in lines('OutboundWriter',210,212)
assert 'continuation.yield' in lines('OutboundWriter',290,294)
assert 'continuation.yield' in lines('OutboundWriter',313,316)
assert 'detachedCloses[id] = Task' in lines('TransportAdapter',1790,1809)
assert 'Task {' not in lines('TransportAdapter',1851,1862)
print('makeJoin launches keeper work. Writer submissions feed its consumer. closeSessionDetached creates tasks. Idle wait is separate.')
# Compare the proposed visitor output, without claiming to parse Swift.
key = ('Sources/SwiftStateTreeTransport/TransportAdapter.swift','startJoin')
loss = ['joinAnswered']
win = ['joinOutcomeWithoutThrowing','joinAnswered']
tasks = {key:[loss,win]}
reasons = {(*key,'makeJoin'):'keeper-owned join',(*key,'enqueueMapping'):'existing consumer'}
def check(rows,launchers):
    return rows==tasks and set(launchers)==set(reasons) and all(launchers.values())
assert check(tasks,reasons)
for rows in [[win,loss],[loss+win],[loss,win+['extra']],[loss,win,loss]]:
    assert not check({key:rows},reasons)
assert not check(tasks,{**reasons,(*key,'closeSessionDetached'):'hidden'})
assert not check(tasks,{(*key,'makeJoin'):'keeper-owned join'})
assert not check(tasks,{**reasons,(*key,'makeJoin'):''})
print('Rejected reordered, merged, extended and duplicate tasks, extra and missing launchers, empty reason.')
```
