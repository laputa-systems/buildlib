# Roadmap

## Status

**Immediate priority: the offline mise performance campaign below.** Start at P1,
then optimize from the measured baseline. Buildlib remains standard-library-only
Python. Keep the existing readiness, process-cleanup, lock, and archive guarantees.

The campaign starts from buildlib `f2e5a99f6579c4595d241cd714ebc4bd4e0effb6`, which
includes the recent executable-cache and output-overflow fixes. Refresh current
main and check existing work before implementation. There are no accepted shootout
results yet; a favorable implementation-language comparison is a hypothesis.

Keep this status resumable: record the last accepted benchmark and implementation
revisions, the next experiment, and any unavailable host or capability. Deferred
work remains in [TODO.md](../TODO.md).

## Goal and boundary

Make buildlib's common operations at least **80% as fast as mise**, while retaining
Python and its current public behavior. For the same workload:

```text
relative speed = mise elapsed time / buildlib elapsed time
target: relative speed >= 0.80
equivalently: buildlib elapsed time / mise elapsed time <= 1.25
```

This is a per-workload target, with absolute milliseconds reported alongside it.
Do not reinterpret it as buildlib taking 80% of mise's time. An aggregate cannot
hide a missed common-operation target. A result whose uncertainty straddles the
threshold is inconclusive. A startup-limited miss remains a miss; any alternative
absolute-latency objective needs a separately recorded owner decision.

Measure fresh CLI processes, configuration and environment resolution, installed
tool handling, dependency execution, and verified local artifact installation.
Remove public-network variability with small deterministic fixtures and an OS
network guard. Preserve real validation, hashing, extraction, and publication.

Do not expand buildlib's feature surface to resemble mise, change its lock schema,
add runtime dependencies or native accelerators, or introduce a resident service
to hide Python startup. In-process measurements are attribution only. Existing
build systems and Stuff's native publication checks remain authoritative.

## Sequence

| Step | Work | Acceptance |
| --- | --- | --- |
| P1 | Implement the offline shootout and semantic controls in this repository | One documented command runs with networking blocked, validates the controls, and writes complete raw results and provenance |
| P2 | Establish the unchanged baseline on supported Python | Fresh-process results for every matched workload; import and process attribution; unavailable platforms named |
| P3 | Optimize measured costs in small steps | Paired before/after evidence, unchanged correctness, and required tests/lint for each accepted change |
| P4 | Qualify the candidate and add a durable operating path | Repeatable native results, correctness smoke in normal CI, controlled performance comparison, consumer checks before release |

### P1: an honest offline shootout

Use a small standard-library driver under `benchmarks/`, a short usage document,
and generated fixtures/results under `.work/`. Add a discoverable Make target.
Keep the harness specific to this campaign; a general benchmarking framework is
unnecessary. All preparation, compilation, trust setup, and dependency acquisition
happen outside measured intervals. The measured command must never download its
interpreter, competitor, test dependencies, or fixtures.

Pin mise **v2026.12.2**, source commit
`0fcd81954543cce79e4777fda01ad3d32872efcf`, initially. Use the corresponding official
release binary for each host and record/verify its digest. Keep the pin unchanged
within an experiment. Later competitor updates require a separately named baseline.
Run buildlib on the supported Python 3.15+ interpreter; prefer the pinned owned
runtime used by its consumers. Record the exact interpreter and build provenance.

#### Matched workloads

| Workload | Buildlib | Mise | State and boundary |
| --- | --- | --- | --- |
| One readiness check | `python -m buildlib check dev --json` | `mise doctor project --json` | No owned tools; one identical quiet child |
| Serial and parallel checks | Same command with generated profile | Same command with generated doctor checks | A 16-check chain, 16 independent checks at jobs 1 and 4, and a fork/join diamond |
| Readiness with an installed tool | Same command with a locked fixture tool | Same command with an installed `http:` fixture tool | Actual selected executable, cwd, and environment verified |
| Installed cache hit | Normal `tools install` CLI | Normal `mise install` CLI | Valid installation already exists; prove it is reused |
| Local fixture installation | Real installer through the transport adapter below | Native `http:` backend with a `file://` URL | Empty application install state; identical archive, size, digest, and resulting executable |

