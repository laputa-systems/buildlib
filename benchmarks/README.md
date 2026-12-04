# Offline buildlib / mise shootout

Use a native supported host, an already-installed Python 3.15+ (prefer the
consumer-pinned python-build release), a C compiler for the child probe, and
Linux `unshare` with user/network namespaces or macOS `sandbox-exec` with
network denial. Timing requires Joshua's
[`perf-gate-ready`](https://github.com/joshuarli/usr/blob/main/dotfiles/base/.local/bin/perf-gate-ready)
on PATH or passed by absolute path. Don't run another benchmark or build at the
same time. The driver refuses timing if the guard or host-load gate fails.

Prepare the official standalone [mise v2026.12.2 release](https://github.com/jdx/mise/releases/tag/v2026.12.2)
for your host before running. For Linux x86-64 glibc, for example:

```sh
mkdir -p .work/tmp .work/shootout-tools
TMPDIR="$PWD/.work/tmp" gh release download v2026.12.2 -R jdx/mise \
  -p mise-v2026.12.2-linux-x64 -D .work/shootout-tools
chmod +x .work/shootout-tools/mise-v2026.12.2-linux-x64
```

Use the matching `linux-arm64`, `linux-x64-musl`, `linux-arm64-musl`, or
`macos-arm64` asset on other supported hosts. The driver checks the official
release asset SHA-256 against its pinned digest and records mise's source
revision. Set `PYTHON` to the exact interpreter you want to measure, and
describe its build and the host (including virtualization and emulation):

```sh
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="\
  --mise .work/shootout-tools/mise-v2026.12.2-linux-x64 \
  --python-provenance 'CPython 3.15.x from <release or distribution>' \
  --host-details 'Linux x86-64 glibc, native hardware, no emulation'"
```

Add `--controls-only` to validate the setup without timing or
`--samples 3 --warmups 3` for an exploratory run. `--source /path/to/checkout`
selects a buildlib source tree; the harness and interpreter stay fixed.
`--source /path/to/baseline --candidate /path/to/candidate` runs the controls
for both revisions and interleaves both with the same mise lane in each block.
Both revisions use separate project and install state. The summary retains
the baseline comparison and adds `candidate_vs_mise` for each timed workload.
`--cc /path/to/clang` selects the compiler. Neither the Make target nor the
driver acquires dependencies. The driver verifies the network guard against
a known-reachable parent canary before launching any workload.

### Baseline versus candidate

From the candidate checkout, with a detached baseline worktree and the pinned
interpreter and mise binary already installed, run:

```sh
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="\
  --source /path/to/baseline --candidate . --startup \
  --mise /path/to/pinned/mise \
  --python-provenance '<python-build release>' --host-details '<OS, loader, virtualization>'"
```

Use the full default 30 measured blocks and three warmups for a comparison.
Each block includes one bare `python -c pass` on the same interpreter. The
1.25× score uses the median paired ratio of buildlib time minus that block's
startup time to unadjusted mise time. The summary retains raw lane statistics
and raw paired ratios alongside normalized statistics.
`--startup` also pairs bare `python -c pass` with mise's whole single readiness
check in separate randomized blocks under the same guard and host-load checks.
It writes `startup-commands.json`, `startup-samples.jsonl`, and
`startup-summary.json`; the diagnostic reports the remaining time against
`1.25 × mise`; those separate samples do not enter workload scoring.

Normal CI runs the controls only on Ubuntu arm64. For timing, dispatch the
**offline performance** workflow with the full baseline SHA (the default is
the unchanged P2 source); the selected workflow ref is the candidate.
Each runner uploads its own provenance, controls, samples and summaries.
The Ubuntu jobs use native CPU architectures and musl Python with the Ubuntu
userland, not Alpine. Treat failures or load-gate rejections as incomplete
measurements; do not use their raw samples to claim a performance result.

### Results

Each run writes a new `.work/shootout-*` directory with fixture/config files,
`provenance.json`, `controls.jsonl`, `samples.jsonl` for timed runs, and
`summary.json` for completed runs. If the post-run load gate fails, only
`discarded-summary.json` is written; don't use it to claim a result. Ctrl-C
stops the run; completed observations remain and reruns use fresh workspaces.

The matrix and guardrails are in the [roadmap](../docs/roadmap.md). The
readiness score uses the same `/bin/sh -c` plus native child on both sides;
the buildlib direct argv lane is shown separately in the JSON. Negative graph
and install cases aren't timed. Both installers reject the unsafe traversal
member and both enforce pinned size and checksum; on the truncated fixture,
buildlib reports size first and mise reports checksum first. Buildlib's
resource lock is a correctness-only control, not a mise comparison.

Installation cache hits reuse a validated installation even with the archive
absent. Local fixture installation measures a real install with an empty
application cache but a warm OS page cache; the benchmark-only buildlib
transport adapter serves exactly one local artifact and retains the CLI,
verification, extraction and publication. These are not download benchmarks.

The default run keeps 30 fresh-process pairs per workload after three excluded
warmup pairs. Raw data includes lane order, elapsed nanoseconds, process
status and output. The summary gives median, nearest-rank p95 and median
absolute deviation in milliseconds, median paired added milliseconds, and
the median of the paired normalized ratios with a fixed-seed
percentile bootstrap interval (10,000 resamples). The target is demonstrated
only when the upper 95% bound is at most 1.25; an interval straddling 1.25 is
inconclusive. A small run, missing workload or failed control cannot qualify.

## Attribution runs

Use a completed run's `provenance.json` to replay the same `argv`, `cwd`, and
`environment` from `commands`. Keep the recorded source checkout and prepared
workspace available. Run these diagnostics on warm prepared lanes separately
from the headline timing, under an independently verified OS network guard:

- For interpreter startup, use the `ready-one` buildlib lane's interpreter,
  working directory, and environment, and launch `python -c pass` with
  the same three warmups, 30 samples, and pre/post host-load checks.
- For the same lane, insert `-X importtime` after the interpreter and save
  stderr. Run it again with `-m cProfile -o <absolute-path>` after the
  interpreter; read that profile by cumulative time with `pstats`.
- On Linux, prefix the recorded command with
  `strace -f -c -e trace=%process,%file --` to count process and file calls.
  Compare counts, not strace timings. An `execve` count includes the original
  CLI and any shell `exec`, not just newly created processes.

These separately collected diagnostics explain costs but do not change measured workload times or scores.

## P2 baseline: Linux x86-64

Buildlib source `c70c22471657c9296b446ab34b8c7a4bca1998d7` and harness
`6ced98d226c425e3f3a434c1e1a952bef15057ba` were both clean. The interpreter
was the consumer-pinned python-build CPython 3.15.1 x86-64 musl release
`release-fdb098969e501918275485685ef4298b4c9fb8e3` (ThinLTO); the competitor
was the pinned mise v2026.12.2 linux-x64-musl binary. The Ubuntu 22.04 KVM host
used an Intel Xeon CPU and mounted the locked Alpine 3.24.2 musl loader in a
private namespace, without an interpreter wrapper or emulation. The shell
and C probe used glibc: this was not a native Alpine run.

The host-load checks passed before and after timing. The isolated child had
only `lo` and could not reach the host canary (errno 101). All 44 control
observations completed as expected. All 792 process observations succeeded,
including 72 warmups: 30 measured blocks and 3 warmups per workload, with
the direct argv lane included where present. The full local run is
`.work/shootout-ykbtjyoh/`, with separate diagnostics in `attribution/`.

These historical P2 results predate startup normalization. Times are median /
p95 / MAD in ms. The ratio is the median of paired
buildlib/mise elapsed-time ratios, with its deterministic 95% paired bootstrap
interval. Added ms is the median paired difference. Direct argv is not scored.

| Workload | Buildlib | mise | Buildlib direct | Ratio [95% CI] | Added ms |
| --- | --- | --- | --- | --- | --- |
| ready-one | 112.24 / 130.32 / 1.60 | 12.88 / 15.26 / 0.61 | 113.29 / 150.49 / 2.24 | 8.77 [8.56, 9.24] | 99.48 |
| ready-chain-16 | 127.23 / 145.52 / 2.96 | 25.70 / 28.20 / 0.80 | 120.15 / 133.60 / 2.62 | 4.99 [4.89, 5.08] | 100.87 |
| ready-independent-16-j1 | 127.04 / 140.31 / 1.70 | 25.96 / 28.50 / 0.62 | 120.12 / 130.11 / 1.58 | 4.92 [4.85, 5.06] | 101.25 |
| ready-independent-16-j4 | 116.78 / 123.22 / 0.83 | 16.73 / 20.66 / 0.54 | 115.40 / 121.55 / 1.04 | 7.02 [6.88, 7.19] | 99.84 |
| ready-diamond | 113.20 / 121.67 / 2.03 | 13.98 / 15.09 / 0.35 | 110.82 / 122.47 / 1.49 | 8.15 [8.03, 8.28] | 99.12 |
| ready-installed | 110.50 / 119.95 / 1.34 | 14.01 / 15.09 / 0.34 | 111.15 / 119.13 / 2.24 | 7.95 [7.80, 8.13] | 96.58 |
| installed-cache-hit | 107.98 / 111.45 / 1.09 | 19.46 / 20.51 / 0.30 | — | 5.53 [5.47, 5.59] | 88.42 |
| local-fixture-install-tiny | 118.45 / 128.88 / 0.97 | 32.19 / 35.08 / 0.78 | — | 3.73 [3.65, 3.78] | 86.46 |
| local-fixture-install-1mib | 134.52 / 148.43 / 1.45 | 44.52 / 47.84 / 0.99 | — | 3.02 [2.98, 3.07] | 89.87 |

All nine workloads missed the 1.25 target. Bare interpreter startup
(`python -c pass`) measured 12.042 / 13.395 / 0.182 ms. The separate
`ready-one` profile recorded 107 ms cumulative in top-level import loading
out of 114 ms profiled, 6 ms in `project.check`, and 2 ms in `run_process`.
`-X importtime` reported 44.1 ms cumulative for `buildlib.locks` and 8.99 ms
for `buildlib.project`. These instrumented times are not projected savings.

The matched `ready-one` trace counted 974 `stat` calls and 3 `execve` calls
for buildlib, versus 192 and 3 for mise. Direct buildlib used one fewer
`execve` without lowering the `ready-one` median. Start P3 with the eager
download/archive imports rather than removing the shell from the matched lane.
