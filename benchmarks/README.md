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
`--cc /path/to/clang` selects the compiler. Neither the Make target nor the
driver acquires dependencies. The driver verifies the network guard against
a known-reachable parent canary before launching any workload.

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
the median of paired buildlib/mise elapsed-time ratios with a fixed-seed
percentile bootstrap interval (10,000 resamples). The target is demonstrated
only when the upper 95% bound is at most 1.25; an interval straddling 1.25 is
inconclusive. A small run, missing workload or failed control cannot qualify.