Use `mise doctor project` for readiness: it supports prerequisite success,
independent checks continuing after a failure, bounded jobs, and JSON results.
Generate a separate project for each graph so its entire doctor graph matches
buildlib's selected dependency closure. Do not substitute a successful task-cache
hit for executed checks.

Mise diagnostics invokes a shell. For the matched lane, use
`shell = "/bin/sh -c"` with `run = "exec /absolute/native-probe ..."`, and give
buildlib the identical shell argument vector. Also report buildlib's natural direct
argv path separately. Use the same native child bytes for both; avoid a shell builtin
on one side, a Python child on the other, long sleeps, or artificial work that buries
the overhead. Marker-writing correctness probes run outside timed samples.

Do not compare bare `mise exec` with `buildlib exec --require`: the latter runs
prerequisites. A separate workflow comparison may compose mise diagnostics and
execution, provided both run the same checks and final command and the extra
invocations are disclosed. Keep it separate from the matched readiness score.
Resource exclusion is a buildlib correctness case; mise doctor has no matching
resource-lock surface.

#### Artifacts and network isolation

Generate at least a tiny executable archive and a roughly 1 MiB fixture with
several files. Fix member order, modes, timestamps, ownership, and random seed.
Use identical `.tar.xz` bytes, SHA-256, size, and extracted payloads on both sides.
Configure mise's native HTTP backend explicitly, including checksum, size,
stripping/renaming behavior and `shared_extraction = false`. Use exact versions,
with no plugin startup, registry aliases, or floating resolution.

Buildlib's installer constructs GitHub HTTPS URLs. A benchmark-only adapter may
map the one expected release URL to the prepared local file URI. Reject unexpected
requests. Retain the real CLI and `fetch_input`, streaming size/digest checks,
atomic download publication, safe extraction, executable publication, and cleanup.
Do not mock those operations or add a production URL override solely for timing.
Label this row **local fixture installation**, not production network downloading.
The installed-cache comparison uses the unmodified CLI.

Place the entire driver and its descendants inside an effective OS network guard
once, outside timing: for example, an isolated Linux user/network namespace or a
working macOS `sandbox-exec` network-denial profile. Verify the guard in a child.
Use a known-reachable preparation-time canary and record the actual OS denial or
namespace isolation; a connection refused by an absent service proves nothing.
If enforcement is unavailable, report the prerequisite and refuse a strict run.
Local-file fixtures need no loopback HTTP exception. A proxy setting or Python
mock alone does not constrain all descendants.

Isolate each contender's HOME, XDG directories, mise config/data/cache/state, and
temporary files within the generated workspace. Do this in child environments,
without editing user configuration. For mise, disable automatic installation and
self-update, set `MISE_OFFLINE=1`, trust only generated fixture paths, stop parent
config discovery, and supply empty global/system configs. Do not enable safe mode
if it disables the project diagnostics being measured. Avoid inherited hooks,
credentials, shell startup files, and unrelated user tools.

#### Correctness before timing

Prove both sides execute every intended node once, respect prerequisites, and see
the expected cwd, environment, and selected fixture executable. A failing root
must block descendants while an independent branch still completes. Include
invalid-graph controls and report semantic differences instead of weakening one
implementation to make the comparison fit.

Before installation timings, check resulting bytes, layout, executable modes, and
selection. Same-size corrupted content and truncated/wrong-size fixtures must
fail without leaving a usable partial installation. Verify the claimed shared
archive-safety behavior with an invalid-member fixture. Preserve additional
buildlib guarantees even where mise's behavior differs; exclude non-equivalent
cases from the common-operation score and document why.

Retain buildlib's existing tests for signals, deadlines, child cleanup, output
overflow, failed/empty/skipped native evidence, cache containment, required
executables, and secret-free reports. Never reuse readiness results between
invocations or bypass validation to improve a number.

### P2: baseline and attribution

Time direct argument-vector launches with a monotonic high-resolution clock.
Include interpreter startup, parsing, execution, and report output. Keep `uv run`,
shell timing wrappers, fixture setup, cache resets, validation of results, and
sandbox startup outside the measured interval for both contenders.

Distinguish **fresh process with warm prepared state** from **fresh process with
empty application install state**. The latter still reads an archive from a warm
OS file cache; do not call it a cold machine. Reset all relevant install and
extraction caches outside timing. Exclude a fixed warmup count for both contenders,
including first bytecode generation and trust/config initialization.

