Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
prefix = lines('TransportAdapter',2481,2488)
assert prefix.index('invalidateMembership') < prefix.index('unregisterSession') < prefix.index('sessionTickets.end') < prefix.index('endInboundQueue')
assert 'await ' not in prefix
assert 'coreSend(' in lines('TransportAdapter',752,758)
print('Current unbind precedes inbound entry. Split waiter send before testing the interval.')
# Model a competing same-executor request enqueued while the prefix is held.
def run(yields=False, refused=False):
    events = ['accept','consume']
    pending = ['other entry']
    if yields: events.extend(pending); pending.clear()
    failures = int(refused)
    events.extend(['count','close and note'] if refused else ['checked entry','owe'])
    events.extend(pending)
    return events, failures
for yields,refused in [(False,False),(True,False),(False,True)]:
    events, count = run(yields,refused)
    print(events, 'second refusals',count)
    if refused: assert count==1 and 'owe' not in events
    else: assert (events.index('other entry') < events.index('checked entry')) == yields and count==0
```
