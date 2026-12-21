Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
# Model the comparison after SwiftSyntax collects Task bodies.
# Preserve command scope, order and multiplicity, including empty arms.
ta = 'TransportAdapter.swift'
assert 'await transport.closeSession(' in lines('TransportAdapter',1790,1810)
assert 'await self?.detachedClose' in lines('TransportAdapter',1790,1810)
assert 'ownEntryLeaves.contains' in lines('TransportAdapter',2424,2424)
expected = {(ta,'registerMapping'): (),
            (ta,'supersedeClose'): (('closeWithoutThrowing',),),
            (ta,'keeperLeave'): (('disconnectEnds','leaveWithoutThrowing','leaveCompleted'),)}
assert expected[ta,'keeperLeave'][0][0]=='disconnectEnds'
def compare(key, body):
    actual = dict(expected)
    actual[key] = body
    return actual == expected
seq = expected[ta,'keeperLeave'][0]
for name,key,body in [
    ('control',(ta,'keeperLeave'),(seq,)),
    ('new',(ta,'keeperLeave'),(seq+('extra',),)),
    ('duplicate',(ta,'keeperLeave'),(seq+seq[-1:],)),
    ('order',(ta,'keeperLeave'),(seq[::-1],)),
    ('stale',(ta,'keeperLeave'),()),
    ('wrong arm',(ta,'registerMapping'),(seq,)),
    ('wrong path',('Other.swift','keeperLeave'),(seq,)),
    ('second task',(ta,'keeperLeave'),(seq,seq))]:
    ok = compare(key,body)
    assert ok == (name=='control')
    print(name, 'accepted' if ok else 'rejected')
```
