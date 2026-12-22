import subprocess, sys, difflib
NEW = sys.argv[1]
cache = {}
def src(ref, path):
    k = (ref, path)
    if k not in cache:
        cache[k] = subprocess.run(['git','show',f'{ref}:{path}'],capture_output=True,text=True).stdout.splitlines()
    return cache[k]
mcache = {}
def mapping(ref, path):
    k=(ref,path)
    if k in mcache: return mcache[k]
    a, b = src(ref,path), src(NEW,path)
    m = {}
    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    for tag,i1,i2,j1,j2 in sm.get_opcodes():
        if tag=='equal':
            for d in range(i2-i1): m[i1+d+1]=j1+d+1
    mcache[k]=m; return m
for line in sys.stdin:
    line=line.strip()
    if not line or line.startswith('#'): continue
    label, ref, path, rng = line.split('|')
    s,e = (rng.split('-')+[rng])[:2]; s,e=int(s),int(e)
    m = mapping(ref,path)
    mapped=[m.get(i) for i in range(s,e+1)]
    changed=sum(1 for x in mapped if x is None)
    ok=[x for x in mapped if x]
    nr = f'{min(ok)}-{max(ok)}' if ok else 'GONE'
    print(f'{label:28} {ref[:9]} {path.split("/")[-1]}:{s}-{e} -> {nr}  changed={changed}/{e-s+1}')
