#!/usr/bin/env python3
"""Regenerate the Results tables in README.md from results/*.json.

No arguments (or --markdown): print the tables. --check: print OK or MISMATCH against README's
## Results section, exit 0 or 1. Stdlib only. The tables use analysis.py's definitions (§ 5 of
Notes/plans/2026-11-07-network-impairment-experiment-design.md).
"""
import argparse
import functools
import json
import math
import pathlib
import statistics
import subprocess
from collections import Counter
import sys

import analysis as a
import calibration
import clientload
import plan

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import provenance  # noqa: E402

HERE = pathlib.Path(__file__).parent


def load_runs(results: pathlib.Path = HERE / "results") -> dict[str, dict]:
    """The runs in ``results/`` itself: an archived set in a subdirectory (``results/d8321fde/``) is
    no input, here or to stopcheck.py."""
    return {p.stem: json.loads(p.read_text(encoding="utf-8")) for p in sorted(results.glob("*.json"))}


def cell_of(run: dict) -> tuple:
    """Runs of one cell share a load point and a population."""
    return (run["params"]["rooms"], run["params"]["population"])


# SR has no P0 of its own: its control is M's P0, the same topology, rooms and instances (§ 4).
CONTROL_POPULATION = {"SR": "M"}


def control_cell(run: dict) -> tuple:
    """The cell whose P0 repeats are this run's control."""
    rooms, population = cell_of(run)
    return (rooms, CONTROL_POPULATION.get(population, population))


# A profile with fewer lines in the run's span than this share of its 1 s windows is missing.
PROFILE_COVERAGE = 0.95


def missing_inputs(run: dict, group: str | None = None) -> list[str]:
    """What a hard criterion needs and the run lacks. Every missing input fails the criterion
    ("fail (missing: ...)"); none is skipped or read as 0. With ``group``, that group's inputs
    only: its worker files, its population (distinct join keys against ``target``) and a
    positive ``sendTargetPerS``."""
    names = [group] if group is not None else sorted(run["groups"])
    out = []
    for name in names:
        g = run["groups"][name]
        manifest = g.get("manifest") or {}
        if not manifest.get("files"):
            out.append(f"{name} samples")
        elif manifest.get("joinKeys") != g["target"]:
            out.append(f"{name} joins {manifest.get('joinKeys')}/{g['target']}")
        if not (g.get("sendTargetPerS") or 0) > 0:
            out.append(f"{name} sendTargetPerS")
        # Input-to-visible (§ 7): unimpaired, every input is seen. Few seen in the baseline means
        # the matcher missed the echo's wire shape, not a slow server.
        base = [w for w in g.get("windows", []) if w["segment"] == "baseline"]
        sent, seen = sum(w["inputsSent"] for w in base), sum(w["inputsSeen"] for w in base)
        if sent < a.MIN_INPUT_SAMPLES:
            out.append(f"{name} baseline inputs ({sent} sent)")
        elif seen < a.MATCHER_MIN_SEEN_SHARE * sent:
            out.append(f"{name} baseline inputs seen {seen}/{sent} (input-to-visible matcher)")
        # The client-bound gate's input (§ 2): without it a client-bound window can't be told.
        loop = g.get("loop") or {}
        if not loop.get("spans"):
            out.append(f"{name} loop samples")
        for worker, gap in sorted((loop.get("uncovered") or {}).items()):
            out.append(f"{name} loop spans for worker {worker} ({gap})")
    return out


def controls_missing(controls: dict[str, dict], group: str) -> list[str]:
    """The P0 controls' own missing inputs for ``group``: a control with a lost worker file would
    give a band from fewer samples, so it fails the criterion it controls."""
    return [f"control {cid}: {m}" for cid, c in sorted(controls.items()) if group in c["groups"]
            for m in missing_inputs(c, group)]


def counters_missing(run: dict) -> bool:
    """The transport profile is missing, or covers too little of the run's span."""
    srv = run.get("server")
    expected = run.get("expectedProfileWindows")
    return srv is None or not expected or srv.get("windows", 0) < PROFILE_COVERAGE * expected


def fail_missing(reasons: list[str]) -> str:
    return "fail (missing: " + ", ".join(reasons) + ")"


def quiet_windows(run: dict, group: str) -> list[dict]:
    """P0's quiet windows for the band: its baseline and impaired segments, client-bound ones
    left out (§ 2)."""
    return [w for w in run["groups"][group]["windows"]
            if w["segment"] in ("baseline", "impaired") and not w.get("clientBound")]


# A recovery the clients didn't load enough to judge. The group was fully joined for RECOVERY_RUN
# windows in a row, so its sessions were there, but never with enough inputs sent (at least
# MIN_INPUT_SAMPLES and MIN_SEND_SHARE of the target) for RECOVERY_RUN windows in a row. It is
# unmeasured, never "not recovered" (None). None means either the inputs were there and the band
# wasn't met, or the group was never fully joined for RECOVERY_RUN windows (sessions missing, not
# silent). A client-bound window counts in neither run.
NO_INPUTS = "insufficient (too few inputs sent)"
# The same, in a group that reconnected, measured before LOADTEST_RECONNECT_FIX: ws-loadtest's
# spread and event send modes stopped a connection's inputs once it reconnected (#422).
NO_INPUTS_RECONNECTED = "insufficient (no inputs from reconnected sessions; ws-loadtest #422)"
# The ws-loadtest commit that fixed #422.
LOADTEST_RECONNECT_FIX = "f90471d4"


@functools.lru_cache(maxsize=None)
def before_reconnect_fix(commit: str | None) -> bool | None:
    """Whether ``commit`` (a run's ``meta.git.commit``) is one without LOADTEST_RECONNECT_FIX:
    True or False, or None when git can't tell (no commit, an unknown one, no repository, or a
    shallow clone, where a missing ancestor reads as "not an ancestor"). Needs the full history
    (CI's examples job fetches it)."""
    if not commit:
        return None
    try:
        shallow = subprocess.run(["git", "rev-parse", "--is-shallow-repository"], cwd=HERE, capture_output=True, text=True, encoding="utf-8")
        if shallow.returncode != 0 or shallow.stdout.strip() != "false":
            return None
        done = subprocess.run(["git", "merge-base", "--is-ancestor", LOADTEST_RECONNECT_FIX, commit],
                              cwd=HERE, capture_output=True)
    except OSError:
        return None
    return {0: False, 1: True}.get(done.returncode)


def loaded(w: dict, send_target: float) -> bool:
    """Enough inputs sent in the window to judge it (analysis.health's input rules)."""
    return w["inputsSent"] >= a.MIN_INPUT_SAMPLES and w["sends"] >= a.MIN_SEND_SHARE * send_target


def group_recovery(run: dict, group: str, edges: dict) -> int | str | None:
    """recoveryMs from the lift; None when it wasn't met (see NO_INPUTS); one of the `insufficient`
    labels when the group was there but didn't send enough inputs to judge."""
    g = run["groups"][group]
    recovery = [w for w in g["windows"] if w["segment"] == "recovery"]
    send_target = g["sendTargetPerS"] * a.WINDOW_MS / 1000
    states = [a.health(w, g["target"], send_target, edges) for w in recovery]
    ms = a.recovery_ms(states, [w["start"] for w in recovery], run["timeline"]["liftedAt"])
    if ms is not None:
        return ms
    joined = judged = joined_run = judged_run = 0
    for w in recovery:
        full = w["joined"] == g["target"] and not w.get("clientBound")
        joined = joined + 1 if full else 0
        judged = judged + 1 if full and loaded(w, send_target) else 0
        joined_run, judged_run = max(joined_run, joined), max(judged_run, judged)
    if joined_run >= a.RECOVERY_RUN and judged_run < a.RECOVERY_RUN:
        commit = ((run.get("meta") or {}).get("git") or {}).get("commit")
        return NO_INPUTS_RECONNECTED if g.get("reconnects") and before_reconnect_fix(commit) is True else NO_INPUTS
    return None


# The profiles with jitter (design § 3), the only ones ``params.jitterReorders`` applies to.
JITTER_PROFILES = {"D50J10", "COMBO"}


def label(run: dict) -> str:
    """The profile as the tables show it. A jitter cell on a host whose netem reorders (the
    acceptance smoke's out-of-order count above 0, recorded as ``params.jitterReorders``) runs as
    jitter with reordering (design § 1), and is labelled so. The rules still go by the profile.
    A profile without jitter can't reorder: ``jitterReorders`` on one is a bad run.json."""
    profile = run["params"]["profile"]
    if run["params"].get("jitterReorders") and profile not in JITTER_PROFILES:
        raise ValueError(f"params.jitterReorders is set on {profile}, which has no jitter (only {sorted(JITTER_PROFILES)})")
    return f"{profile} (reordering)" if run["params"].get("jitterReorders") else profile


def reordered(value) -> str:
    """``params.reorderedPct`` as shown: per direction (``{"down": .., "up": ..}``), or one value.
    Reported, not gated; a reordering run without it shows "fail (missing: ...)", like every
    other missing input."""
    if value is None:
        return fail_missing(["reorderedPct"])
    if isinstance(value, dict):
        absent = [f"reorderedPct.{d}" for d in ("down", "up") if d not in value]
        if absent:
            return fail_missing(absent)
        return ", ".join(f"{value[d]} {d}" for d in ("down", "up"))
    return str(value)


