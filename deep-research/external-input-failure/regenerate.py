#!/usr/bin/env python3
"""Regenerate every table in README.md from results/*.json (stdlib only).

Usage: python3 regenerate.py [--markdown] | python3 regenerate.py --check

Each figure is the median over the repeats of that cell. Before any table is built, every result
must come from a release build of a clean tree with its Swift version recorded, with the cell's
definition (cells.py), its rooms and the matrix's phase lengths; and must have passed every gate
collect.py evaluated. Three gates are checked again here from the raw counts, so a result edited
by hand can't pass them: only the outcomes the cell injects (and each of them), no cap rejection
outside the cells that allow them (cells.allows_limit_rejections), no request pending at the end,
and the `abandonedResolvers` gauge at 0 at the end. Every cell of the matrix
must be present in every repeat.

The replayed records' sync-output verdicts come from sync-output.json (sync_output.py, from the raw
records.json files): every result must have its entry, with as many records as it replayed rooms,
each "Sync Output: passed" with nothing unverifiable or skipped; a table sums them per cell.

The full views and partial outputs come from sync-marks.json (sync_marks.py, deep-research/syncmarks.py,
from the same records.json files): every result must have its entry, read from the same records.json
as its sync-output entry, with its replayed rooms and players per room.
"""
import argparse, json, pathlib, statistics, sys

TOPIC = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(TOPIC))
import cells  # noqa: E402
sys.path.insert(0, str(TOPIC.parent))
import gameserver_wire, provenance, syncoutput, wireform  # noqa: E402


def wire_failure(name, run):
    """Why the run's joins weren't in the form its server environment gives (the refreeze
    defaults, through gameserver_wire), or None. The form comes from the joins when the client
    recorded them, else from the commit's ancestry (deep-research/wireform.py)."""
    try:
        intended = gameserver_wire.intended(run["params"]["env"], commit=run["meta"].get("git_sha"))
        joined = wireform.join_form(run["counts"].get("joinForms"))
        encoding, features = joined if joined else (intended.encoding, None)
        if encoding is None:
            raise wireform.MissingWireForm("the join responses named no encoding")
        form = wireform.resolve(run["meta"].get("git_sha"), encoding, features=features)
    except wireform.MissingWireForm as missing:
        return f"{name}: wire form missing: {missing}"
    return next(iter(wireform.check({name: form}, intended)), None)

RESULTS = TOPIC / "results"
EMPTY = "_No results yet: the measurement host's run fills this section._"
AXES = (
    ("Failure rate (delay 200 ms, service deadline 1000 ms, framework deadline 5000 ms, 50 rooms)",
     ("baseline", "rate0", "rate10", "rate50", "rate10-jitter")),
    ("Which deadline fires (failure rate 0, 50 rooms)",
     ("rate0", "service-deadline", "framework-deadline", "framework-deadline-ignored")),
    ("Rooms", ("rate10", "rate10-r200", "framework-deadline", "framework-deadline-r200",
               "framework-deadline-ignored", "framework-deadline-ignored-r200")),
    ("Join and leave checks (10% fail, 50 rooms)", ("rate0", "join10", "leave10")),
)
LABELS = {
    "baseline": "baseline (delay 0, always succeeds)", "rate0": "rate 0", "rate10": "rate 0.1", "rate50": "rate 0.5",
    "rate10-jitter": "rate 0.1, jitter 200 ms", "rate10-r200": "rate 0.1, 200 rooms",
    "service-deadline": "service deadline (delay 1500, deadline 1000)",
    "framework-deadline": "framework deadline (delay 1500, 1000 ms), cooperative",
    "framework-deadline-r200": "framework deadline, cooperative, 200 rooms",
    "framework-deadline-ignored": "framework deadline, cancellation ignored",
    "framework-deadline-ignored-r200": "framework deadline, cancellation ignored, 200 rooms",
    "join10": "10% of joins fail", "leave10": "10% of leaves fail (2 of 4 leave per room)",
}


