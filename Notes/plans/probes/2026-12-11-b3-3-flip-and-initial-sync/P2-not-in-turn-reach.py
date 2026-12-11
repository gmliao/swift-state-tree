# The not-in-turn join path's reach (B3-3 plan, Q1): performJoin calls with and without a
# JoinResponse builder (each call's argument list read to its closing parenthesis), the
# syncStateForNewPlayer callers outside the adapter and its benchmark handle, and whether
# the bridge, void-flag and compensate names exist in Sources.
import re, subprocess
root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
def grep(args):
    return subprocess.run(["git", "grep"] + args, cwd=root, capture_output=True, text=True).stdout
with_builder = without = 0
without_files = set()
for f in grep(["-l", "performJoin(", "--", "Sources", "Tests", "Examples"]).split():
    text = open(f"{root}/{f}").read()
    for m in re.finditer(r"\.performJoin\(", text):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "(": depth += 1
            elif text[i] == ")":
                depth -= 1
                if depth == 0: break
            i += 1
        if "joinResponse" in text[m.start():i]: with_builder += 1
        else:
            without += 1
            without_files.add(f)
print(f"performJoin calls: {with_builder} with joinResponse:, {without} without, in {len(without_files)} files")
callers = [l for l in grep(["-c", "syncStateForNewPlayer(", "--", "Sources", "Examples", "Tests", "Tools"]).splitlines()
           if "TransportAdapter.swift" not in l and "BenchmarkHandle" not in l]
print(f"syncStateForNewPlayer calls outside the adapter and its handle: {sum(int(l.rsplit(':', 1)[1]) for l in callers)} in {len(callers)} files")
for l in callers:
    if l.startswith(("Examples", "Sources")): print(f"  {l}")
for name in ["bridge", "voidFlag", "compensate"]:
    hits = grep(["-il" if name == "bridge" else "-l", name, "--", "Sources/SwiftStateTreeTransport"]).split()
    print(f"{name} in Sources/SwiftStateTreeTransport: {len(hits)} file(s)")
