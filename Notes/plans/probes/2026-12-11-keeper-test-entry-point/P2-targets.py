# Which test targets can import the harness (SwiftStateTreeTesting) and the F1 helpers
# (SwiftStateTreeTestSupport), from Package.swift; and which keepers tests reach without
# constructing one (through LandManager / a container).
import re, subprocess
root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
pkg = open(f"{root}/Package.swift").read()
for m in re.finditer(r'\.testTarget\(\s*name:\s*"([^"]+)"(.*?)\n\s*\)', pkg, re.S):
    deps = sorted(set(re.findall(r'"(SwiftStateTreeTesting|SwiftStateTreeTestSupport|SwiftStateTurnsTesting)"', m.group(2))))
    print(f"{m.group(1)}: {', '.join(deps) or '-'}")
def files(pattern):
    out = subprocess.run(["git", "grep", "-lP", pattern, "--", "Tests/*.swift"], cwd=root, capture_output=True, text=True).stdout
    return set(out.split())
joins = files(r"\.join\(")
ctor = files(r"LandKeeper(<[^>]+>)?\(")
viaManager = files(r"getOrCreateLand|\.keeper\b")
print(f"files with a direct .join( call: {len(joins)}")
print(f"  of them constructing no LandKeeper: {len(joins - ctor)}")
print(f"  of those reaching a keeper through a container or LandManager: {len((joins - ctor) & viaManager)}")