def load(directory):
    return [json.loads(p.read_text(encoding="utf-8")) for p in sorted(directory.glob("*.json"))]


def check(runs):
    failures = []
    seen = {}
    for r in runs:
        p, m, meta, counts = r["params"], r["metrics"], r["meta"], r["counts"]
        name = f"{p['cell']} rep{p['repeat']}"
        if meta.get("build_config") != "release":
            failures.append(f"{name}: not a release build ({meta.get('build_config')})")
        if meta.get("git_dirty") is not False:
            failures.append(f"{name}: not from a clean tree (git dirty: {meta.get('git_dirty')})")
        if not meta.get("swift_version"):
            failures.append(f"{name}: no Swift version recorded")
        if wire := wire_failure(name, r):
            failures.append(wire)
        # run.sh records "server:<list> client:<list>", "none" for a side it left unpinned.
        pins = dict(part.split(":", 1) for part in (meta.get("pin_cpus") or "").split() if ":" in part)
        if not pins.get("server") or not pins.get("client") or "none" in (pins["server"], pins["client"]):
            failures.append(f"{name}: unpinned ({meta.get('pin_cpus')!r}; a smoke run off the measurement host)")
        c = cells.CELLS.get(p["cell"])
        if c is None:
            failures.append(f"{name}: not a cell of the matrix")
            continue
        if (p["env"], p["outcome"], p["injects"]) != (c["env"], c["outcome"], c["injects"]):
            failures.append(f"{name}: ran with another definition than cells.py has")
        expected = (c["rooms"], cells.PRE_S, cells.STEADY_S, cells.TAIL_S)
        got = (p["rooms"], p["pre_s"], p["steady_s"], p["tail_s"])
        if got != expected:
            failures.append(f"{name}: rooms and phases {got}, the matrix has {expected}")
        for f in r["failures"]:
            failures.append(f"{name}: gate {f}")
        if not r["failures"] and not r["gates"]:
            failures.append(f"{name}: no gates evaluated")
        outcomes = counts.get("outcomes", {})
        for kind in ("failed", "timedOut"):
            n = outcomes.get(kind)
            if kind in c["injects"] and not n:
                failures.append(f"{name}: injects {kind}, none came")
            if kind not in c["injects"] and n != 0:
                failures.append(f"{name}: {n} {kind} answers, the cell injects none")
        if not cells.allows_limit_rejections(c):
            for kind, _ in cells.LIMIT_REJECTIONS:
                if outcomes.get(kind, 0) != 0:
                    failures.append(f"{name}: {outcomes[kind]} {kind} answers, the cell allows no cap rejection")
        if counts.get("pendingAtEnd") != 0:
            failures.append(f"{name}: {counts.get('pendingAtEnd')} requests pending at the end")
        if counts.get("abandonedEnd") != 0:
            failures.append(f"{name}: abandonedResolvers {counts.get('abandonedEnd')} at the end")
        seen.setdefault(p["repeat"], set()).add(p["cell"])
    for repeat, present in sorted(seen.items()):
        missing = set(cells.CELLS) - present
        if missing:
            failures.append(f"rep{repeat}: cells missing: {', '.join(sorted(missing))}")
    try:
        provenance.line(provenance.from_results(runs))
    except provenance.Refused as e:
        failures.append(str(e))
    if failures:
        sys.exit("results not usable:\n  " + "\n  ".join(failures))


def values(runs, cell, key, section="metrics"):
    """The cell's recorded values of one per-run figure, and how many of its runs there are."""
    found = [r[section].get(key) for r in runs if r["params"]["cell"] == cell]
    return [v for v in found if v is not None], len(found)


