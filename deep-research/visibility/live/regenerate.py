"""Regenerate the Results section of README.md from results/counts.json (stdlib only).

Usage: python3 regenerate.py [--markdown] | python3 regenerate.py --check

results/counts.json has one row per room record: ticks and sync outputs from
`ReevaluationRunner --verify`, action and event counts from `--convert`, and the
view entries and exits from the last state of `--export-jsonl`.
"""
import argparse
import json
import pathlib
import statistics
import sys

TOPIC = pathlib.Path(__file__).resolve().parent
RESULTS = TOPIC / "results" / "counts.json"
VIEWERS = 4
FIELDS = ("room", "ticks", "broadcast", "perPlayer", "unverifiable", "moveViewer",
          "setMotion", "entries", "exits", "rate", "resets", "incomplete")


def load(path):
    rows = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(rows, list) or not rows:
        sys.exit(f"{path}: expected a non-empty list of rooms")
    for row in rows:
        missing = [f for f in FIELDS if f not in row]
        if missing:
            sys.exit(f"{path}: room {row.get('room')} lacks {missing}")
        rate = (row["entries"] + row["exits"]) / (VIEWERS * row["broadcast"])
        if abs(rate - row["rate"]) > 1e-12:
            sys.exit(f"{path}: room {row['room']} rate {row['rate']} != {rate}")
    rooms = [r["room"] for r in rows]
    if len(set(rooms)) != len(rooms):
        sys.exit(f"{path}: a room appears twice")
    return rows


def results(rows):
    total = {k: sum(r[k] for r in rows) for k in
             ("ticks", "broadcast", "perPlayer", "unverifiable", "moveViewer", "setMotion", "entries", "exits")}
    rates = [r["rate"] for r in rows]
    resets = sorted(r["room"] for r in rows if r["resets"])
    incomplete = sum(1 for r in rows if r["incomplete"])
    table = [
        ("Records", len(rows)),
        ("Ticks", total["ticks"]),
        ("Broadcast syncs", total["broadcast"]),
        ("Per-player comparisons¹", total["perPlayer"]),
        ("`MoveViewer` events", total["moveViewer"]),
        ("`SetMotionAction` actions", total["setMotion"]),
        ("View entries", total["entries"]),
        ("View exits", total["exits"]),
    ]
    out = ["", "| | Count |", "|---|---:|"]
    out += [f"| {name} | {value:,} |" for name, value in table]
    out += [
        "",
        "¹ One per player with a view, per sync output (`SyncOutputVerifier` at `75222b87`); not a count of syncs.",
        "",
        f"`ReevaluationRunner --verify` passes on all {len(rows)} records, every scope including per-player; "
        f"{total['unverifiable']} per-player outputs are unverifiable. "
        f"{incomplete} of {len(rows)} records have no footer (see Caveats). "
        f"Rooms with a key scope reset: {', '.join(map(str, resets)) or 'none'}.",
        "",
        f"View changes per recipient per sync, (entries + exits) / ({VIEWERS} viewers × broadcast syncs), per room: "
        f"min {min(rates):.3f}, median {statistics.median(rates):.3f}, max {max(rates):.3f}, "
        f"mean {statistics.mean(rates):.3f}. This counts the whole record, including the idle ticks after the "
        "load ended (see Caveats). It describes this scenario only.",
    ]
    return "\n".join(out)


def results_section(readme):
    marker = "## Results"
    if marker not in readme:
        sys.exit("README.md has no '## Results' section")
    body = readme.split(marker, 1)[1]
    nxt = body.find("\n## ")
    return body[:nxt] if nxt != -1 else body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--markdown", action="store_true")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--results", type=pathlib.Path, default=RESULTS)
    args = ap.parse_args()
    md = results(load(args.results))
    if args.check:
        ok = results_section((TOPIC / "README.md").read_text(encoding="utf-8")).strip() == md.strip()  # ci-prose: deep-research/**/README*.md
        print("OK" if ok else "MISMATCH")
        sys.exit(0 if ok else 1)
    print(md)


if __name__ == "__main__":
    main()