def reorder_rows(runs: dict[str, dict]) -> list[tuple]:
    """The runs with reordering jitter, and the measured reordering: ``params.reorderedPct``, the
    calibration capture's share of data segments whose sequence number decreased within a flow,
    retransmissions excluded, per direction (design § 1)."""
    return [(rid, label(run), reordered(run["params"].get("reorderedPct")))
            for rid, run in sorted(runs.items()) if run["params"].get("jitterReorders")]


def recovery_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per cell, profile and group: recoveryMs per repeat against the cell's P0 band. A P0
    repeat is tested against the other two (leave-one-out): the false-positive control. A repeat
    with a missing input, or without a control, fails."""
    rows = []
    cells = sorted({cell_of(r) for r in runs.values()})
    for cell in cells:
        in_cell = {rid: r for rid, r in runs.items() if cell_of(r) == cell}
        control = control_cell(next(iter(in_cell.values())))
        p0 = {rid: r for rid, r in runs.items() if cell_of(r) == control and r["params"]["profile"] == "P0"}
        groups = sorted({g for r in in_cell.values() for g in r["groups"]})
        for profile in sorted({r["params"]["profile"] for r in in_cell.values()}):
            for group in groups:
                values = []
                for rid, run in sorted(in_cell.items()):
                    if run["params"]["profile"] != profile or group not in run["groups"]:
                        continue
                    others = {cid: r for cid, r in p0.items() if cid != rid}
                    missing = missing_inputs(run, group) + controls_missing(others, group)
                    if missing:
                        values.append(fail_missing(missing))
                        continue
                    controls = [quiet_windows(r, group) for cid, r in sorted(others.items()) if group in r["groups"]]
                    if not controls:
                        values.append("fail (no control)")
                        continue
                    remnant = too_client_bound([w for w in run["groups"][group]["windows"] if w["segment"] == "recovery"])
                    if remnant:
                        values.append(remnant)
                        continue
                    values.append(group_recovery(run, group, a.band(controls)))
                shown = next(label(r) for r in in_cell.values() if r["params"]["profile"] == profile)
                rows.append((cell, shown, group, values))
    return rows


def fmt_recovery(values: list) -> str:
    finite = [v for v in values if isinstance(v, int)]
    shown = ", ".join("not recovered" if v is None else str(v) for v in values)
    median = f"{statistics.median(finite):.0f}" if finite and len(finite) == len(values) else "–"
    return f"{median} | {shown}"


# Profiles whose stale closes are a failure (§ 7): frames every 100 ms should never let it fire.
STALE_IS_FAILURE = {"P0", "D50J10"}
HEALTHY_GROUPS_PREFIX = "healthy"


def client_bound_share(windows_: list[dict]) -> float:
    return sum(1 for w in windows_ if w.get("clientBound")) / len(windows_) if windows_ else 0.0


def too_client_bound(windows_: list[dict]) -> str | None:
    """"inconclusive (n % client-bound)" when more than ``CLIENT_BOUND_MAX_SHARE`` of the windows
    are client-bound: a verdict from the remnant isn't one."""
    share = client_bound_share(windows_)
    return f"inconclusive ({share:.0%} client-bound)" if share > a.CLIENT_BOUND_MAX_SHARE else None


def p0_controls(runs: dict[str, dict], rid: str) -> dict[str, dict]:
    """The P0 repeats of ``rid``'s control cell, without ``rid`` itself (leave-one-out for P0)."""
    cell = control_cell(runs[rid])
    return {cid: r for cid, r in runs.items() if cell_of(r) == cell and r["params"]["profile"] == "P0" and cid != rid}


def session_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run and group (§ 5): sessions that recovered after the lift (survivors and firstSync
    rebuilds apart), and those that didn't, with their reasons (``a.session_failures``). Each
    session is held to its own baseline, so the P0 repeats are checked the same way, as the
    control, and no run needs another's. The criterion sees gaps, not delay: a constant delay
    shifts every arrival alike, which the latency rows show."""
    rows = []
    for rid, run in sorted(runs.items()):
        convergence = run.get("convergence")
        for group, g in sorted(run["groups"].items()):
            survived = rebuilt = lost = 0
            reasons: Counter = Counter()
            for key, s in g["sessions"].items():
                converged = convergence is not None and a.session_converged(s, key, g.get("instance"), convergence)
                failures = a.session_failures(s, converged)
                if failures:
                    lost += 1
                    reasons.update(failures)
                elif s["reconnected"]:
                    rebuilt += 1
                else:
                    survived += 1
            missing = missing_inputs(run, group) + ([] if convergence is not None else ["convergence"])
            if g.get("instance") is None:
                missing.append(f"{group} instance")
            verdict = fail_missing(missing) if missing else "pass" if lost == 0 else "fail"
            why = ", ".join(f"{r} {n}" for r, n in sorted(reasons.items())) or None
            rows.append((rid, label(run), group, survived, rebuilt, lost, why, verdict))
    return rows


def close_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run: the closes the clients saw, by kind, and the server's counted causes. Counts
    only: matching each close to its session's cause needs the server's per-session log."""
    rows = []
    for rid, run in sorted(runs.items()):
        closes = [c for g in run["groups"].values() for c in g["closes"]]
        server_side = sum(1 for c in closes if c["initiator"] == "server")
        stale = sum(1 for c in closes if c.get("cause") == "stale")
        stale_slow = sum(1 for c in closes if c.get("cause") == "stale" and c.get("slowReader"))
        srv = run.get("server") or {}
        profile = run["params"]["profile"]
        missing = missing_inputs(run)
        if profile not in STALE_IS_FAILURE and profile != "SR":
            stale_verdict = "reported"
        elif missing:
            stale_verdict = fail_missing(missing)
        elif profile in STALE_IS_FAILURE:
            stale_verdict = "fail" if stale else "pass"
        else:
            stale_verdict = "fail" if stale_slow else "pass"
        rows.append((rid, label(run), server_side, srv.get("pongTimeoutCloses", "–"), srv.get("sendBacklogCloses", "–"),
                     stale, stale_verdict, srv.get("sendBufferedBytesMax", "–")))
    return rows


# The profile's counters against the log's causes (D1). A counter can exceed the log: it counts a
# backlog breach after a pong close was decided, sessions that never joined, and closes on the
# other side of a segment edge. So each counter must be at least its causes' count, and the excess
# is reported; a counter below the log is a fault.
COUNTER_CAUSES = {"pongTimeoutCloses": ("pongTimeout",), "sendBacklogCloses": ("backlogBytes", "backlogUnwritable")}


def counter_excess(run: dict) -> dict[str, int] | None:
    """Per counter, the counter minus the log's count of its causes; ``None`` when the profile
    is missing, covers too little, or never carries one of the counters."""
    if counters_missing(run) or not set(COUNTER_CAUSES) <= set(run["server"].get("seen", ())):
        return None
    causes = run["sessionCloseCauses"]
    return {k: run["server"].get(k, 0) - sum(causes.get(c, 0) for c in cs) for k, cs in COUNTER_CAUSES.items()}


def match_rows(runs: dict[str, dict]) -> list[tuple]:
    """§ 7 criterion 2, per run: the client closes, how many have their session's server cause,
    the client closes without one and the server-decided closes no client saw (both fail), the
    client joins that map to no server session (fail), the causes, and each profile counter's
    excess over the log's count of its causes (below 0 fails). Every run has a row: a run without
    its lifecycle log, profile or samples fails as missing."""
    rows = []
    for rid, run in sorted(runs.items()):
        missing = missing_inputs(run)
        causes = run.get("sessionCloseCauses")
        groups = [g.get("closeMatch") for g in run["groups"].values()]
        unjoined = run.get("unjoinedServerCloses")
        if causes is None or run.get("serverOnly") is None or unjoined is None or any(g is None for g in groups):
            missing.append("lifecycle log")
            rows.append((rid, label(run), "–", "–", "–", "–", "–", "–", "–", "–", "–", fail_missing(missing)))
            continue
        closes = [c for g in groups for c in g["closes"]]
        # Closes during a join pair by code and time with the server closes no client close matched
        # (no join sample, no player on a never-joined session's line); leftovers are unmatched.
        during = [c for g in groups for c in g["duringJoinServer"]]
        # #490: a run whose log pairs sessions with client sockets by port takes out the liveness
        # closes of sockets the client had already given up on (`abandoned_rows` shows them).
        server_left = [c for c in run["serverOnly"] if a.abandoned_kind(c) is None] if run.get("pairedByPort") \
            else run["serverOnly"]
        pairs = a.pair_by_code(during, server_left)
        server_codes = Counter(str(c["code"]) for c in unjoined)
        unmatched = sum(g["unmatchedClient"] for g in groups) + len(pairs["client"])
        server_only = len(pairs["server"])
        unmapped = sum(g["joinsWithoutServerPlayer"] + g["unmappedJoins"] for g in groups)
        join_causes = Counter(c["cause"] for c in unjoined)
        during_join = f"{len(during)}" + (
            " (" + ", ".join(f"{k} {v}" for k, v in sorted(join_causes.items())) + ")" if join_causes else "")
        # The by-code match can't tell two closes with one code apart; a repeated code shows here.
        never_joined = (", ".join(f"{k} ×{v}" for k, v in sorted(server_codes.items())) or "0") + (
            f"; {pairs['ambiguous']} ambiguous" if pairs["ambiguous"] else "")
        matched = Counter(c["serverCause"] for c in closes if c["serverCause"] is not None)
        excess = counter_excess(run)
        if excess is None:
            missing.append("profile")
        shown_excess = "–" if excess is None else ", ".join(f"{k} {v:+d}" for k, v in sorted(excess.items()))
        if missing:
            verdict = fail_missing(missing)
        elif unmatched or server_only or unmapped or any(v < 0 for v in excess.values()):
            verdict = "fail"
        elif pairs["ambiguous"]:
            # Not final: a per-connection key has to tell these pairs apart first (§ 7).
            verdict = f"pending ({pairs['ambiguous']} ambiguous pairs)"
        else:
            verdict = "pass"
        rows.append((rid, label(run), len(closes), sum(matched.values()), unmatched, server_only, unmapped,
                     during_join, never_joined, ", ".join(f"{k} {v}" for k, v in sorted(matched.items())) or "–", shown_excess, verdict))
    return rows


