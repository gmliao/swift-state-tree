Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
assert 'queueLimit = 1024' in lines('SwiftStateTree/Runtime/LiveLandTurns',45,45)
assert 'removeRecord: true' in lines('TransportAdapter',1576,1576)
assert 'joiningSessions.removeValue' in lines('TransportAdapter',2208,2214)
assert 'membershipTeardown' in lines('TransportAdapter',1903,1911)
def run(answer_only=False):
    records = set()
    def start(key,commit=True):
        if len(records)>=1024: return 'queueFull'
        if not commit: return 'settled'
        records.add(key)
        return 'startJoin'
    def remove(key,why):
        if answer_only and why!='answer': return False
        if key not in records: return False
        records.remove(key)
        return True
    assert start(-1,False)=='settled' and not records
    for k in range(1024): assert start(k)=='startJoin'
    assert start(1024)=='queueFull'
    for k in range(1024): remove(k,'disconnect')
    result = start(1024)
    for k in range(1024): remove(k,'answer')
    if not answer_only:
        assert records=={1024}
        assert remove(1024,'teardown') and not remove(1024,'answer')
    return result
assert run()=='startJoin' and run(True)=='queueFull'
print('J4 full refuses. J10 after disconnect:',run(), 'answer-only mutant:',run(True))
for win,drop in [(True,False),(False,False),(False,True)]:
    commands = ['makeJoin','enqueueMapping','outcome'] if win else []
    if not drop: commands.append('joinAnswered')
    pending = int('joinAnswered' not in commands)
    assert pending==int(drop)
    print('win',win,'commands',commands,'pending',pending)
```