Use fixed-seed randomized paired blocks, initially 30 measured pairs and three
excluded warmups per workload. When comparing an optimization, interleave baseline
buildlib, candidate buildlib, and mise on the same host. Run no other benchmark or
build concurrently. Save every valid sample, execution order, return status, and
failure; do not discard slow valid runs or keep sampling until the target passes.
Freeze the exact graph/fixture matrix, jobs, and matched-versus-natural lanes
before timing. A required row that is unsupported or fails semantic controls stays
non-equivalent/incomplete in the outcome; shrinking the matrix cannot establish
general parity.

Report median and p95 wall time, dispersion, paired time ratios, a deterministic
paired-bootstrap confidence interval, and added milliseconds. State the exact
ratio statistic. Require the upper 95% interval to be at most 1.25 to call the
80% target demonstrated. Small smoke runs are exploratory. Incomplete or failed
workloads cannot produce a passing score. With 30 samples, p95 is descriptive;
the acceptance statistic is the median paired-ratio confidence interval.

Record buildlib source commit and dirty-source digest, mise binary/version/digest,
Python version/build/executable, OS/architecture/CPU, harness revision, commands,
fixture/config hashes, jobs, seeds, samples, warmups, cache state, and network guard.
Keep raw machine-readable observations and a concise readable comparison. Record
any virtualized host, alternate loader, emulation, or interpreter difference.

Measure `python -c pass` separately to expose interpreter startup. Use
`-X importtime`, targeted profiling, and subprocess/filesystem counts in separate
diagnostic runs. Do not subtract startup from buildlib's headline time or benchmark
an instrumented competitor against an uninstrumented one.

### P3: optimize the measured costs

Start with command-boundary imports. At the starting revision, `__main__.py`
eagerly imports project execution and tool installation before parsing commands;
`project.py` imports the download/archive stack even when `project.tools` is empty.
Measure lazy dispatch and conditional tool imports while preserving exact exception
classes, structured errors, and signal behavior. Add a fresh-process regression
for the avoided imports, alongside behavioral tests.

Next follow profiles: parser construction, repeated TOML/JSON or lock processing,
repeated path resolution/stat calls, redundant graph validation/order computation,
ready-queue handling, and thread-pool cost for small graphs. Improve only a measured
cost and rerun affected cases plus the full common matrix. Keep each experiment
small enough to attribute its effect and revert an unhelpful change.

Cached readiness currently validates executable availability and containment; it
does not hash every installed payload. Preserve those checks. Treat process
supervision changes carefully: the wait timeout is a bound, not evidence of a
fixed 100 ms cost per child. Keep prompt overflow and descendant cleanup tests.

Use in-process microbenchmarks only to explain a measured end-to-end cost. Helpers
with no mise equivalent, including release packaging and ELF/Mach-O inspection,
use their own before/after workloads. Existing BLIB-6, BLIB-7, BLIB-8, and BLIB-9 in
TODO.md supply that context; do not close them merely because a CLI shootout exists.

### P4: qualify and keep it runnable

Run the first controlled comparison on an available native supported host, then
qualify macOS arm64 and Linux x86-64 musl. Run Linux arm64 when its runner is
available; record an unavailable target explicitly without extending the supported
platform set. A result on one host does not establish fleet-wide parity.

Wire a cheap offline harness/correctness smoke into normal CI. Keep full wall-time
comparisons on a controlled runner or an explicit manual performance job; noisy
shared-runner timing alone must not block unrelated correctness work. Give future
agents one documented command for a repeatable baseline/candidate comparison.

Run `make test` and `make lint` for accepted implementation changes. Before a new
release, run the existing six build-repository consumer checks against the exact
candidate wheel. Keep release and fleet pin adoption tied to that artifact's
evidence.

Close the campaign only with reproducible results, retained correctness, explicit
per-workload target outcomes, and named platform limitations. If a target remains
unmet, record the profile-backed reason and next experiment or an explicit owner
decision. Do not declare completion through a language-level assumption, selected
large workloads, changed scoring, or a missing result.

## References

- [Pinned mise release](https://github.com/jdx/mise/releases/tag/v2026.12.2)
- [Pinned project diagnostics](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/docs/configuration/project-diagnostics.md)
- [Pinned local-file HTTP backend](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/docs/dev-tools/backends/http.md)
- [Pinned mise settings](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/settings.toml)