# The per-profile hard criteria (§ 7) for the sessions an impaired group had open at the apply:
# which server-side close kinds (the lifecycle cause, `serverClose` split by #332's codes:
# analysis.close_kind) must close them, and by when, from the lift, a firstSync must rebuild them
# (None: by the end of the recovery segment).
# - BO75: no ack crosses the blackout, so sync-lag tracking closes the session as unresponsive
#   (4011) about 9-10 s in, before the pong timeout; the pong timeout or the backlog bound may
#   come first. The close must fall inside the outage, and the client must not have received the
#   4011 (a 4011 means no auto-rejoin): it sees an abnormal close and rejoins.
# - SR: a slow reader keeps acking its unchanged sequence while paused, so its acks stay fresh:
#   one resync (about 3 s in), then a slow-consumer close (4010) about 13-14.5 s into the pause,
#   then a firstSync rebuild by the end of recovery (the client reconnects about 1 s after the
#   close, inside the pause). Precondition, per connection: acks were sent while
#   the reading was paused (a client that acked only new applies would turn SR into 4011).
BACKLOG_CAUSES = {"backlogBytes", "backlogUnwritable"}
PROFILE_CRITERIA = {
    "BO75": {"kinds": {"pongTimeout", "unresponsive"} | BACKLOG_CAUSES, "rebuildWithinMs": 60_000},
    "SR": {"kinds": {"slowConsumer"}, "rebuildWithinMs": None},
}


def profile_rows(runs: dict[str, dict]) -> list[tuple]:
    """BO75 and SR, per run and impaired group: every session open at the apply closed on the
    server by one of the profile's causes before the end of recovery, and rebuilt by a firstSync
    in time; for BO75 also every stale close in the run matched to a pong or backlog close of its
    session by the end of recovery. A group with fewer subjects than its target, or a missing
    input, fails."""
    rows = []
    for rid, run in sorted(runs.items()):
        profile = run["params"]["profile"]
        rule = PROFILE_CRITERIA.get(profile)
        if rule is None:
            continue
        lifted = run["timeline"]["liftedAt"]
        end = lifted + a.RECOVERY_MS
        deadline = end if rule["rebuildWithinMs"] is None else lifted + rule["rebuildWithinMs"]
        applied = run["timeline"]["appliedAt"]
        stale_bad = None
        if profile == "BO75" and all(g.get("closeMatch") is not None for g in run["groups"].values()):
            # The stale rule: every stale close matched to a pong, backlog or unresponsive (4011)
            # close of its session by the end of recovery.
            stale = [c for g in run["groups"].values() for c in g["closeMatch"]["closes"] if c.get("cause") == "stale"]
            stale_bad = sum(1 for c in stale if c.get("serverKind") not in rule["kinds"] or c["serverT"] >= end)
        for group, g in sorted(run["groups"].items()):
            if group.startswith(HEALTHY_GROUPS_PREFIX):
                continue
            missing = missing_inputs(run, group)
            subjects = g.get("outageSessions")
            if subjects is None:
                missing.append("lifecycle log")
            if missing:
                rows.append((rid, label(run), group, "–", "–", "–", "–", "–", fail_missing(missing)))
                continue
            kinds = Counter(s.get("serverKind") or s.get("serverCause") or "none" for s in subjects)
            if profile == "BO75":
                # Closed inside the outage by one of its kinds; the client didn't get a 4011.
                ok = [s for s in subjects if s.get("serverKind") in rule["kinds"] and s["serverT"] is not None
                      and applied <= s["serverT"] < lifted and s.get("clientCloseCode") != a.UNRESPONSIVE_CODE]
                extra = (f"client got 4011: {sum(1 for s in subjects if s.get('clientCloseCode') == a.UNRESPONSIVE_CODE)}; "
                         f"closed after the lift: {sum(1 for s in subjects if s['serverT'] is not None and s['serverT'] >= lifted)}")
            else:
                # SR: exactly one resync on the connection open at the apply (counted on the client's side,
                # outage_sessions), a 4010; the precondition: acks sent while paused.
                ok = [s for s in subjects if s.get("serverKind") == "slowConsumer" and s["serverT"] is not None
                      and s["serverT"] < end and len(s.get("resyncs") or []) == 1]
                no_acks = sum(1 for s in subjects if not (s.get("acksSentWhilePaused") or 0) > 0)
                resynced = Counter(len(s.get("resyncs") or []) for s in subjects)
                extra = (f"resyncs per reader {dict(sorted(resynced.items()))}; no acks while paused: {no_acks}; "
                         f"4008 (if seen): {sum(1 for s in subjects if s.get('serverKind') in BACKLOG_CAUSES)}")
                if no_acks:
                    missing.append(f"precondition: {no_acks} slow reader(s) sent no acks while paused")
            closed = len(ok)
            rebuilt = sum(1 for s in subjects if s["firstSyncAt"] is not None and s["firstSyncAt"] <= deadline)
            if missing:
                verdict = fail_missing(missing)
            elif len(subjects) != g["target"]:
                verdict = f"fail ({len(subjects)}/{g['target']} open at the apply)"
            elif closed == rebuilt == len(subjects) and not stale_bad:
                verdict = "pass"
            else:
                verdict = "fail"
            rows.append((rid, label(run), group, len(subjects), closed, rebuilt,
                         "–" if stale_bad is None else stale_bad,
                         ", ".join(f"{k} {v}" for k, v in sorted(kinds.items())) + "; " + extra, verdict))
    return rows


def healthy_rows(runs: dict[str, dict]) -> list[tuple]:
    """SR's (and M-COMBO's, reported) healthy sessions in the mixed rooms and the healthy rooms:
    per connection, no resync and no server-initiated or stale close in the run. SR gates it;
    M-COMBO reports it (its healthy players share the land with impaired ones)."""
    rows = []
    for rid, run in sorted(runs.items()):
        profile = run["params"]["profile"]
        if profile not in ("SR", "COMBO"):
            continue
        for group, g in sorted(run["groups"].items()):
            if not group.startswith(HEALTHY_GROUPS_PREFIX):
                continue
            missing = missing_inputs(run, group)
            resynced = {r["key"] for r in g.get("resyncs") or []}
            closed = {c["key"] for c in g["closes"] if c["initiator"] == "server" or c.get("cause") == "stale"}
            if missing:
                verdict = fail_missing(missing)
            elif profile != "SR":
                verdict = "reported"
            else:
                verdict = "pass" if not resynced and not closed else "fail"
            rows.append((rid, label(run), group, g["target"], len(resynced), len(closed), verdict))
    return rows


# --- RATE and COMBO under sync-lag tracking (#332) ------------------------------------------

RATE_PROFILES = {"RATE", "COMBO"}
# The recovery gate's tail, and how long a session must be quiet after its last firstSync.
TAIL_MS = 10_000


# The client-side positive part of the tail (reported): each connection's last frame arrived
# within one sync interval plus one ack interval of the end.
def fresh_frame_ms() -> int:
    """One sync interval plus one ack interval, from the analysis rule in use (``a``, read at call
    time, so a re-run judged by its recorded rule uses that rule's sync interval, #490)."""
    return a.SYNC_INTERVAL_MS + 1_000


def rate_staleness_row(run: dict) -> dict | None:
    """The shared calibration check (calibration.rate_staleness), as plan.py ran it."""
    params = run["params"]
    if params.get("cell") not in calibration.RATE_CELLS or not params.get("rate"):
        return None
    return calibration.rate_staleness(params["cell"], params["rate"], plan.shaped_connections(params["cell"], params["rooms"]))