def figure(found, fmt, runs=None):
    """The median of a cell's values in `fmt`; with more than one value, followed by their
    [min–max] in the same format. One value prints as the median alone, as before ranges.

    The median is the lower middle value (`median_low`), so it is always one that was measured:
    with an even count, `median` would average two of them. When fewer values than the cell's
    `runs` carry the figure, `(n=<count>)` follows."""
    if not found:
        return fmt(None)
    middle = fmt(statistics.median_low(found))
    shown = middle if len(found) == 1 else f"{middle} [{fmt(min(found))}–{fmt(max(found))}]"
    return shown if runs is None or len(found) >= runs else f"{shown} (n={len(found)})"


def percent(v):
    return "–" if v is None else f"{v * 100:.2f} %"


def f0(v):
    return "–" if v is None else f"{v:,.0f}"


def gap(v):
    """A tick-gap quantile: the probe's last bucket holds every gap of 1000 ms or more."""
    return "–" if v is None else (f"≥{v:,.0f}" if v >= 1000 else f"{v:,.0f}")


def f1(v):
    return "–" if v is None else f"{v:,.1f}"


def tables(runs):
    if not runs:
        return EMPTY
    repeats = sorted({r["params"]["repeat"] for r in runs})
    present = {r["params"]["cell"] for r in runs}

    def shown(cell, key, fmt, section="metrics"):
        found, cell_runs = values(runs, cell, key, section)
        return figure(found, fmt, cell_runs)
    ranges = " Each figure is the median, then [min–max] over the repeats." if len(repeats) > 1 else ""
    out = [provenance.line(provenance.from_results(runs)) + "\n", f"Medians over {len(repeats)} repeat(s) ({', '.join(map(str, repeats))}).{ranges} Every cell passed every gate "
           "(errors and disconnects 0, one outcome per request, only the injected outcomes, applied = state = record per room, "
           "replay, convergence, no backlog, drain, tick probe contiguous). 4 players per room, 2 actions per second each "
           "(0.5 in the deadline cells, whose action's resolvers run for up to 1000 ms, so each player has at most about one "
           "action in its resolvers at a time), 60 s steady phase."]
    for title, members in AXES:
        members = [c for c in members if c in present]
        if not members:
            continue
        get = lambda c, k, fmt: shown(c, k, fmt)
        out.append(f"\n### {title}\n")
        out.append("Tick gaps on the server (ms, every land, steady phase; the period is 50 ms); the ack of the applied actions "
                   "(ms, steady phase: send to the server's answer once the resolver finished and the input was queued; the handler "
                   "applies it at the next tick, at most one tick interval later); and the ticks that passed while an applied action's "
                   "resolver ran (server side, steady phase):\n")
        out.append("| Cell | Tick gap p50 | Tick gap p99 | Tick gap max | Ack p50 | Ack p99 | Tick advance p50 | Tick advance p99 |")
        out.append("|---|---:|---:|---:|---:|---:|---:|---:|")
        for c in members:
            out.append(f"| {LABELS[c]} | {get(c, 'tick_gap_p50_ms', gap)} | {get(c, 'tick_gap_p99_ms', gap)} | {get(c, 'tick_gap_max_ms', f1)} | "
                       f"{get(c, 'ack_p50_ms', f1)} | {get(c, 'ack_p99_ms', f1)} | {get(c, 'tick_advance_p50', f0)} | {get(c, 'tick_advance_p99', f0)} |")
        out.append("\nOutcomes (whole run), resolvers left running (the drain, from the last send to the gauge at 0 for good, "
                   "has the profiler's 1 s resolution), and the server's memory:\n")
        out.append("| Cell | Applied | Failed | Timed out | Abandoned peak | Drain (ms, ±1000) | RSS peak (MB) |")
        out.append("|---|---:|---:|---:|---:|---:|---:|")
        for c in members:
            out.append(f"| {LABELS[c]} | {get(c, 'applied', f0)} | {get(c, 'failed', f0)} | {get(c, 'timed_out', f0)} | "
                       f"{get(c, 'abandoned_max', f0)} | {get(c, 'drain_ms', f0)} | {get(c, 'rss_mb_peak', f0)} |")
        capped = [c for c in members if cells.allows_limit_rejections(cells.CELLS[c])
                  and any("abandoned_limit_rejected" in r["metrics"] for r in runs if r["params"]["cell"] == c)]
        if capped:
            out.append("\nThe action-job caps' rejections, allowed in these cells only (whole run; the share is of the actions "
                       "sent), and the abandoned actions' peak, sampled once per profiler second (not a high-water mark):\n")
            out.append("| Cell | Rejected: abandoned cap | Rejected: in-flight cap | Share of sent | Abandoned actions peak (sampled) |")
            out.append("|---|---:|---:|---:|---:|")
            for c in capped:
                out.append(f"| {LABELS[c]} | {get(c, 'abandoned_limit_rejected', f0)} | {get(c, 'in_flight_limit_rejected', f0)} | "
                           f"{get(c, 'limit_rejected_rate', percent)} | {get(c, 'abandoned_actions_peak_sampled', f0)} |")
        if any(c in ("join10", "leave10") for c in members):
            out.append("\nJoin and leave checks against the seeded draws (counts over the run):\n")
            out.append("| Cell | Expected join failures | Expected leave failures | Leaves | Leaves dropped (server) |")
            out.append("|---|---:|---:|---:|---:|")
            for c in members:
                g = lambda k: shown(c, k, f0, "counts")
                out.append(f"| {LABELS[c]} | {g('expectedJoinFailures')} | {g('expectedLeaveFailures')} | "
                           f"{g('clientLeaves')} | {g('serverDroppedLeaves')} |")
    return "\n".join(out)


