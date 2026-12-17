Run from the repository root at the output header commit with Python 3. This is a static source check and a model of the proposed ordering. It does not compile the proposed Swift changes.

```python
from pathlib import Path
def lines(file, first, last):
    path = Path('Sources') / (file if '/' in file else 'SwiftStateTreeTransport/' + file)
    return '\n'.join(path.with_suffix('.swift').read_text().splitlines()[first-1:last])
router = lines('LandRouter',1415,1418)
assert 'setPhase(' in router and 'adapter.' not in router
assert 'return .timedOut' in lines('JoinTimeout',232,246)
assert 'credit.post(.joinAnswered(answer))' in lines('TransportAdapter',3290,3297)
assert 'joinAnswers[answer.identity]' in lines('AdapterMachine',608,616)
print('Local endAttempt and expiry need no adapter disconnect. Answer mail carries identity.')
def trial(win, drop=False):
    key, newer = (1,17), (1,18)
    starts = {key,newer}
    attempts = {key,newer}
    posts, calls, answers = [], [], []
    if win:
        calls.extend(['makeJoin','map'])
        posts.append((key,'keeper'))
    elif not drop:
        posts.append((key,'stale'))
    # Only recorded input steps can affect model and caller. No disconnect here.
    for identity, outcome in posts:
        starts.remove(identity)
        attempts.remove(identity)
        answers.append(outcome)
    assert newer in starts and newer in attempts
    return calls, len(posts), answers, key in starts or key in attempts
for win,drop in [(True,False),(False,False),(False,True)]:
    result = trial(win,drop)
    print('win',win,'drop',drop,'calls/spends/answers/pending',result)
    assert result[3] == drop
    assert result[1] == len(result[2]) == int(not drop)
    if not win: assert not result[0]
```
