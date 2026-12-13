# #1333 PR C plan, C4: every builder-less join call in tests, Examples and the benchmarks:
# performJoin/admitJoin without joinResponse:, syncStateForNewPlayer, and registerSession(sessionID:...).
# Usage (repo root): python3 Notes/plans/probes/2026-12-13-pr-c-legacy-join/C4-builderless.py
import re,subprocess,sys
files=subprocess.run(["git","ls-files","Tests","Examples","Sources/SwiftStateTreeBenchmarks"],capture_output=True,text=True).stdout.split()
pat=re.compile(r'\.(performJoin|admitJoin|syncStateForNewPlayer|registerSession)\(')
for f in files:
    if not f.endswith(".swift"): continue
    t=open(f).read()
    for m in pat.finditer(t):
        i=m.end(); d=1
        while d and i<len(t):
            d+= t[i]=='('; d-= t[i]==')'; i+=1
        args=t[m.end():i]
        name=m.group(1)
        if name in("performJoin","admitJoin") and "joinResponse" in args: continue
        if name=="registerSession" and "sessionID:" not in args: continue
        line=t.count("\n",0,m.start())+1
        print(f"{f}:{line}: {name}")
