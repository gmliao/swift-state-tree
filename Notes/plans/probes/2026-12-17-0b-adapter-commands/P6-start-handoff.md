Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
assert 'Resolved: FlowValue' in lines('SwiftStateTurns/FlowBuilder',329,335)
assert 'FlowValue: PlainData' in lines('SwiftStateTurns/Flow',1295,1295)
mail = 'SwiftStateTurns/TurnMailbox'
assert 'final class MailCredit' in lines(mail,261,261)
assert 'mailbox.release(self)' in lines(mail,282,286)
assert 'current.end.markEnded()' in lines('LandRouter',426,435)
assert 'if ended, next == .keeperStarted' in lines('JoinTimeout',218,225)
ta = 'TransportAdapter'
assert 'defer { pendingJoinStarts.removeValue(forKey: key)' in lines(ta,3024,3031)
assert 'credit.post(.joinAnswered(answer))' in lines(ta,3290,3297)
print('Resolved needs PlainData. MailCredit is a class. Host owns reservation by key.')
print('Existing completion awaits:')
for line in lines(ta,3250,3275).splitlines():
    if 'await ' in line and not line.strip().startswith('//'):
        print(line.strip())
# A model of the proposed handoff. Observe the record before and after disconnect.
def run(case, separate=False):
    credits, records, calls = set(), set(), []
    key = (1, 17)
    if case == 'full':
        return calls, 0, 0, 0
    credits.add(key)
    if case in ('refuse', 'settle'):
        credits.remove(key)
    else:
        records.add(key)
        calls.append('startJoin')
        if case == 'lost':
            credits.remove(key)
            if separate: calls.append('map')
        else:
            calls.extend(['makeJoin','map','outcome','post'])
            credits.remove(key)
            records.remove(key)
    pending = len(records)
    if case == 'lost':
        records.add((1,18)) # same session, later identity
        records.discard(key)
        records.discard(key)
        assert records == {(1,18)}
    return calls, len(credits), pending, int(key in records)
for case in ('full','refuse','settle','lost','win'):
    calls, held, pending, old = run(case)
    assert held == old == 0 and pending == int(case=='lost')
    assert calls == (['startJoin','makeJoin','map','outcome','post'] if case=='win'
                     else ['startJoin'] if case=='lost' else [])
    print(case, calls, 'held', held, 'pending before disconnect', pending, 'old after', old)
assert 'map' in run('lost', separate=True)[0]
print('Independent second command maps after lost advance: mutant rejected')
```
