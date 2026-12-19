# Offline buildlib / mise shootout

Use a native supported host, an already-installed Python 3.15+ (prefer the
consumer-pinned python-build release), a C compiler for the child probe, and
Linux `unshare` with user/network namespaces or macOS `sandbox-exec` with
network denial. Don't run another benchmark or build at the same time. The
guard must pass before any workload runs. The local host check records
one-minute load before and after timing, compared with 0.7 per allocated CPU
(including cgroup v2 quota on Linux). Busy-host observations are retained as
inconclusive; missing telemetry permits exploratory observations only. An
optional `--perf-gate /path/to/perf-gate-ready` replaces the local check (exit 0
for valid, 75 for busy; the post-check passes `-1`). The adapter runs inside
network isolation. If macOS `sandbox-exec` blocks `perf-gate-ready` from
reading the process list, keep the built-in check and run `perf-gate-ready`
before the command and `perf-gate-ready -1` after it, outside the sandbox.
Retain both strict exits alongside the run. If either fails, do not qualify
the run. Lane failure remains incomplete regardless of the host result.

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

List the registry with `make shootout-list`. The default selection is the
original nine workloads. Pass comma-separated names or areas (`readiness`
and `install`), and optionally repeat `--skip NAME=REASON`. Add `--dry-run`
to print the selected plan without creating fixtures. `make shootout-check`
or `--controls-only` runs correctness controls without timing.
`--tier change` takes three warmup and three measured blocks (exploratory);
the default `--tier scenario` takes three warmup and 30 measured blocks.
`--tier edit` runs only controls; for the Edit harness suite use
`python -m pytest -q tests/test_shootout.py`. Full requires explicit selection;
R0 has only the original standard-scale workloads, not the later Full sweeps.

To exercise baseline and candidate together on Linux x86-64, with Python
3.15 on PATH and the pinned mise downloaded above:

```sh
git worktree add --detach .work/reference ae84ddfc6d3fc8fa814b3ac1e94f72b81bcce6e4^
export TMPDIR="$PWD/.work/tmp"
args="--mise .work/shootout-tools/mise-v2026.12.2-linux-x64 --python-provenance CPython-3.15 --host-details Linux-x86_64-glibc --baseline-source .work/reference --source . --workloads ready-one,local-fixture-install-tiny"
make shootout-check SHOOTOUT_ARGS="$args"
make shootout SHOOTOUT_ARGS="$args --tier change"
```

Set provenance and host details to match the interpreter and machine used.
With `--baseline-source`, `--source` is the candidate (defaults to this checkout).
The harness and interpreter stay fixed, and both revisions use separate project
and install state. Identical runtime trees require `--allow-aa` and remain
exploratory. The summary retains the baseline comparison and adds
`candidate_vs_mise` for each timed workload.
`--cc /path/to/clang` selects the compiler. Neither the Make target nor the
driver acquires dependencies. The driver verifies the network guard against
a known-reachable parent canary before launching any workload.

Each run writes a new `.work/shootout-*` directory with fixture/config files,
`provenance.json`, `controls.jsonl`, `samples.jsonl` for timed runs, and
`summary.json` for completed runs. Each warmup and measured observation
records its untimed oracle result. A failed observation is retained and
makes the workload incomplete rather than being rerun. Ctrl-C stops
the active lane and cleans up owned fixture processes; completed observations
remain and reruns use fresh workspaces.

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
the median paired ratio of buildlib time minus bare Python startup to the
unadjusted mise time. Each block interleaves one `python -c pass` with the same
interpreter. The summary retains raw ratios and wall times alongside net buildlib
times. The confidence interval uses a fixed-seed
percentile bootstrap interval (10,000 resamples). The target is demonstrated
only when the upper 95% bound is at most 1.25; an interval straddling 1.25 is
inconclusive. A small run, missing workload or failed control cannot qualify.

## Offline mise campaign

One command qualifies the campaign gates on any supported host (Linux x86-64 or
arm64 musl, macOS arm64):

```sh
make campaign PYTHON=/path/to/python3.15
```

