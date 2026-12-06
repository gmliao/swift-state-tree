# The keeper's specialization: a timing window with context switches (#1097, after PR C)

Draft brief, 2026-12-06. Not run yet: it runs after #1097's PR C merges, on the measurement host, when Main dispatches it. Base and head SHAs are filled in then.

## 1. The question

#1097 PR C makes the keeper's step path non-generic (C, with `LandOps` as the land's single erasure point; plan `2026-12-05-concrete-keeper-actor.md`). PR C's own gate prices that in instructions only, on `KeeperStepBench`, in a CI container: X (PR C's head) must be within 5 % of M (PR B's merged main, compiled as the "everything concrete" floor), per action kind (plan §10, step 4).

This window answers what the gate doesn't measure, on the real cells, on the measurement host:
1. **Time per action** on #1087's EncodingBenchmark cells, base against head: does the instruction drop show as time?
2. **Scheduling:** context switches and CPU migrations per action. Specialization shouldn't add hops; the facade's hops (P12) and the table's indirect calls are the suspects if it does.
3. **Allocations per action**, so the window starts from #1087's stop rule (+20 malloc per action).

It reports; it judges only `instructions:u`, by #517's rule. Time and context switches are a first record on this path, so there's no threshold yet.

## 2. Host and builds

- **Host:** the 7600X measurement host, run by its host session (7600x-windows). Code-3 writes the brief; host A/Bs aren't Code-3's.
- **Image:** `swift:6.4.3-noble`, pinned by digest as in the workflows. Each arm records `swift --version` and the image digest.
- **Builds:** release; `SWIFT_DETERMINISTIC_HASHING=1`. Both arms are built in one container from one dependency cache, resolved once from base's `Package.resolved`, with `--disable-automatic-resolution` and offline, as the gate's recipe does.
- **Arms:**
  - **base:** PR B's merged SHA on main, the gate's M commit, built as shipped;
  - **base2:** a second build of base, for the noise floor, as #1087's A/B did;
  - **head:** PR C's merged SHA on main.

  If anything merged between them, both SHAs and the list of commits between are recorded.
- **CPUs:** the gate's pinning (CPUs 10–11), with the host's usual quiet checks: no other build, no `MEASURING.lock` held by anyone else, the host sessions idle.

## 3. Cells

1. **The anchor: `KeeperStepBench`**, plain and resolved, N = 200,000 and N = 0, as `gate.sh` runs it. The host's numbers come first. The window stops if the host's X/M ratio differs from the gate's CI ratio by more than 5 points: then the host and the container disagree, and the cells below can't be read against the gate.
2. **`wide-tickless-mp`:** `visibility-test-tickless`, `--rooms 10 --inputs-from-wire --actions-per-player 4 --wide-response --iterations 3000`. This is the tickless action cell where #1087 saw +30 malloc per action: one input turn per action, so a per-turn cost shows in full.
3. **`rows-mp`:** hero-defense, MessagePack with path hashes, row addressing, joined through the router; `--rooms 1 --players-per-room 5 --monster-cap 100 --ticks-per-sync 2 --iterations 47200`. It is the production default and a tick cell.
4. **`default-production`:** as the host's cell list defines it for #1087's A/B. The host session fills in its flags here before the run.

## 4. Counters

- **In the window:** `perf stat -x, -e instructions:u,cycles:u,task-clock,context-switches,cpu-migrations`, attached to EncodingBenchmark's perf window (`ENCODING_BENCHMARK_PERF_CONTROL`), and run twice:
  - `ENCODING_BENCHMARK_PERF_WINDOW=nonsync`, the judged window;
  - `ENCODING_BENCHMARK_PERF_WINDOW=iteration`, so the sync part is the difference.

  `context-switches` and `cpu-migrations` are software events and need the same perf access as the gate's container.
- **For the whole process:** `/usr/bin/time -v`, voluntary and involuntary context switches separately (`getrusage`), and elapsed against user + sys. This catches a sleep or a park outside the window; see `Notes/solutions/2026-11-10-a-sleep-between-timed-spans-slows-the-next-span.md`.
- **Allocations:** malloc per action, or per iteration on `rows-mp`, with the allocation counter preload, in separate runs from the perf runs.
- **`KeeperStepBench`:** `instructions:u` as `gate.sh` computes it, (I(N) − I(0)) / N, plus the same software events over the whole run.

## 5. Runs and statistics

- 3 full runs per cell and arm for each counter set, in rotating order (base, head, base2, then head, base2, base, …).
- Reported per cell: each run's values, and per arm the median and the spread (max − min). All counters are per action (per iteration on `rows-mp`).
- **Judged:** `instructions:u` in `nonsync`, head against base, by max(0.5 %, 3 × base's spread), #517's rule. base2 − base gives the spread's sanity check.
- **Reported, not judged:** time (task-clock and wall), cycles, context switches (in the window and voluntary/involuntary over the process), migrations and malloc.
- **Stop rule:** if head's malloc per action on `wide-tickless-mp` rises by more than 20 over base (#1087's rule), the timing runs stop and the allocations go to the maintainer first.
- **Output check:** the encoded output is equal across the arms per cell (bytes per sync, total bytes, inputs submitted/accepted/applied); for `KeeperStepBench`, the checksums are equal.

## 6. What the result says

- **Expected, from the plan's probes:**
  - on `KeeperStepBench`, head near M (the gate);
  - on `wide-tickless-mp`, fewer instructions per action: A's metadata share was 36.5 % on the keeper floor (P1), where M's was 2.4 %;
  - no change in context switches per action, since PR C changes how a step runs, not how many hops it takes.
- **If context switches rise:** the suspects, ranked as for a gate miss:
  1. the facade's hops (P12);
  2. the edge cast and the existential opens;
  3. the table's indirect calls.

  The run then adds `perf record -e context-switches -g` on the worst cell, base and head.
- **Archive:** `arch-1097-timing-<date>`, with the commands, the environment (`swift --version`, the image digest, the CPU list, `toolchain.txt`), the per-run CSVs and the summary table. The summary goes on #1097 as a comment, and in this plan's Probes.

## Probes

None yet: this is a brief, to be run after PR C merges.

The reads behind it:
- the gate's recipe in `2026-12-05-concrete-keeper-actor.md` §10 (step 4: M, X, the statistic, the pinned builds, CPUs 10–11);
- #1087's A/B (its body: the cells, base/base2/head, the +20 malloc stop rule);
- the cells' flags as `2026-11-25-k1b-4-keeper-model-and-behavior.md` §7 gives them;
- EncodingBenchmark's perf window (`BenchmarkConfig.swift:825–830`: `ENCODING_BENCHMARK_PERF_CONTROL`, `ENCODING_BENCHMARK_PERF_WINDOW=nonsync|ticks|iteration`);
- the off-path instruction gate's `perf stat --delay=-1 --control` use (`2026-11-13-off-path-instruction-gate.md`).