SYNC_OUTPUT = TOPIC / "sync-output.json"


def sync_output(runs, path=SYNC_OUTPUT):
    """{result name: summary} from sync-output.json, after its gate; exits naming every failure."""
    entries = json.loads(path.read_text(encoding="utf-8"))["runs"]
    failures = []
    names = {f"{r['params']['cell']}-rep{r['params']['repeat']}": r for r in runs}
    if set(entries) != set(names):
        failures.append(f"sync-output.json lists {sorted(set(entries) ^ set(names))} unlike results/")
    for name, r in names.items():
        e = entries.get(name)
        if e is None:
            continue
        if e["source_dir"] != r["meta"]["source_dir"]:
            failures.append(f"{name}: sync output from {e['source_dir']}, the result from {r['meta']['source_dir']}")
        if e["records"] != r["metrics"]["replayed_rooms"]:
            failures.append(f"{name}: {e['records']} sync-output verdicts, {r['metrics']['replayed_rooms']} replayed rooms")
        failures += syncoutput.failures(e, name)
    if failures:
        sys.exit("sync output not usable:\n  " + "\n  ".join(failures))
    return entries


def summed(entries):
    counts = {k: [sum(e["counts"][k][i] for e in entries) for i in range(3)] for k in syncoutput.KINDS}
    return {"records": sum(e["records"] for e in entries), "counts": counts}


def sync_output_table(runs, entries):
    order = [c for _, members in AXES for c in members]
    present = sorted({r["params"]["cell"] for r in runs}, key=order.index)
    rows = []
    for c in present:
        rows.append((LABELS[c], summed([entries[f"{c}-rep{r['params']['repeat']}"] for r in runs if r["params"]["cell"] == c])))
    everything = summed(list(entries.values()))
    out = ["\n### Sync output of the replayed records\n",
           f"`ReevaluationRunner --verify` checks the sync outputs each replayed record carries against the ones its "
           f"replay produces. All {everything['records']:,} replayed records, over every cell and repeat, report "
           f"\"Sync Output: passed\" with 0 unverifiable and 0 skipped; compared, summed over the repeats "
           f"(`sync-output.json`, from each run's records.json):\n",
           "| Cell | Replayed records | Broadcast | Per-player | Events | Seed | Apply |",
           "|---|---:|---:|---:|---:|---:|---:|"]
    for label, s in rows + [("**All cells**", everything)]:
        out.append(f"| {label} | {s['records']:,} | " + " | ".join(f"{s['counts'][k][0]:,}" for k in syncoutput.KINDS) + " |")
    return "\n".join(out)