It downloads the XSH runtime that `bootstrap/xsh-runtime.lock` pins and the
pinned mise into `.work/campaign/`, checks their digests, checks out the Python
reference, runs the shootout rows below, prints one verdict per gate, and on
Linux traces a warm offline setup. It needs `cc`, `git` and `curl`, plus
`unshare` and `strace` for the trace. Downloads happen before the network guard.
`CAMPAIGN_ARGS='--workloads ready-one,cache-key'` selects rows, and
`CAMPAIGN_ARGS='--report .work/shootout-RUN'` reprints a finished run's table.

| Gate | Rows | Requirement |
| --- | --- | --- |
| 1 warm resolution and cache hits | `toolset-resolve`, `toolset-install-warm`, `installed-cache-hit` | XSH/mise at most 0.5 |
| 2 fresh single check | `ready-one` | XSH/mise at most 0.5 |
| 3 CI cache key | `cache-key` | XSH median under 5 ms |
| 4 no-op reconciliation | `reconcile-noop-j1`, `reconcile-noop-j4` | XSH/Python at most 0.5 |
| 5 serial graphs | `ready-chain-16`, `ready-independent-16-j1`, `ready-layered-j1` | XSH/mise at most 1.0 |
| 5 parallel graphs | `ready-independent-16-j4`, `ready-diamond`, `ready-layered-j4` | XSH/mise at most 0.8 |
| 6 large install | `large-install`, `local-fixture-install-1mib` | XSH/Python at most 1.0, peak RSS reported |
| 7 warm offline setup | `offline_setup.py` | no Python or downloader exec, no internet connect |

The toolset rows use the thirteen tools that the `stuff` owned-tools image
installs, built as release layouts with a buildlib lock and the equivalent mise
`http:` configuration. `large-install` is a generated 1,500-file, 96 MiB
toolchain; its untimed peak-RSS control runs each lane under
[`peak_rss.c`](peak_rss.c). A lane's `ru_maxrss` in the per-sample resources
starts at the harness's own high-water mark on Linux, so use the control for
memory claims about small processes.

The launcher's runtime digest check is not inside a timed lane. It costs about
0.34 s per call with BusyBox `sha256sum` on a host without SHA instructions.

### Results on Linux x86-64 musl, 2026-12-14

Both runs are `make campaign` with the shipped XSH runtime `439ecf3d`, on a
32-thread host with other work on it, restricted to eight CPUs. The
[baseline](results/blib-campaign-baseline-linux-musl/) is before any
optimization; the [final run](results/blib-campaign-final-linux-musl/) is after
the launcher's narrow entries. Ratios are paired medians. Absolute times moved
by about 3x with host load between runs, so compare ratios.

| Gate | Row | Required | Baseline ratio | Final ratio [95% CI] | Verdict |
| --- | --- | --- | ---: | --- | --- |
| 1 | `toolset-resolve` | XSH/mise 0.5 | 1.880 | 0.763 [0.733, 0.817] | unmet |
| 1 | `toolset-install-warm` | XSH/mise 0.5 | 0.853 | 0.627 [0.588, 0.659] | unmet |
| 1 | `installed-cache-hit` | XSH/mise 0.5 | 0.980 | 0.998 [0.916, 1.046] | unmet |
| 2 | `ready-one` | XSH/mise 0.5 | 2.233 | 2.174 [2.098, 2.240] | unmet |
| 3 | `cache-key` | XSH under 5 ms | 57.6 ms | 11.8 ms [11.4, 12.0] | unmet |
| 4 | `reconcile-noop-j1` | XSH/Python 0.5 | 0.421 | 0.466 [0.424, 0.508] | inconclusive |
| 4 | `reconcile-noop-j4` | XSH/Python 0.5 | 0.349 | 0.390 [0.380, 0.410] | met |
| 5 | `ready-chain-16` | XSH/mise 1.0 | 2.443 | 2.691 [2.593, 2.743] | unmet |
| 5 | `ready-independent-16-j1` | XSH/mise 1.0 | 2.422 | 2.632 [2.453, 2.704] | unmet |
| 5 | `ready-layered-j1` | XSH/mise 1.0 | 2.541 | 3.154 [2.858, 3.562] | unmet |
| 5 | `ready-independent-16-j4` | XSH/mise 0.8 | 2.464 | 2.373 [2.264, 2.478] | unmet |
| 5 | `ready-diamond` | XSH/mise 0.8 | 2.307 | 2.365 [2.317, 2.486] | unmet |
| 5 | `ready-layered-j4` | XSH/mise 0.8 | 3.346 | 2.257 [2.117, 2.483] | unmet |
| 6 | `large-install` | XSH/Python 1.0 | 1.210 | 0.833 [0.807, 0.860] | met |
| 6 | `local-fixture-install-1mib` | XSH/Python 1.0 | 0.170 | 0.212 [0.191, 0.224] | met |

