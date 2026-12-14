# P1: attach census

Read only, at the commit in `P1-census.out`. Run from the repository root with a copy of HEAD extracted to `<dir>` (`git archive HEAD Tests Examples Sources | tar -x -C <dir>`):

```bash
#!/usr/bin/env bash
# P1: attach census at HEAD. Read only.
set -u
echo "== setTransport( call sites (Tests, Examples, Sources)"
for d in Tests Examples Sources; do printf '%s %s\n' "$d" "$(git grep -n 'setTransport(' -- "$d" | grep -v '///' | wc -l | tr -d ' ')"; done
echo "== Sources callers"
git grep -n '\.setTransport(\|[^.]setTransport(nil)' -- Sources | grep -v '///' | cut -d: -f1,2
echo "== per-test second attach or attach after an end (python3 census, scratch copy of HEAD)"
python3 -I "$1" "$2"
echo "== identity rule and re-attach-only paths"
git grep -n 'drainFlowIsAnotherPort\|failureClosedPort\|hasHeldTransport\|syncBinding.rebind()\|cancelsWriterDrains = true\|func bindKeeperOnce' -- Sources Tests | grep -v '///' | cut -d: -f1,2
```

The census script (`census.py`), given `<dir>`: per function, a second `setTransport` on the same receiver ("multi"), a call after a line naming forceShutdown, waitUntilDrained, failLand, a failure submit, shutdown, destroy or drain ("after-end"), and `nil` ("detach"). Its heuristic misses a fixture that attached before the test attaches again; those were found by reading the fixtures (the plan lists them).

```python
import re,os,sys,collections
root=sys.argv[1]
call=re.compile(r'([\w\.\]\)]+)\.setTransport\((.*)')
endre=re.compile(r'forceShutdown|waitUntilDrained|failLand|notePendingFailure|submitLandFailure|shutdown\(\)|destroy|drain')
out=collections.defaultdict(list)
for dp,_,fs in os.walk(root):
  for f in fs:
    if not f.endswith(".swift"): continue
    p=os.path.join(dp,f); lines=open(p,errors="ignore").read().split("\n")
    # split into functions by 'func ' at indent
    starts=[i for i,l in enumerate(lines) if re.match(r'\s*(@Test.*\n)?\s*(private |fileprivate |static |mutating |package |public )*func ',l)]
    starts.append(len(lines))
    for a,b in zip(starts,starts[1:]):
      body=lines[a:b]; calls=[]; ended=None
      for k,l in enumerate(body):
        m=call.search(l)
        if m and 'func setTransport' not in l and '///' not in l and not l.strip().startswith('//'):
          calls.append((a+k+1,m.group(1),m.group(2).strip()[:40],ended))
        if endre.search(l) and not l.strip().startswith('//'): ended=a+k+1
      if not calls: continue
      byrecv=collections.Counter(c[1] for c in calls)
      fn=lines[a].strip()[:90]
      rel=os.path.relpath(p,root)
      for c in calls:
        tags=[]
        if byrecv[c[1]]>1: tags.append("multi")
        if c[3]: tags.append(f"after-end@{c[3]}")
        if 'nil' == c[2].rstrip(')').strip(): tags.append("detach")
        out[rel].append((c[0],c[1],c[2],",".join(tags),fn))
tot=0; flagged=0
for rel in sorted(out):
  for (ln,rv,arg,tags,fn) in out[rel]:
    tot+=1
    if tags: flagged+=1; print(f"{rel}:{ln} {rv}.setTransport({arg} [{tags}] in {fn}")
print("total",tot,"flagged",flagged, file=sys.stderr)
```