SYNC_MARKS = TOPIC / "sync-marks.json"


def sync_marks(runs, outputs, path=SYNC_MARKS):
    """{result name: summary} from sync-marks.json, after its gate; exits naming every failure.
    `outputs` (sync_output) ties each entry to the same records.json."""
    entries = json.loads(path.read_text(encoding="utf-8"))["runs"]
    failures = []
    names = {f"{r['params']['cell']}-rep{r['params']['repeat']}": r for r in runs}
    if set(entries) != set(names):
        failures.append(f"sync-marks.json lists {sorted(set(entries) ^ set(names))} unlike results/")
    for name, r in names.items():
        e = entries.get(name)
        if e is None:
            continue
        if e["records_json_sha256"] != outputs[name]["records_json_sha256"] or e["source_dir"] != r["meta"]["source_dir"]:
            failures.append(f"{name}: sync marks and sync output read different records.json")
        if e["rooms"] != r["metrics"]["replayed_rooms"] or e["players_per_room"] != r["params"]["players"]:
            failures.append(f"{name}: {e['rooms']} rooms of {e['players_per_room']} players; the run replayed "
                            f"{r['metrics']['replayed_rooms']} of {r['params']['players']}")
        if e["seeds"] != e["rooms"] * e["players_per_room"] + e["seeds_later_derived"]:
            failures.append(f"{name}: seeds don't add up")
    if failures:
        sys.exit("sync marks not usable:\n  " + "\n  ".join(failures))
    return entries


def sync_marks_table(runs, entries):
    order = [c for _, members in AXES for c in members]
    present = sorted({r["params"]["cell"] for r in runs}, key=order.index)
    keys = ("rooms", "seeds", "seeds_later_derived", "rooms_seeds_not_players", "key_scope_resets", "skipped", "unverifiable")
    total = lambda es: {k: sum(e[k] for e in es) for k in keys}
    rows = [(LABELS[c], total([entries[f"{c}-rep{r['params']['repeat']}"] for r in runs if r["params"]["cell"] == c])) for c in present]
    out = ["\n### Full views and partial outputs in the replayed records\n",
           "The records aren't kept, so these counts come from each replayed record's \"Sync Output:\" line "
           "(`sync-marks.json`, from each run's records.json). A full view sent to a player is a `seed` "
           "(its first view, a rejoin, or a resync in place). Each player has exactly one first seed, so later "
           "seeds are derived: a record's seeds minus its players. A key scope reset is an output that types every "
           "recipient's update `.firstSync`; it carries a diff, not a full view. Skipped and unverifiable are the "
           "comparisons of partial outputs the record marks (not committed, not sent, dropped, or a view that isn't "
           "verifiable), over every scope. The format writes nothing for a sync phase that planned nothing (skipped or "
           "deferred in the live run), so those aren't in any record. Summed over the repeats:\n",
           "| Cell | Replayed records | Seeds | Later seeds (derived) | Records with seeds ≠ players | Key scope resets | Skipped | Unverifiable |",
           "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for label, s in rows + [("**All cells**", total(list(entries.values())))]:
        out.append(f"| {label} | " + " | ".join(f"{s[k]:,}" for k in keys) + " |")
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
    runs = load(args.results)
    check(runs)
    md = tables(runs)
    if runs:
        outputs = sync_output(runs)
        md += "\n" + sync_output_table(runs, outputs) + "\n" + sync_marks_table(runs, sync_marks(runs, outputs))
    if args.check:
        ok = results_section((TOPIC / "README.md").read_text(encoding="utf-8")).strip() == md.strip()  # ci-prose: deep-research/**/README*.md
        print("OK" if ok else "MISMATCH")
        sys.exit(0 if ok else 1)
    print(md)


if __name__ == "__main__":
    main()
