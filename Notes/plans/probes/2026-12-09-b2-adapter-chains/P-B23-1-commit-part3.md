# P-B23-1: what the sync commit's part 3 reaches (B2-3, B2-D9)

Read-only probe over `Sources/` at the commit in the `.out` header (after Review's round 1 on #1246). Round 1 widened it to the lag machine (`AdapterMachine+Lag.swift`, by case), the outbound writer (`OutboundWriter.swift`) and the outbound logger, with log-level reads, `turn.now` and test hooks as call forms. Round 0 found the first version too narrow: it looked for direct `logger.` calls only, and missed a custom transport's `supportsCloseSession` getter and the test's digest-fault closure, both run in part 3. This version lists every call form in part 3 and in each function it reaches that could run code the framework doesn't own: closure calls, transport members, keeper calls, logger emissions, clock reads, continuation resumes, task starts, injected counters, the lifecycle log. Each hit is then read by hand (the `.out`'s notes). The LSP's call hierarchy returned nothing at the commit (stale index), so the function list is read from the commit's body.

Run from the repository root:

```python
# P-B23-1 (widened, Review on #1246): every call form in the sync commit's part 3 that could run
# code the framework doesn't own. Prints, per function (part 3 and the callees it names), the lines
# matching each form. Run from the repository root.
import re
FILES = ['Sources/SwiftStateTreeTransport/TransportAdapter.swift',
         'Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift',
         'Sources/SwiftStateTreeTransport/OutboundWriter.swift',
         'Sources/SwiftStateTreeTransport/AdapterMachine.swift',
         'Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift']
src = {f: open(f).read().split('\n') for f in FILES}
FORMS = {
    'closure call (?( or ForTesting)': r'\w+\?\(|ForTesting\?\(',
    'transport member': r'\btransport\.',
    'keeper call': r'\bkeeper\.',
    'logger emit': r'\blogger\.(info|debug|warning|error|notice|trace|critical|log)\(',
    'clock read': r'ContinuousClock\.now|\.now\b|turn\.now|clock\.now',
    'logger read (level or emit)': r'outboundLogger|logLevel',
    'test hook': r'ForTesting\?|Hook\?\(|hook\?\(',
    'continuation resume / waiter': r'\.resolve\(|\.resume\(',
    'Task start': r'\bTask\s*\{',
    'injected counters': r'profilerCounters|ProfilerCounters',
    'lifecycle log': r'lifecycleLog|\blog\.log',
}
def body(name):
    for f, lines in src.items():
        for i, l in enumerate(lines):
            if re.search(r'func ' + name + r'\b', l):
                depth = 0; started = False; out = []
                for j in range(i, len(lines)):
                    depth += lines[j].count('{') - lines[j].count('}')
                    started = started or '{' in lines[j]
                    out.append((f, j + 1, lines[j]))
                    if started and depth <= 0: return out
    return []
FUNCS = ['commitSyncPhaseAfterCheck', 'recordSyncStream', 'holdEvents', 'noteEventsDroppedForJoiningSessions',
         'targetedEventsForJoiningSessions', 'noteSessionJoined', 'startSyncLagTracking', 'startSyncLagTimerIfNeeded',
         'applySyncLag', 'enqueueFrames', 'writeElement', 'startInboundDrain', 'failInTurnJoin',
         'discardHeldEvents', 'discardDeferredInbound', 'logAfterCommit',
         'closeLaggingSession', 'endAndCloseSession', 'submitLegacySyncStream', 'lagQuery',
         'enqueue', 'enqueueLocked', 'enqueueClose', 'handleLag', 'lagCommit', 'markJoinAttemptClosed']
for fn in FUNCS:
    b = body(fn)
    if not b:
        print(f'{fn}: NOT FOUND'); continue
    f0 = b[0][0].split('/')[-1]
    hits = []
    for f, n, l in b:
        for form, pat in FORMS.items():
            if re.search(pat, l):
                hits.append(f'    {f.split("/")[-1]}:{n} [{form}] {l.strip()[:110]}')
    print(f'{fn} ({f0}:{b[0][1]}): {len(hits)} hit(s)')
    for h in hits: print(h)

# The lag machine's steps that part 3's queries reach (`lagQuery` -> AdapterMachine+Lag.swift): every
# `turn.now` read there, with the case it is in.
print("## the lag machine's clock reads, by case")
lines = src['Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift']
case = None
for i, l in enumerate(lines):
    m = re.match(r'\s*case \.(\w+)', l)
    if m: case = m.group(1)
    if 'turn.now' in l and not l.strip().startswith('//') and not l.strip().startswith('///'):
        print(f'    AdapterMachine+Lag.swift:{i+1} [{case}] {l.strip()[:110]}')
```