def rate_rows(runs: dict[str, dict]) -> list[tuple]:
    """RATE and COMBO, per run and impaired group. Both throttle below P0's demand by design, so
    resyncs and slow-consumer closes (4010) in the impaired window are the mechanism working,
    reported per session, not failures; an unresponsive close (4011) shouldn't occur (acks still
    flow upstream, unshaped) and is a finding, with the workers' CPU for the segment, as is a
    send-backlog close (4008: the writer ceiling fired before tracking acted). The gate
    is the recovery tail: no resync, 4010, 4011 or rejoin in its last 10 s, and every target
    session joined and converged at the end (no resync for 10 s bounds each session's server-side
    lag at 3 s: the server resyncs a session whose oldest unacked frame is older than that). A
    recovery too short to hold the last impaired 4010's rejoin, its firstSync and 10 s of quiet is
    inconclusive, not failed. The staleness of the calibration (calibration.rate_staleness) and the
    full views' share of the downstream (shaped in aggregate) are reported."""
    rows = []
    for rid, run in sorted(runs.items()):
        if run["params"]["profile"] not in RATE_PROFILES:
            continue
        applied, lifted = run["timeline"]["appliedAt"], run["timeline"]["liftedAt"]
        end = lifted + a.RECOVERY_MS
        tail = end - TAIL_MS
        stale = rate_staleness_row(run)
        convergence = run.get("convergence")
        for group, g in sorted(run["groups"].items()):
            if group.startswith(HEALTHY_GROUPS_PREFIX):
                continue
            missing = missing_inputs(run, group) + sync_lag_missing(run) + ([] if convergence is not None else ["convergence"])
            resyncs = g.get("resyncs") or []
            impaired = [r for r in resyncs if applied <= r["t"] < lifted]
            first = {}
            for r in impaired:
                first.setdefault(r["key"], r["t"] - applied)
            closes = (g.get("closeMatch") or {}).get("closes") or []
            slow = [c for c in closes if c.get("serverKind") == "slowConsumer" and applied <= c["t"] < lifted]
            unresponsive = [c for c in closes if c.get("serverKind") == "unresponsive"]
            unencodable = [c for c in closes if c.get("serverKind") == "unencodableView"]
            backlog = [c for c in closes if c.get("serverKind") in ("backlogBytes", "backlogUnwritable") and applied <= c["t"] < end]
            tail_backlog = [c for c in backlog if c["t"] >= tail]
            rejoins = [r for r in g.get("reconnects") or [] if r.get("closedAt") is not None and applied <= r["closedAt"] < lifted]
            impaired_s = max(1, (lifted - applied) / 1000)
            per_session_rate = len(rejoins) / max(1, g["target"]) / impaired_s * 60
            # The tail: nothing of the mechanism in the last 10 s.
            tail_events = (sum(1 for r in resyncs if tail <= r["t"] < end)
                           + sum(1 for c in closes if c.get("serverKind") in ("slowConsumer", "unresponsive", "unencodableView") and tail <= c["t"] < end)
                           + sum(1 for r in g.get("reconnects") or [] if (r.get("closedAt") or 0) >= tail))
            not_ready = sum(1 for key, sess in g["sessions"].items()
                            if not sess["openAtEnd"] or convergence is None
                            or not a.session_converged(sess, key, g.get("instance"), convergence))
            # Long enough to judge: the last impaired 4010's rejoin, its firstSync, then 10 s quiet.
            last_rebuild = max((r["firstSyncAt"] for r in g.get("reconnects") or []
                                if r.get("firstSyncAt") is not None and r.get("closedAt") is not None
                                and applied <= r["closedAt"] < lifted), default=None)
            short = last_rebuild is not None and last_rebuild + TAIL_MS > end
            # (b), reported: each connection's last frame fresh at the end.
            stale_frames = sum(1 for key in g["sessions"] if end - (g.get("lastUpdateByKey") or {}).get(key, -math.inf) > fresh_frame_ms())
            share = {seg: (v["fullBytes"] / v["bytes"]) if v["bytes"] else None
                     for seg, v in (g.get("fullViewBytes") or {}).items() if seg in ("impaired", "recovery")}
            cpu = (g.get("loop") or {}).get("maxEluByWorker")
            if missing:
                verdict = fail_missing(missing)
            elif stale is not None and stale["stale"]:
                verdict = stale["message"]
            elif short:
                verdict = "inconclusive (recovery too short after the last rebuild)"
            elif tail_events or not_ready:
                verdict = "fail"
            else:
                verdict = "pass"
            findings = []
            if unresponsive:
                findings.append(f"4011 ×{len(unresponsive)} (workers' max ELU {cpu})")
            if unencodable:
                findings.append(f"4012 ×{len(unencodable)}")
            if backlog:
                times = ", ".join(str(c["t"] - applied) for c in backlog[:5])
                findings.append(f"4008 ×{len(backlog)} at {times} ms after the apply" + (f", {len(tail_backlog)} in the tail" if tail_backlog else ""))
            if stale_frames:
                findings.append(f"{stale_frames} session(s) with no frame in the last {fresh_frame_ms()} ms")
            rows.append((rid, label(run), group,
                         f"{len(first)}/{g['target']}", len(impaired),
                         (f"{min(first.values())}–{max(first.values())}" if first else None),
                         len(slow), len(rejoins), round(per_session_rate, 3),
                         ", ".join(f"{k} {v:.1%}" for k, v in share.items() if v is not None) or None,
                         None if stale is None else f"{stale['share']:.1%} (down), up {stale['upUnshapedBytesPerS']} B/s unshaped",
                         tail_events, not_ready, "; ".join(findings) or None, verdict))
    return rows


# --- sync-lag tracking (#332): counters, cross-check, P0 -------------------------------------

# P0 under tracking (§ 7): no resync, and no 4008, 4010, 4011 or 4012.
P0_FORBIDDEN_KINDS = {"backlogBytes", "backlogUnwritable", "slowConsumer", "unresponsive", "unencodableView"}
# A close after the server failed to encode a session's resync snapshot 3 times in a row.
UNENCODABLE_FAILURES_PER_CLOSE = 3
# RATE and COMBO: resyncs the server sent that a server close dropped before they arrived.
IN_FLIGHT_AT_CLOSE = "in flight at close"
# D50J10 and L5: a resync isn't expected; one is a finding, not a fail.
RESYNC_FINDING = {"D50J10", "L5"}


def sync_lag_missing(run: dict) -> list[str]:
    """The sync-lag counters are required: the resync cross-check and the healthy sessions' key-
    scope reset bytes come only from the server. A profile without them (an older build) is a
    missing input."""
    server = run.get("server")
    if server is None:
        return ["profile"]
    absent = [k for k in a.SYNC_LAG_SUMS if k not in set(server.get("seen") or [])]
    return [f"sync-lag counters ({', '.join(absent)})"] if absent else []