Peak RSS on `large-install` in the final run: XSH 42.3 MiB, Python 33.3 MiB,
mise 57.6 MiB. Gate 7 is met: the warm offline setup made 40 `execve` calls,
none of them Python or a downloader, and no internet connection.

The two `cache-key` times were taken under different load. Against Python in the
same run, XSH went from 0.344 to 0.150.

The readiness rows, the reconciliation rows, `installed-cache-hit` and
`large-install` run code this work did not change, so their movement between the
two runs is host noise. `installed-cache-hit` runs the test adapter, not the
launcher's `tools_install.xsh`.

### What the open XSH changes add

[xsh#250](https://github.com/laputa-systems/xsh/pull/250) stops preparing
imported functions a run cannot reach.
[xsh#257](https://github.com/laputa-systems/xsh/pull/257) wakes a process wait
when the child exits instead of polling each millisecond. Neither is merged, so
no table above includes them.

The check below replays the final run's XSH and mise commands on a local build
holding both changes, against unpatched XSH `master` (`9058b60fc`) built the
same way. It takes 20 interleaved wall-time samples per lane. It is not a
retained bundle and does not decide a gate.

| Row | `master` ms | Both changes ms | `master`/mise | Both/mise |
| --- | ---: | ---: | ---: | ---: |
| `toolset-resolve` | 8.5 | 7.7 | 0.87 | 0.78 |
| `toolset-install-warm` | 17.3 | 16.5 | 0.72 | 0.70 |
| `installed-cache-hit` | 12.7 | 11.7 | 1.14 | 1.05 |
| `ready-one` | 18.2 | 13.3 | 2.47 | 1.77 |
| `cache-key` | 10.5 | 9.3 | — | — |
| `ready-chain-16` | 45.1 | 25.3 | 3.37 | 1.92 |
| `ready-independent-16-j1` | 44.3 | 23.9 | 3.48 | 1.87 |
| `ready-layered-j1` | 102.7 | 53.8 | 4.21 | 2.17 |
| `ready-independent-16-j4` | 27.9 | 22.9 | 2.59 | 2.12 |
| `ready-diamond` | 25.5 | 18.1 | 2.66 | 1.90 |
| `ready-layered-j4` | 37.1 | 34.1 | 3.42 | 3.18 |

The two changes are not enough for gates 1, 2, 3 or 5. An empty script starts in
under 2 ms, so the remaining cost is loading the program. XSH verifies a cached
prepared program again on every launch: a sampled self-time profile of a warm
hit put about 60% of CPU in IR verification and the allocations it causes.
Skipping the verifier is not a one-line change, because execution reads a table
the verifier builds. Trusting a cached image is an XSH design decision.

## XSH spike

The experimental X0 mode runs only the single-command `ready-one` pilot.
`src/buildlib/xsh/runtime.lock` pins XSH source; prepare a matching optimized `xsh` and
`xsht` before running. Untimed admission uses `strace` on Linux. On macOS
it builds [`launch_trace.c`](launch_trace.c) with the system `cc` and loads
it through `DYLD_INSERT_LIBRARIES`; `dtruss` would require disabling System
Integrity Protection. dyld purges `DYLD_*` when SIP-protected `/bin/sh`
starts, so the macOS chain ends at `/bin/sh` and the probe marker proves the
probe ran. Each admission control records that limitation. The
runtime manifest is a JSON object with `source` (the pinned commit),
`build`, `target`, `linkage`, `patch` (null when unpatched), and a
`sha256` object with `xsh` and `xsht` binary digests. The [refreshed
pilot provenance](results/x0-ready-one-xsh66-vm/provenance.json) describes
the build and product identities for the current pin. Build and tool
acquisition are outside the measured interval.

```sh
mkdir -p .work/tmp
export TMPDIR="$PWD/.work/tmp"
git worktree add --detach .work/python-reference 497ea4481d365510de1bd2afb0a09fa47d203877
make test-xsh PYTHON=/path/to/python3.15 XSH=/path/to/xsh XSHT=/path/to/xsht \
  XSH_PROVENANCE=/path/to/runtime.json XSH_AREA=readiness
args="--source $PWD/.work/python-reference --xsh /path/to/xsh --xsh-source $PWD --xsh-provenance /path/to/runtime.json --mise /path/to/mise --python-provenance distribution-build --host-details actual-host --workloads readiness,ready-layered,ready-closure"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="$args --dry-run"
make shootout-check PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="$args"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="$args --tier change"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="$args --tier scenario"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS='--summarize benchmarks/results/x0-ready-one-vm'
```

To run the same native and differential checks against a local zxsh candidate,
use the check driver directly from the repository root with the test environment active.

```sh
PYTHONPATH=src python benchmarks/xsh_check.py --runtime zxsh \
  --xsh ./bin/zxsh --xsht ./bin/zxsht --area all
```

The first stdout line records the selected runtime, resolved paths and SHA-256
digests as JSON. The paths must resolve to distinct executable files named
`zxsh` and `zxsht`, respectively. This mode trusts those local files and rejects
`--provenance`. The default Rust mode still requires provenance matching both
executables. Candidate checks leave shootout admission and release pins unchanged.

For the shootout, the three `--xsh*` options are all-or-none. In this mode `--source` names
the unchanged Python reference, not an additional Python contender. The
registry with these options and `--list` shows support and exclusions;
running unsupported selections fails before creating fixtures. XSH emits an
ordinary buildlib report from the generated TOML and runs the same shell/exec
argv as Python and mise. Admission observes the actual imported source
closure and exec chain, checks the expected probe marker, and rejects a
forged exit-zero report. The version-4 summary compares raw elapsed wall
time with no startup subtraction and records a shared XSH launch admission
separately from workload controls. Older modes and bundles retain their
original policies. `XSH_AREA=all` runs every area's native tests and
differential steps once each. X1 runs ten readiness rows, with mise excluded from
the two closure rows. Their caches are prepared by the Python reference
outside measurement; the XSH readiness command only reads those caches.
See the [parity register](xsh/readiness-parity.json) for coverage and exclusions.

For X2, use `--workloads install` and `make test-xsh XSH_AREA=install` with the
same runtime options. The adapter accepts only the supplied release URL and
returns the fixture's bytes to the regular installer. The entire adapter
invocation is timed, and source admission verifies its distinct closure.
The untimed oracle checks each lane's payload and publication identity;
the bare install's directory-only fast path is not readiness's executable
validation, nor does it claim equivalence with mise for partial state.

The [original pilot result](results/x0-ready-one-vm/) is exploratory KVM
evidence, not a native qualification. See the [buildlib compatibility shim
and unwrapped XSH reproducer](xsh/) before resuming scaled readiness.

For X3, select `--workloads reconcile-library` (no mise) and run
`make test-xsh XSH_AREA=reconcile` with the pinned runtime options above.
Each timed session runs the same consumer command twice in fresh processes;
the tree resets before the timer and is checked after both invocations.
Separate untimed journeys test conflict, failed verification, and callback
overlap and resource exclusion.
`make test-xsh XSH_AREA=reconcile` also runs a `rolling` journey at jobs 2
that mirrors `test_blocked_task_does_not_delay_independent_ready_task`.
Both runtimes must fill a freed worker slot with the task that releases a
waiting peer, so all three tasks apply with the same receipt. XSH's
`check_graph.reconcile` runs as a work list (`queue |> par-map` consumed by
`for`) and starts each ready task as soon as a slot and its resources free.

## Resources and the regression gate

Each sample also records the lane process's `wait4` resource usage: user and
system CPU, peak RSS, and block input/output operations. CPU includes every
descendant the lane reaped. Peak RSS is the lane process's own on macOS and
includes reaped descendants on Linux, so a shell-wrapped lane's macOS peak is
the shell's. A sample that timed out or was killed has no usage record. The
summary adds `resources` to each row: per-lane median and p95 CPU, median and
maximum peak RSS, and median block I/O. With `--baseline-source`, it also adds
`cpu_candidate_over_baseline`, a paired CPU ratio with the same bootstrap
interval and outcome rules as elapsed time. CPU is the compute-cost measure;
elapsed time stays the headline. A busy or unavailable host, an A/A run, or the
Change tier marks the CPU outcome inconclusive, as it does for elapsed time.

`--fail-on-regression` exits 3 when a decided row regresses beyond its paired
interval by more than 10% in median elapsed time or CPU. It applies to a
finished run and to `--summarize` on a retained bundle; incomplete runs still
exit 1. Exit 0 means no decided regression, not that every row qualified.
Check the host verdict and row outcomes before drawing a no-regression
conclusion. For qualification, use the strict host check described above.
Bundles recorded before resource capture replay without `resources`.

## Retain and replay results

The [frozen registry and evidence index](results/README.md) identifies the
original and expanded VM comparisons and all unavailable native rows. Replay a
bundle on Python 3.15+ without mise, a compiler, a network namespace, or any
workload process:

```sh
make shootout SHOOTOUT_ARGS='--summarize benchmarks/results/original-r5-vm'
```

The replay checks the bundle's SHA-256 inventory and recomputes the saved
summary from the ordered logs. An incomplete result or a replay mismatch exits
nonzero; a valid timing target miss does not. To retain a new run, use
`PYTHONPATH=src python3.15 benchmarks/evidence.py .work/shootout-RUN benchmarks/results/RUN`
and replay it before publication. The normal CI smoke selects a small lock
and warm fetch under the same guard, without downloading mise or timing rows.

For a repeatable paired run, prepare a reference checkout at the exact
runtime commit you want to compare and provision the pinned mise and Python
outside the guard. Use a controlled host and an explicit row selection:

```sh
mkdir -p .work/tmp
TMPDIR="$PWD/.work/tmp" make shootout PYTHON=/path/to/python3.15 \
  SHOOTOUT_ARGS='--baseline-source .work/reference --source . --mise /path/to/pinned/mise --workloads ready-one,lock-scale --tier scenario --python-provenance pinned-CPython-3.15 --host-details controlled-native-host'
```

## Attribution runs

### Repeated preparation

`--workloads prepare-repeat` selects the 12 buildlib-only preparation rows
(six initial states, each run as an in-process four-pass loop and a session
of four fresh processes). For example, from the R1 branch with Python 3.15
installed:

```sh
mkdir -p .work/tmp
git worktree add --detach .work/prepare-reference 003cc8f76dacee9b6cce1c222c94dce0b663db0b
export TMPDIR="$PWD/.work/tmp"
args="--python-provenance CPython-3.15 --host-details Linux-x86_64-glibc --baseline-source .work/prepare-reference --source . --workloads prepare-repeat"
make shootout-check SHOOTOUT_ARGS="$args"
make shootout SHOOTOUT_ARGS="$args --tier change"
```

These rows require a compiler for the native executable fixture, but not mise.
They report the full elapsed time and a paired candidate/baseline ratio without
a mise target or startup subtraction. The host guard still applies. Each pass
reloads both locks and writes a numbered receipt. The driver validates receipts,
all source and installed bytes, modes, link targets, and untouched cache
identities after the timer stops. Separate instrumented controls in
`controls.jsonl` report per-pass transport, source verification, lock loading,
extraction, and installed-tool validation. Their per-operation times and total
pass time are attribution only. The fixture manifest contains pinned input and
tool payload identities; its digest is in `provenance.json`. Edit tests use
reduced payloads with the same states and topology.

### Release artifacts

`--workloads release-tree,release-assembly` selects the buildlib-only release
rows. Tree rows pack 32 or 2,048 files in neutral and application-bundle layouts
with 16 MiB of payload; assembly stages ten archives and ten manifests from
separate input directories. Both commands write and verify `SHA256SUMS`.
Validation checks every tree archive member, the manifest, and checksum coverage;
assembly validates all staged bytes. Tree controls exercise extraction, mutations
and byte-identical repacking, with separate phase timings. Results retain
compressed archive bytes and peak driver RSS.

### Binary inspection

`--workloads binary-tree` scans a 15 MiB distribution fixture, compares
discovery and inspection of 128 ELF and 128 Mach-O images, and checks every
normalization digest against the generator's independent allowed byte ranges.
Edit uses 64 regular files; Change and Scenario use the full 1,024. Nothing
from the generated images is executed. Native macOS signing is recorded as
a separate control; other hosts record it as unavailable.

### Source and install states

`--workloads lock-scale,fetch-state,install-layouts` selects 15 buildlib-only
rows. Lock-scale loads the full catalog and checks the selected closure and
64 lookup results. Fetch-state resets 24 pinned destinations for every sample
and uses local files or local failures for the two declared HTTPS mirrors.
Separate controls report the exact request order, transferred and verified
bytes, and rejection without partial publication.

Install-layouts reuses the preparation assets for cold, warm, partial, changed
pin, and installed-tool readiness cases; a separate row verifies the two-asset
kache cache identity. These aren't mise comparisons: its native install-hit
contract does not validate the same required executable state as buildlib's
cached readiness path, and the kache merge has no equivalent. The post-sample
oracle, not the timed install fast path, verifies complete payloads and retained
publication identities. Use `--baseline-source` and `--source`; Edit runs
controls with smaller fetch and tool payloads, and Change uses full payloads.

### Matched readiness diagnostics

`--workloads ready-layered,ready-closure,native-evidence` selects the expanded
readiness rows. Use `--mise PATH` for the two 48-node matched graphs (jobs 1
and 4). Their headline score uses raw elapsed time, with Python startup reported
separately. The closure and native evidence rows require `--baseline-source`
and `--source` and do not compare with mise. The closure selects 48 out of 256
checks and uses a locked tool ahead of an inherited PATH decoy. Native rows
exercise 1 KiB and 48 KiB records. Controls record observed child concurrency,
exact prerequisite and failure propagation, and rejected native outputs.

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

On macOS, which has no strace, run the recorded command with the recorded
environment from its `cwd` (`env -i KEY=VALUE ... ARGV`). Release, binary-scan
and fetch rows are buildlib-only and can be attributed this way:

- `/usr/bin/time -l ARGV` reports peak RSS, block I/O, and instructions
  retired. Instruction counts are less sensitive to host load than time.
- Allocation: run the driver through `tracemalloc` and print the traced peak
  and top allocation sites to stderr:

  ```sh
  python3.15 -c 'import runpy, sys, tracemalloc
  tracemalloc.start(25)
  sys.argv = sys.argv[1:]
  try:
      runpy.run_path(sys.argv[0], run_name="__main__")
  finally:
      print("traced peak", tracemalloc.get_traced_memory()[1], file=sys.stderr)
      for stat in tracemalloc.take_snapshot().statistics("lineno")[:10]:
          print(stat, file=sys.stderr)' DRIVER ARGS...
  ```

- Low-overhead CPU sampling uses the standard-library profiler:
  `python3.15 -m profiling.sampling run --mode cpu --collapsed -o stacks.txt DRIVER ARGS...`.
  On macOS it needs `sudo -E` to read the child's memory; without root, use
  the deterministic `cProfile` recipe above and treat its timings as relative.
- Commands that mutate their output (release and fetch rows) need a fresh
  output or the row's reset state before each attribution run; the read-only
  `binary-tree` scan does not.

These diagnostics explain costs but do not change the headline medians.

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