def analysis_sha256(path: pathlib.Path | None = None) -> str:
    """analysis.py's sha256 with line endings normalized (run.sh records it the same way), so a
    Windows checkout's CRLF reads as the same rule."""
    import hashlib
    return hashlib.sha256((path or HERE / "analysis.py").read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def rule_sha256() -> str:
    """The sha256 of the analysis rule the tables are judged by now: the module in ``a`` (this
    checkout's analysis.py, or a recorded one `judged_by` put there)."""
    return getattr(a, "RULE_SHA256", None) or analysis_sha256()


def refuse_another_rule(runs: dict[str, dict]) -> None:
    """#490's tables judge each run by analysis.py's rule (``abandoned_kind``, the decision checks)
    at regenerate time. A run whose sweep recorded the rule it was frozen with
    (``meta.analysisSha256``) and is judged by another analysis.py is refused, not printed: a
    later edit must not change a measured set's verdicts silently. `rerun_section` judges its runs
    by the rule they recorded (`recorded_rule`), so it passes here. A run with no recorded hash
    (before #490) isn't checked."""
    current = rule_sha256()
    other = sorted(rid for rid, run in runs.items()
                   if (run.get("meta") or {}).get("analysisSha256") not in (None, current))
    if other:
        recorded = (runs[other[0]]["meta"]["analysisSha256"])
        sys.exit(f"{', '.join(other)}: judged by analysis.py {recorded[:12]}, this checkout's is {current[:12]}; "
                 "regenerate with the analysis.py the sweep recorded (#490)")


def recorded_rule(runs: dict[str, dict]):
    """The analysis module ``runs`` were judged by (#490): this checkout's analysis.py when its
    sha256 is the one they recorded (or they recorded none), else the analysis.py at their recorded
    commit, read from git, checked against the recorded sha256 and imported as a module of its own.
    So a later analysis.py change can't move a measured set's tables, and exp/next's changes to
    the rule apply to new runs only. Refused (exit) when the runs recorded more than one rule, when
    that commit's analysis.py isn't in this checkout's git history (an archived copy without
    ``.git`` can't regenerate the section), or when its sha256 isn't the recorded one."""
    import hashlib
    import importlib.util
    import tempfile
    recorded = [((r.get("meta") or {}).get("analysisSha256"), ((r.get("meta") or {}).get("git") or {}).get("commit"))
                for r in runs.values()]
    # One rule is one analysis.py: the sha256, whatever commits carry that file.
    hashes = {sha for sha, _ in recorded}
    if hashes <= {None, analysis_sha256()} and len(hashes) == 1:
        return a
    if len(hashes) != 1 or None in hashes:
        sys.exit(f"runs recorded more than one analysis rule ({sorted(str(h)[:12] for h in hashes)}): one table set is "
                 "judged by one rule (#490)")
    (sha,) = hashes
    commits = sorted({c for _, c in recorded if c})
    prefix = subprocess.run(["git", "-C", str(HERE), "rev-parse", "--show-prefix"],
                            capture_output=True, text=True, encoding="utf-8").stdout.strip()
    shown = None
    for commit in commits:
        done = subprocess.run(["git", "-C", str(HERE), "show", f"{commit}:{prefix}analysis.py"], capture_output=True)
        if done.returncode == 0:
            shown = (commit, done.stdout)
            break
    if shown is None:
        sys.exit(f"the runs were judged by analysis.py {sha[:12]} at {', '.join(c[:12] for c in commits) or 'no recorded commit'}, "
                 "which isn't in this checkout's git history (an archived copy without .git can't regenerate the re-run "
                 "section); regenerate with the analysis.py the sweep recorded (#490)")
    commit, blob = shown
    if hashlib.sha256(blob.replace(b"\r\n", b"\n")).hexdigest() != sha:
        sys.exit(f"analysis.py at {commit[:12]} isn't the {sha[:12]} the runs recorded; "
                 "regenerate with the analysis.py the sweep recorded (#490)")
    name = f"analysis_at_{commit[:12]}"
    with tempfile.TemporaryDirectory() as tmp:
        path = pathlib.Path(tmp) / f"{name}.py"
        path.write_bytes(blob)
        spec = importlib.util.spec_from_file_location(name, path)
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module  # a dataclass resolves its module through sys.modules
        spec.loader.exec_module(module)
    module.RULE_SHA256 = sha
    return module


class judged_by:
    """``with judged_by(module):`` the tables use ``module`` as the analysis rule (the module
    global ``a`` every row function reads), then this checkout's again."""

    def __init__(self, module):
        self.module = module

    def __enter__(self):
        global a
        self.saved, a = a, self.module
        return self.module

    def __exit__(self, *exc):
        global a
        a = self.saved
        return False


def abandoned_rows(runs: dict[str, dict]) -> list[tuple]:
    """#490, per run whose log pairs sessions with client sockets by port (``pairedByPort``): the
    server's liveness closes (``pongTimeout``, 4011) of sessions whose client socket the client had
    already given up on, by cause and code (``abandoned``: an attempt or join timeout; ``phaseEnd``:
    the tool closed it still joining), which criterion 2 doesn't count as server-only; the
    server-only closes left, paired or not; and the sockets left without a record at exit (each
    worker process's ``created - recorded``; not 0 fails). Runs without the pairing have no row."""
    rows = []
    for rid, run in sorted(runs.items()):
        if not run.get("pairedByPort"):
            continue
        only = run.get("serverOnly") or []

        def by_kind(kind: str) -> str:
            n = Counter(f"{c['cause']} {c['code']}" if c.get("code") is not None else c["cause"]
                        for c in only if a.abandoned_kind(c) == kind)
            return ", ".join(f"{k} ×{v}" for k, v in sorted(n.items())) or "0"

        left = [c for c in only if a.abandoned_kind(c) is None]
        unpaired = sum(1 for c in left if c.get("socket") is None)
        counts = run.get("socketCounts")
        left_at_exit = None if counts is None else counts.get("leftAtExit", 0)
        # One record per socket, from the data: every worker file closed with its `sockets` line,
        # whose `recorded` sum to the `socket` records the analysis read.
        if counts is None or not counts.get("workerFiles"):
            verdict = fail_missing(["socket counts"])
        elif counts.get("socketsLines") != counts["workerFiles"]:
            verdict = f"fail (a sockets line in {counts.get('socketsLines', 0)} of {counts['workerFiles']} worker files)"
        elif counts.get("recorded") != counts.get("socketRecords"):
            verdict = f"fail ({counts.get('recorded')} recorded, {counts.get('socketRecords')} socket records read)"
        elif left_at_exit:
            verdict = f"fail ({left_at_exit} sockets without a record)"
        else:
            verdict = "pass"
        rows.append((rid, label(run), by_kind("abandoned"), by_kind("phaseEnd"), len(left), unpaired,
                     "–" if left_at_exit is None else left_at_exit, verdict))
    return rows


def lag_decision_rows(runs: dict[str, dict]) -> list[tuple]:
    """#490, per run with the per-session decision lines (``lagCloseDecisions``), per sync-lag code
    (4010, 4011, 4012): the decisions, how many landed (the session closed with that code), how many
    were superseded (by cause: something else closed the session first), and how many have no
    close at all (fails). `sync_lag_rows` checks the counters against the decisions."""
    rows = []
    for rid, run in sorted(runs.items()):
        decisions = run.get("lagCloseDecisions")
        if decisions is None:
            continue
        for code in sorted(decisions, key=int):
            d = decisions[code]
            sup = ", ".join(f"{k} {v}" for k, v in sorted(d["superseded"].items())) or "0"
            rows.append((rid, label(run), code, d["decided"], d["landed"], sup, d["noClose"],
                         "fail" if d["noClose"] else "pass"))
    return rows


def sync_lag_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run: the resyncs the clients saw against the server's (``syncLagResyncs`` +
    ``syncLagResyncsAlongside``), the slow-consumer (4010) and unresponsive (4011) closes in the
    lifecycle log against the server's counters, 4008s, and the key-scope reset bytes (land-wide:
    they include the resyncs' own key resets; reported, not gated). The counts must agree. An
    unencodable-view close (4012) must match ``syncLagUnencodableCloses``, and each needs 3 failed
    snapshot encodes (``syncLagSnapshotEncodeFailures`` at least 3 per close). P0 allows no resync
    and no 4008, 4010, 4011 or 4012; in every other cell a 4012 is a finding (no state should fail
    to encode), and for D50J10 and L5 a resync is one.

    Under a throttle (RATE, COMBO) a session's close, whatever its cause, drops the frames still
    queued behind it, resyncs among them. The server keeps at most one resync unacked per session
    (`SyncLag`: a resync's full view is exempt until acked), so at most one per closed session is
    lost. Fewer clients' resyncs than the server's, by at most the sessions closed in the run
    (`sessionCloseCauses`), are reported as in flight at close, not a fail. The server counts
    resyncs per run, not per connection, so the difference is the totals'. More clients'
    resyncs than the server's, a shortfall over that bound, or one in another profile, still fails."""
    rows = []
    for rid, run in sorted(runs.items()):
        profile = run["params"]["profile"]
        in_flight = None
        closed_sessions = sum((run.get("sessionCloseCauses") or {}).values())
        missing = missing_inputs(run) + sync_lag_missing(run)
        kinds = run.get("sessionCloseKinds")
        if kinds is None:
            missing.append("lifecycle log")
        server = run.get("server") or {}
        client_resyncs = sum(len(g.get("resyncs") or []) for g in run["groups"].values())
        server_resyncs = server.get("syncLagResyncs", 0) + server.get("syncLagResyncsAlongside", 0)
        k = kinds or {}
        slow, unresponsive = k.get("slowConsumer", 0), k.get("unresponsive", 0)
        unencodable = k.get("unencodableView", 0)
        encode_failures = server.get("syncLagSnapshotEncodeFailures", 0)
        backlog = k.get("backlogBytes", 0) + k.get("backlogUnwritable", 0)
        mismatches = []
        if not missing:
            shortfall = server_resyncs - client_resyncs
            if 0 < shortfall <= closed_sessions and profile in RATE_PROFILES:
                in_flight = shortfall
            elif shortfall > closed_sessions and profile in RATE_PROFILES:
                mismatches.append(f"resyncs: clients {client_resyncs}, server {server_resyncs}: {shortfall} missing, more than "
                                  f"the {closed_sessions} sessions closed (at most one unacked resync each)")
            elif client_resyncs != server_resyncs:
                mismatches.append(f"resyncs: clients {client_resyncs}, server {server_resyncs}")
            decisions = run.get("lagCloseDecisions")
            logged = {str(a.SLOW_CONSUMER_CODE): slow, str(a.UNRESPONSIVE_CODE): unresponsive,
                      str(a.UNENCODABLE_VIEW_CODE): unencodable}
            for code, (_, counter) in sorted(a.LAG_CODES.items()):
                c = str(code)
                if decisions is None:
                    # A log without decision lines (before #490): the counter counts decisions and
                    # the log closes, so they agree only when no close was superseded.
                    if logged[c] != server.get(counter, 0):
                        mismatches.append(f"{c}: log {logged[c]}, counter {server.get(counter, 0)}")
                    continue
                d = decisions.get(c, {"decided": 0, "landed": 0, "noClose": 0})
                # #490: the counter counts the decisions, each one a line; the log's lines with the
                # code are the decisions that landed; the rest are superseded (`lag_decision_rows`).
                if d["decided"] != server.get(counter, 0):
                    mismatches.append(f"{c}: decisions {d['decided']}, counter {server.get(counter, 0)}")
                if logged[c] != d["landed"]:
                    mismatches.append(f"{c}: log {logged[c]}, landed decisions {d['landed']}")
                if d["noClose"]:
                    mismatches.append(f"{c}: {d['noClose']} decision(s) with no close")
            if encode_failures < UNENCODABLE_FAILURES_PER_CLOSE * unencodable:
                mismatches.append(f"4012: {unencodable} close(s) but {encode_failures} failed snapshot encodes")
        if missing:
            verdict = fail_missing(missing)
        elif mismatches:
            verdict = "fail (" + "; ".join(mismatches) + ")"
        elif profile == "P0" and (client_resyncs or any(k.get(x) for x in P0_FORBIDDEN_KINDS)):
            verdict = "fail"
        else:
            found = ([f"{unencodable} × 4012"] if unencodable else []) + \
                    ([f"{client_resyncs} resyncs"] if profile in RESYNC_FINDING and client_resyncs else [])
            verdict = f"finding ({', '.join(found)})" if found else "pass"
            if in_flight is not None:
                verdict = (f"{IN_FLIGHT_AT_CLOSE}: {in_flight} of at most {closed_sessions} (server {server_resyncs} − "
                           f"clients {client_resyncs}; at most one unacked resync per closed session; totals, not "
                           "attributable per connection)" + ("" if verdict == "pass" else f"; {verdict}"))
        rows.append((rid, label(run), client_resyncs, server_resyncs, backlog, slow, unresponsive, unencodable,
                     server.get("syncLagSnapshotEncodeFailures"), server.get("syncLagKeyScopeResetBytes"), verdict))
    return rows



# § 7's profiles that allow no server-initiated close, and those that also allow no unanswered
# action outside the impaired segment.
# In § 7's order: the zero-server-close table's heading lists the ones in its rows in this order.
ZERO_SERVER_CLOSES = ("P0", "D50J10", "D50", "ASYM", "L1", "GE", "BO10")
NO_UNANSWERED_OUTSIDE = {"P0", "D50J10", "D50", "ASYM"}


def quiet_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run of a profile that allows no server-initiated close (§ 7): the server-decided closes
    in the lifecycle log within the run, joined or not, and the server-initiated closes the clients
    saw, joined or during a join; either fails. For P0 and D50J10 also the unanswered actions
    outside the impaired segment. A missing input fails."""
    rows = []
    for rid, run in sorted(runs.items()):
        profile = run["params"]["profile"]
        if profile not in ZERO_SERVER_CLOSES:
            continue
        missing = missing_inputs(run)
        causes = run.get("sessionCloseCauses")
        if causes is None:
            missing.append("lifecycle log")
        server = sum(v for k, v in causes.items() if k in a.SERVER_DECIDED) if causes is not None else None
        client = sum(1 for g in run["groups"].values() for c in g["closes"] if c["initiator"] == "server") + sum(
            (g.get("closeMatch") or {}).get("duringJoin", {}).get("server", 0) for g in run["groups"].values())
        unanswered = None
        if profile in NO_UNANSWERED_OUTSIDE:
            unanswered = sum(w["unanswered"] for g in run["groups"].values() for w in g["windows"]
                             if w["segment"] != "impaired")
        if missing:
            verdict = fail_missing(missing)
        else:
            verdict = "fail" if server or client or unanswered else "pass"
        rows.append((rid, label(run), server, client, "not required" if unanswered is None else unanswered, verdict))
    return rows


def client_load_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run, the figures the client-load gate (`clientload.failures`, § 2) judges: the workers'
    CPU demand in their largest segment, and the largest segment's worker ELU, a time-weighted mean
    over that segment's spans (not a single span's: the client-bound table's "largest span ELU" is
    that). A run over either is refused before the tables, so every row here passes; the columns
    show the headroom."""
    rows = []
    for rid, run in sorted(runs.items()):
        meta = run.get("meta") or {}
        cpu, elu = meta.get("clientCpu"), meta.get("clientElu")
        why = clientload.failures(meta)
        rows.append((rid, label(run), "–" if cpu is None else f"{cpu['max']} ({cpu['cpus']} CPUs)",
                     "–" if elu is None else elu["max"], "pass" if not why else "fail (" + "; ".join(why) + ")"))
    return rows


def client_bound_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run and group (§ 2): the client-bound windows by segment, which isolation and recovery
    leave out; each worker's largest span ELU, below the gate too, for the headroom; the largest
    window send-lag p99; and the gate's check against the run-wide loop-delay p99: a run over
    ``LOOP_DELAY_P99_LIMIT_MS`` with no client-bound window means the gate is set too high."""
    rows = []
    for rid, run in sorted(runs.items()):
        for group, g in sorted(run["groups"].items()):
            loop = g.get("loop") or {}
            bound = Counter(w["segment"] for w in g["windows"] if w.get("clientBound"))
            by_segment = ", ".join(f"{s} {bound[s]}" for s in a.SEGMENTS)
            worst = loop.get("maxEluByWorker") or {}
            elu = ", ".join(f"{w} {v}" for w, v in worst.items()) or None
            lags = [w["sendLagP99"] for w in g["windows"] if w.get("sendLagP99") is not None]
            loop_p99 = g.get("loopDelayP99Ms")
            if not loop.get("spans"):
                check = fail_missing([f"{group} loop samples"])
            elif loop_p99 is None:
                check = "missing: run-wide loop-delay p99"
            elif loop_p99 > a.LOOP_DELAY_P99_LIMIT_MS and not bound:
                check = f"gate too high? (loop-delay p99 {loop_p99} ms, no client-bound window)"
            else:
                check = "consistent"
            rows.append((rid, label(run), group, by_segment, elu, max(lags) if lags else None, loop_p99, check))
    return rows


def isolation_rows(runs: dict[str, dict]) -> list[tuple]:
    """Healthy groups in impaired runs (§ 7): the impaired segment's pooled p99 of move-event
    latency and update gap, against the worst same-length segment of the cell's P0 repeats."""
    rows = []
    for rid, run in sorted(runs.items()):
        if run["params"]["profile"] == "P0":
            continue
        controls = p0_controls(runs, rid)
        for group, g in sorted(run["groups"].items()):
            if not group.startswith(HEALTHY_GROUPS_PREFIX):
                continue
            missing = missing_inputs(run, group)
            # § 7: every healthy group has zero closes, joined or during a join, and zero
            # unanswered actions, over the whole run.
            closes = len(g["closes"]) + sum(((g.get("closeMatch") or {}).get("duringJoin") or {}).values())
            if g.get("closeMatch") is None:
                missing = missing + ["lifecycle log"]
            unanswered = sum(w["unanswered"] for w in g["windows"])
            rows.append((rid, label(run), group, "closes, unanswered", f"{closes}, {unanswered}", "0, 0",
                         fail_missing(missing) if missing else ("yes" if closes == unanswered == 0 else "no")))
            missing = missing_inputs(run, group) + controls_missing(controls, group)
            segment = [w for w in g["windows"] if w["segment"] == "impaired"]
            impaired = [w for w in segment if not w.get("clientBound")]
            # The run's own impaired segment, and each control's quiet windows, need enough left.
            remnant = too_client_bound(segment) or next(
                (f"{msg} in control {cid}" for cid, c in sorted(controls.items()) if group in c["groups"]
                 for msg in [too_client_bound([w for w in c["groups"][group]["windows"]
                                                if w["segment"] in ("baseline", "impaired")])] if msg), None)
            quiet = [quiet_windows(c, group) for c in controls.values() if group in c["groups"]]
            for stat, key in (("inputP99", "inputHist"), ("gapP99", "gapHist")):
                value = a.pooled(impaired, key)
                edge = a.segment_band(quiet, len(impaired), key)
                if missing:
                    within = fail_missing(missing)
                elif remnant:
                    within = remnant
                elif value is None:
                    within = "fail (missing: impaired samples)"
                elif edge is None:
                    within = "fail (no control)"
                else:
                    within = "yes" if value <= edge else "no"
                rows.append((rid, label(run), group, stat, value, edge, within))
    return rows


def memory_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run (§ 7, criterion 5): the leak check, the RSS slope over the last 30 s of recovery
    at most the largest slope of the cell's other P0 repeats plus 1 MiB/s (hard); and, reported,
    the peak RSS while impaired, how far the end RSS is above P0's peak, and the kernel's peaks."""
    rows = []
    for rid, run in sorted(runs.items()):
        mem = run.get("memory")
        if not mem:
            rows.append((rid, label(run), None, None, fail_missing(["memory samples"]), None, None, None))
            continue
        control_runs = p0_controls(runs, rid)
        controls = [c["memory"] for c in control_runs.values() if c.get("memory")]
        p0_slopes = [m["rssSlopeLast30sMbPerS"] for m in controls if m["rssSlopeLast30sMbPerS"] is not None]
        uncovered = [cid for cid, c in sorted(control_runs.items())
                     if not c.get("memory") or c["memory"]["rssSlopeLast30sMbPerS"] is None]
        p0_peaks = [m[seg]["rssPeakMb"] for m in controls for seg in a.SEGMENTS if m[seg]["rssPeakMb"] is not None]
        slope = mem["rssSlopeLast30sMbPerS"]
        if slope is None:
            leak = fail_missing(["RSS over the last 30 s"])
        elif uncovered:
            leak = fail_missing([f"control {cid} RSS over the last 30 s" for cid in uncovered])
        elif not p0_slopes:
            leak = "fail (no control)"
        else:
            leak = "pass" if slope <= max(p0_slopes) + a.LEAK_SLOPE_MARGIN else "fail"
        above = None if mem["rssAtEndMb"] is None or not p0_peaks else round(mem["rssAtEndMb"] - max(p0_peaks), 1)
        rows.append((rid, label(run), mem["impaired"]["rssPeakMb"],
                     None if slope is None else round(slope, 3), leak, above,
                     mem["impaired"]["hostTcpMemPeakPages"], mem["impaired"]["serverSendQPeakBytes"]))
    return rows


def roster_difference(expected: dict, actual: dict) -> str | None:
    """How the report's roster shape differs from ``params.convergenceRoster``, or ``None``."""
    expected = {i: {str(k): v for k, v in shape.items()} for i, shape in expected.items()}
    parts = []
    for instance in sorted(set(expected) | set(actual)):
        want, got = expected.get(instance), actual.get(instance)
        if want != got:
            show_shape = lambda s: "none" if not s else ", ".join(f"{n} in {rooms}" for n, rooms in s.items())
            parts.append(f"{instance} {show_shape(got)}, expected {show_shape(want)}")
    return "; ".join(parts) or None


def convergence_rows(runs: dict[str, dict]) -> list[tuple]:
    """Per run (§ 7, criterion 3): every room converged. ``mismatched``, ``missingClients`` and
    errored rooms must be 0 and every room of the run checked, after the one retry of an
    inconclusive room; a room still inconclusive marks the run inconclusive, not passed. The row
    shows the rooms checked before the driver's deadline and the pass's wall time, so a run
    that ran out of time shows at once. A room
    whose difference went away within the cap converged late: its own column, with the largest
    delay, not a fail. The roster (connections per room per instance) must match the run's
    ``params.convergenceRoster``, so an instance left out of the check can't pass. The survivors'
    and the reconnected connections' rows are reported apart (§ 6), late ones included."""
    rows = []
    for rid, run in sorted(runs.items()):
        conv = run.get("convergence")
        expected = run["params"].get("convergenceRoster")
        missing = ([] if conv is not None else ["convergence"]) + ([] if expected is not None else ["params.convergenceRoster"])
        if conv is not None and conv.get("roster") is None:
            missing.append("convergence roster")
        if missing:
            rows.append((rid, label(run)) + (None,) * 10 + (fail_missing(missing),))
            continue
        t = conv["totals"]
        rooms = run["params"]["rooms"]
        roster = roster_difference(expected, conv["roster"])
        # Rooms the pass reached before its deadline; the ones it didn't are errors too, but get
        # their own verdict: a run that checks fewer than all is rerun with a longer tail.
        checked = t["lands"] - t["uncheckedAtDeadline"]
        if t["lands"] == 0:
            verdict = "fail (no rooms checked)"
        elif t["lands"] != rooms:
            verdict = f"fail ({t['lands']} of {rooms} rooms listed)"
        elif checked != rooms:
            verdict = f"fail ({checked} of {rooms} rooms checked before the deadline)"
        elif roster:
            verdict = f"fail (roster: {roster})"
        elif t["mismatched"] or t["missingClients"] or t["errors"]:
            verdict = "fail"
        elif t["inconclusive"]:
            verdict = f"inconclusive ({t['inconclusive']} rooms)"
        else:
            verdict = "pass"
        late = t["convergedLate"]
        late_cell = f"{late} (max {t['lateMaxMs']} ms)" if late else "0"
        share = lambda r: f"{r['converged'] + r['convergedLate']}/{r['compared']}"
        rows.append((rid, label(run), f"{checked}/{rooms}", t["converged"], late_cell, t["mismatched"], t["missingClients"], t["inconclusive"],
                     t["errors"], share(t["survivors"]), share(t["reconnected"]), round(conv["durationMs"] / 1000, 1), verdict))
    return rows


def show(v) -> str:
    return "–" if v is None else str(v)


def provenance_line(runs: dict[str, dict]) -> str | None:
    """The tables' provenance line (provenance.py), from each run's meta: git.commit and
    git.dirty, swiftVersion, nodeVersion, buildConfig."""
    metas = []
    for rid, run in sorted(runs.items()):
        meta = run.get("meta") or {}
        git = meta.get("git") or {}
        metas.append(provenance.Meta(rid, git.get("commit"), git.get("dirty"), meta.get("swiftVersion"),
                                     meta.get("nodeVersion"), meta.get("buildConfig")))
    return provenance.line(metas)


def tables(runs: dict[str, dict]) -> str:
    if not runs:
        return "_No runs yet._\n"
    refuse_another_rule(runs)
    recovery = recovery_rows(runs)
    out = [provenance_line(runs), ""]
    unmeasured = [f"{population} {profile} {group}" for (_, population), profile, group, values in recovery
                  if NO_INPUTS_RECONNECTED in values]
    starved_cells = {(cell, profile) for cell, profile, group, values in recovery if NO_INPUTS_RECONNECTED in values}
    # Healthy players sharing a room with the reconnected ones: their rooms' input load dropped.
    beside = [f"{cell[1]} {profile} {group}" for cell, profile, group, _ in recovery
              if (cell, profile) in starved_cells and group == "healthy-mixed"]
    if unmeasured:
        out += [
            f"**Unmeasured rows.** Measured before {LOADTEST_RECONNECT_FIX}: reconnected sessions sent no inputs in "
            "ws-loadtest's spread and event send modes (#422). For an impaired group whose sessions reconnected, the "
            "recovery sends, RTT samples, unanswered counts and upstream bytes after its reconnects come only from the "
            "sessions that never reconnected. Its group recoveryMs couldn't be judged, because its recovery windows had "
            "too few inputs, so the Recovery table marks it insufficient, not \"not recovered\": "
            f"{', '.join(unmeasured)}. "
            + (f"Measured, at reduced room input load: {', '.join(beside)}. These healthy sessions didn't reconnect, but "
               "the impaired players in their rooms stopped sending after their reconnects, and they are judged "
               "against P0's band from full-load rooms, which leans toward passing. " if beside else "")
            + "Not affected: per-session recovery (received updates and firstSyncs), the closes and their causes, the "
            "per-profile criteria and convergence.",
            "",
        ]
    out += [
        "### Recovery (recoveryMs, from the lift)",
        "",
        "| rooms | population | profile | group | median | per repeat |",
        "|---|---|---|---|---|---|",
    ]
    for (rooms, population), profile, group, values in recovery:
        out.append(f"| {rooms} | {population} | {profile} | {group} | {fmt_recovery(values)} |")
    out += [
        "",
        "### Per-session recovery (end of the recovery segment)",
        "",
        "| run | profile | group | survived | rebuilt (firstSync) | not recovered | not recovered, by reason | verdict |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for row in session_rows(runs):
        out.append("| " + " | ".join(show(v) for v in row) + " |")
    out += [
        "",
        "### Closes and server causes (counts)",
        "",
        "| run | profile | server-initiated (client) | pong timeout (server) | backlog 4008 (server) | stale (client) | stale rule | sendBufferedBytesMax |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for row in close_rows(runs):
        out.append("| " + " | ".join(show(v) for v in row) + " |")
    out += [
        "",
        "### Every close has a cause (per session)",
        "",
        "| run | profile | client closes | with server cause | client close, no cause | server close, no client close | joins without a server session | server closes during a join | never-joined server closes by code | causes | counter minus log | criterion 2 |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for row in match_rows(runs):
        out.append("| " + " | ".join(show(v) for v in row) + " |")
    abandoned = abandoned_rows(runs)
    if abandoned:
        out += [
            "",
            "### Server closes of sockets the client had given up on (#490)",
            "",
            "| run | profile | liveness closes of abandoned sockets | liveness closes of phaseEnd sockets | server-only closes left | of those, no client socket | sockets left without a record | verdict |",
            "|---|---|---|---|---|---|---|---|",
        ]
        for row in abandoned:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    out += [
        "",
        "### Every room converged (after recovery)",
        "",
        "| run | profile | rooms checked before the deadline | converged | converged late (≤ 5 s) | mismatched | missing clients | inconclusive | errors | survivors converged | reconnected converged | check (s) | criterion 3 |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for row in convergence_rows(runs):
        out.append("| " + " | ".join(show(v) for v in row) + " |")
    quiet = quiet_rows(runs)
    if quiet:
        # The heading names the profiles in the rows (of ZERO_SERVER_CLOSES, in § 7's order), not
        # the whole set: a profile the sweep didn't run (L1, an extension) has no row.
        shown = [p for p in ZERO_SERVER_CLOSES
                 if any(run["params"]["profile"] == p for run in runs.values())]
        out += [
            "",
            f"### Profiles without server closes ({', '.join(shown)})",
            "",
            "| run | profile | server-decided closes (log) | server-initiated closes (clients) | unanswered outside the impaired segment | verdict |",
            "|---|---|---|---|---|---|",
        ]
        for row in quiet:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    per_profile = profile_rows(runs)
    if per_profile:
        out += [
            "",
            "### Per-profile criteria (BO75, SR)",
            "",
            "| run | profile | group | open at the apply | closed as the profile requires | rebuilt by a firstSync in time | stale closes without pong, backlog or 4011 | server close kinds; details | verdict |",
            "|---|---|---|---|---|---|---|---|---|",
        ]
        for row in per_profile:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    healthy = healthy_rows(runs)
    if healthy:
        out += [
            "",
            "### Healthy sessions beside slow readers (SR gated, COMBO reported)",
            "",
            "| run | profile | group | sessions | with a resync | with a server or stale close | verdict |",
            "|---|---|---|---|---|---|---|",
        ]
        for row in healthy:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    rate = rate_rows(runs)
    if rate:
        out += [
            "",
            "### RATE and COMBO under sync-lag tracking",
            "",
            "| run | profile | group | sessions resynced | resyncs (impaired) | apply → first resync (ms, client arrival) | 4010 (impaired) | rejoins | rejoins per session per min | full views' share of the downstream | calibration staleness | tail events (last 10 s) | not joined or converged at the end | findings | verdict |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
        ]
        for row in rate:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    out += [
        "",
        "### Sync-lag tracking (#332): clients against the server",
        "",
        "| run | profile | resyncs (clients) | resyncs (server, incl. alongside) | 4008 | 4010 | 4011 | 4012 | failed snapshot encodes | key-scope reset bytes (land-wide, includes the resyncs' key resets) | verdict |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for row in sync_lag_rows(runs):
        out.append("| " + " | ".join(show(v) for v in row) + " |")
    decided = lag_decision_rows(runs)
    if decided:
        out += [
            "",
            "### Sync-lag close decisions per session (#490)",
            "",
            "| run | profile | code | decided | landed | superseded (by cause) | no close | verdict |",
            "|---|---|---|---|---|---|---|---|",
        ]
        for row in decided:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    reorder = reorder_rows(runs)
    if reorder:
        out += [
            "",
            "### Jitter with reordering",
            "",
            "| run | profile | reordered data segments (%, per direction) |",
            "|---|---|---|",
        ]
        for row in reorder:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    mem = memory_rows(runs)
    if mem:
        out += [
            "",
            "### Memory",
            "",
            "| run | profile | peak RSS impaired (MiB) | RSS slope, last 30 s (MiB/s) | leak check | end RSS above P0 peak (MiB) | host TCP mem peak (pages) | server Send-Q peak (bytes) |",
            "|---|---|---|---|---|---|---|---|",
        ]
        for row in mem:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    bound = client_bound_rows(runs)
    if bound:
        out += [
            "",
            "### Client-bound windows (excluded from isolation and recovery)",
            "",
            f"| run | profile | group | client-bound windows (ELU > {a.CLIENT_BOUND_ELU}) | largest span ELU per worker | largest window send-lag p99 (ms) | run-wide loop-delay p99 (ms) | gate check |",
            "|---|---|---|---|---|---|---|---|",
        ]
        for row in bound:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    load = client_load_rows(runs)
    if load:
        out += [
            "",
            "### Client load (the gate: each run is refused over it)",
            "",
            f"| run | profile | workers' CPU demand, largest segment (% of the pinned client CPUs; under {clientload.CPU_MAX_PCT:g}) | "
            f"worker ELU, largest segment mean (time-weighted over the segment's spans, largest over workers; at most {clientload.ELU_MAX:g}) | verdict |",
            "|---|---|---|---|---|",
        ]
        for row in load:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    iso = isolation_rows(runs)
    if iso:
        out += [
            "",
            "### Isolation (healthy groups, impaired segment)",
            "",
            "| run | profile | group | statistic | value (ms) | P0 band (ms) | within |",
            "|---|---|---|---|---|---|---|",
        ]
        for row in iso:
            out.append("| " + " | ".join(show(v) for v in row) + " |")
    return "\n".join(out) + "\n"


def unusable(runs: dict[str, dict]) -> list[str]:
    """Runs that can't enter the sweep's tables: a smoke run (calibration overrides), a run of
    the driver's test hooks (a scenario override, a start margin), or one whose sweep didn't build
    the server and the client (run.sh BUILD=0, its record's `build`).

    The client-load gate here (`clientload.failures`) imports this checkout's analysis.py under its
    own name, so it is judged by the checkout's rule even for a re-run judged by its recorded rule
    (`recorded_rule`): it gates whether a run is usable, and gives no table rows."""
    out = []
    for rid, run in sorted(runs.items()):
        meta, params = run.get("meta") or {}, run.get("params") or {}
        dirty = (meta.get("git") or {}).get("dirty")
        if dirty is not False:
            out.append(f"{rid}: not from a clean tree (git dirty: {dirty})")
        backlog = meta.get("sendBacklogEnv")
        if backlog is None or any(backlog.values()):
            out.append(f"{rid}: send-backlog settings {backlog}, not the shipped defaults (recorded and unset)")
        sync_lag = meta.get("syncLagEnv")
        if sync_lag is None or any(sync_lag.values()):
            out.append(f"{rid}: sync-lag settings {sync_lag}, not tracking's defaults (recorded and unset)")
        out.extend(f"{rid}: {why}" for why in clientload.failures(meta))
        if meta.get("build") is not True:
            out.append(f"{rid}: not built by run.sh (build {meta.get('build')!r}, GAMESERVER_BIN {meta.get('gameserverBin')!r})")
        if params.get("calibrationOverrides"):
            out.append(f"{rid}: a smoke run (calibration overrides {params['calibrationOverrides']}); keep it out of results/")
        for hook in ("scenarioOverride", "startMarginS"):
            if params.get(hook) is not None:
                out.append(f"{rid}: ran with the test hook {hook}={params[hook]!r}")
    # One commit for the tables, each run's recorded (a dirty tree is already refused above).
    if not any("not from a clean tree" in why for why in out):
        try:
            provenance_line(runs)
        except provenance.Refused as e:
            out.append(str(e))
    return out


def results_section(readme: str) -> str:
    return section(readme, "## Results")


def section(readme: str, heading: str) -> str:
    """The body under ``heading`` (a ``## `` line) up to the next ``## `` heading."""
    if f"\n{heading}\n" not in f"\n{readme}":
        print(f"README.md has no '{heading}' section", file=sys.stderr)
        sys.exit(1)
    body = f"\n{readme}".split(f"\n{heading}\n", 1)[1]
    body = body.split("\n## ", 1)[0]
    return body.strip("\n") + "\n"


# #490's re-run: U-P0 and U-RATE at a commit with the close pairing (`sessionOpened`, the clients'
# `socket` records, `syncLagCloseDecided`), its own table set with its own provenance line.
RERUN_DIR = HERE / "results" / "rerun-490"
RERUN_HEADING = "## Re-run of U-P0 and U-RATE with the close pairing (#490)"


def rerun_section(runs: dict[str, dict]) -> str:
    """The re-run section's body: what it is, then its tables (`tables`, the same as the 48962fae
    set's, with the #490 tables), or a placeholder before its runs land."""
    lead = (
        "`RERUN=490` (run.sh): a calibration at the re-run's commit (`MODE=calibrate`), then U-P0 and "
        "U-RATE, three repeats each, interleaved (U-P0 then U-RATE in each repeat), ingested to "
        "`results/rerun-490/`. Its server logs `sessionOpened` and `syncLagCloseDecided` (#495) and its "
        "clients write one `socket` record per socket (#494), so criterion 2 pairs each server close with "
        "the client socket it was, and the sync-lag check names each decided close's session. Its runs "
        "record the analysis.py they are judged by (`meta.analysisSha256`), and `regenerate.py` judges them "
        "by that rule: the analysis.py at their commit, read from git and checked against the hash, so a "
        "later analysis.py change can't move these tables. A copy of the repository without its git history "
        "can't regenerate this section. It is its own set: nothing here is compared with the 48962fae tables above.\n"
    )
    if not runs:
        return lead + "\n_No runs yet: the host's `RERUN=490` sweep fills this section._\n"
    with judged_by(recorded_rule(runs)):
        return lead + "\n" + tables(runs)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--markdown", action="store_true")
    parser.add_argument("--results", type=pathlib.Path,
                        help="print the tables of an archived set (results/d8321fde) instead of results/'s")
    parser.add_argument("--rerun", action="store_true",
                        help="print the #490 re-run section's body (results/rerun-490/) instead of the Results")
    args = parser.parse_args()
    if args.check and args.results:
        parser.error("--check compares README.md with results/; --results only prints")
    if args.rerun and args.results:
        parser.error("--rerun prints results/rerun-490/'s section; --results prints another set's tables")
    runs = load_runs(args.results) if args.results else load_runs()
    rerun = {} if args.results else (load_runs(RERUN_DIR) if RERUN_DIR.is_dir() else {})
    refused = unusable(runs) + unusable(rerun)
    if refused:
        print("results not usable:\n  " + "\n  ".join(refused), file=sys.stderr)
        return 1
    generated = tables(runs)
    if args.check:
        readme = (HERE / "README.md").read_text(encoding="utf-8")  # ci-prose: deep-research/**/README*.md
        ok = results_section(readme) == generated
        # #490's re-run section is generated too, from results/rerun-490/.
        rerun_ok = section(readme, RERUN_HEADING) == rerun_section(rerun)
        print("OK" if ok and rerun_ok else
              "MISMATCH" + ("" if ok else " (Results)") + ("" if rerun_ok else " (the #490 re-run section)"))
        return 0 if ok and rerun_ok else 1
    sys.stdout.write(rerun_section(rerun) if args.rerun else generated)
    return 0


if __name__ == "__main__":
    sys.exit(main())
