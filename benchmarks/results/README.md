# Frozen VM reference

[Registry](registry.json) lists every required row, its lane, scale, state and
any exclusion from matching against mise. [Availability](availability.json)
records the scope of this collection: every native timing row is unavailable.

| Bundle | Rows | Blocks per row (warmups + retained) | Use |
| --- | ---: | --- | --- |
| [p2-vm](p2-vm/) | 9 | 3 + 30 | Recovered raw P2 baseline and text attribution; predates sample admission |
| [original-r5-vm](original-r5-vm/) | 9 | 3 + 30 | R0-admitted reference against unchanged P2 sources |
| [r1-vm](r1-vm/) | 12 | 3 + 3 | Repeated preparation |
| [r2-vm](r2-vm/) | 15 | 3 + 3 | Lock, fetch and install states |
| [r3-vm](r3-vm/) | 8 | 3 + 3 | Layered, closure and native evidence |
| [r4a-vm](r4a-vm/) | 5 | 3 + 3 | Release trees and assembly |
| [r4b-vm](r4b-vm/) | 1 | 3 + 3 | Binary scan; macOS signing unavailable |

Each bundle contains exact source and harness revisions/digests, command and
interpreter identities, fixture settings, host information, raw controls and
ordered observations, and the saved summary. JSON Lines logs are compressed
losslessly; `state.json.gz` holds distinct retained text configs, locks and
transport maps keyed by SHA-256. The R1 fixture manifest is copied verbatim.
Generated trees, binaries and binary profiler dumps are not tracked. The
`SHA256SUMS` in each independently replayable bundle covers all its files.
Retention is the Git history of this directory.

These are separate runs, not one pooled comparison. The expandable reference
uses candidate runtime digest `87b25881c` across all 50 rows, but different
harness revisions and baseline commits; use each bundle's exact provenance.
All were collected on an Ubuntu x86-64 KVM VM with a private musl loader. The
expanded rows are exploratory and neither a performance pass nor a regression
verdict. The original nine candidate rows all missed their normalized 1.25x
target in the R5 comparison. The expanded R3 matched rows retain their raw
headline, with startup diagnostic. No conclusion qualifies another host.

Elapsed time is fresh-process wall time; recorded initial cache/output states
do not control OS page-cache warmth. Release rows retain scoped driver peak
RSS and archive size; there is no bundle-wide process-tree peak. These VM
bundles predate per-sample resource capture: their missing CPU, allocation,
filesystem and I/O profiles are unavailable, not zero.

## Offline mise campaign on Linux x86-64 musl

The [baseline bundle](blib-campaign-baseline-linux-musl/) is `make campaign` at
`2db7d65` plus the harness that adds the campaign rows, before any XSH
optimization, on a busy 32-thread host restricted to eight CPUs. Paired ratios
are diagnostic; absolute times are not comparable with another run.
The [final bundle](blib-campaign-final-linux-musl/) repeats it at `8d1c273`, after
the launcher's narrow entries. The [campaign notes](../README.md#offline-mise-campaign)
hold both tables.

## Release, fetch and binary resources on macOS arm64

The [Scenario bundle](blib-scenario-macos/) pairs the v0.9.0 release
(`232ff3c`, baseline) against `2615b9b` (candidate) on the 12 release-tree,
release-assembly, binary-tree and fetch-state rows. It used native macOS arm64
(18 logical CPUs, no virtualization) and the python-build CPython 3.15.1, with
three warmup and 30 retained blocks per row. It is the first bundle with
per-sample `wait4` CPU, peak RSS and block I/O, and it replays with
`--fail-on-regression` exiting 0.

An XSH lane was compiling in another worktree during the run. `perf-gate-ready`
reported busy before and after, and the harness host check marked the run busy,
so every outcome is inconclusive. Interleaving reduces some drift but does
not show that contention affected both lanes equally. Exit 0 from
`--fail-on-regression` means no decided regression was reported. It does not
qualify the candidate as regression-free. The times and paired ratios below
are diagnostic only. Performance qualification requires a quiet Scenario
with valid [strict host checks](../README.md) before and after timing.

| Row | Baseline ms | Candidate ms | Elapsed ratio (95% CI) | CPU ratio (95% CI) | Candidate CPU ms | Candidate peak RSS MiB |
| --- | ---: | ---: | --- | --- | ---: | ---: |
| `release-tree-neutral-32` | 1496.136 | 1469.600 | 0.993 (0.989–1.000) | 0.996 (0.993–1.003) | 1446 | 119.2 |
| `release-tree-neutral-2048` | 2052.656 | 2033.620 | 1.001 (0.979–1.011) | 0.999 (0.980–1.008) | 1967 | 125.2 |
| `release-tree-bundle-32` | 1563.149 | 1554.186 | 1.003 (0.990–1.018) | 1.005 (0.989–1.018) | 1520 | 119.9 |
| `release-tree-bundle-2048` | 3007.204 | 3114.083 | 1.013 (0.982–1.049) | 1.005 (0.990–1.020) | 2853 | 129.0 |
| `release-assembly` | 252.366 | 253.931 | 0.999 (0.974–1.021) | 1.003 (0.990–1.013) | 232 | 25.9 |
| `binary-tree` | 919.327 | 907.068 | 0.977 (0.938–1.015) | 0.967 (0.943–1.005) | 734 | 23.8 |
| `fetch-state-cold` | 178.838 | 179.111 | 0.997 (0.976–1.031) | 1.003 (0.989–1.026) | 152 | 32.6 |
| `fetch-state-warm` | 129.355 | 129.976 | 0.997 (0.978–1.018) | 1.003 (0.991–1.018) | 113 | 29.2 |
| `fetch-state-missing` | 157.116 | 156.969 | 1.004 (0.988–1.022) | 1.002 (0.982–1.008) | 139 | 32.4 |
| `fetch-state-corrupt` | 161.479 | 162.393 | 1.007 (0.985–1.020) | 1.004 (0.999–1.015) | 143 | 32.5 |
| `fetch-state-changed` | 161.168 | 159.772 | 0.991 (0.968–1.014) | 0.995 (0.987–1.011) | 139 | 32.4 |
| `fetch-state-fallback` | 172.200 | 176.066 | 0.995 (0.982–1.023) | 1.004 (0.986–1.018) | 149 | 32.6 |

Completed work is checked by each sample's oracle: archive bytes, digest and
member count for release trees; 20 assets for assembly; 256 inspected ELF and
Mach-O images for the binary scan; and 24 files with the exact request order
for fetch. Byte totals are fixed by the pinned fixtures in the registry.
macOS counts block I/O only for operations that reach the device, so cached
reads and writes record zero; these rows' I/O volume is the completed byte
count. Real `codesign` verification passed in the binary-tree control on both
lanes. Linux musl rows were not rerun.

Reproduce it from a quiet macOS arm64 host:

```sh
git worktree add --detach .work/wt/ref-v0.9.0 v0.9.0
TMPDIR="$PWD/.work/tmp" make shootout SHOOTOUT_ARGS="--baseline-source .work/wt/ref-v0.9.0 --source . \
  --workloads fetch-state,binary-tree,release-tree,release-assembly --tier scenario --fail-on-regression \
  --python-provenance '<python build>' --host-details '<host>'"
```

## XSH work-list reconciliation on macOS arm64

The [two-row Scenario](xsh-worklist-macos/) measures buildlib `7187d269`
and XSH `cd30aa848` against the same Python checkout as X4 (`497ea448`).
Each block runs the initial and repeat reconciliation in fresh processes and
validates the receipt and resulting tree. Both rows passed all controls.
The macOS built-in gate and the separate strict pre/post checks passed. The
strict adapter cannot read the process list inside this macOS sandbox, so
its external exits are retained under `attribution/`.

| Jobs | Python median (MAD), ms | XSH median (MAD), ms | Paired XSH/Python (95% CI) |
| --- | ---: | ---: | ---: |
| 1 | 95.78 (3.33) | 57.86 (3.94) | 0.612 (0.580–0.628) |
| 4 | 96.00 (4.69) | 57.07 (2.79) | 0.585 (0.569–0.605) |

There were three warmup and 30 measured blocks per row. The XSH journey
uses less lane CPU, but this is an end-to-end comparison against Python,
not an isolated attribution to the scheduler or a before/after comparison
against the batch scheduler. It does not qualify Linux musl performance.

## XSH X0: single readiness check

The [ready-one Change pilot](x0-ready-one-vm/) retains three warmup and
three measured blocks. In raw fresh-process wall time the median was
39.981 ms for Python, 9.381 ms for XSH and 11.981 ms for mise. The paired
ratios were 0.231× Python (95% interval 0.223–0.235) and 0.769× mise
(0.756–0.790). This is an exploratory managed KVM run, not a qualified
speedup or mise target pass. The actual opened application modules and
exec chain were observed in an untimed control. No process-tree RSS, I/O
or allocation measurements were collected; the fixture completes one check
with no installation state.

The separate [66a1e397 compatibility pilot](x0-ready-one-xsh66-vm/) repeats
the same three-block Change with the new XSH pin and the buildlib lifecycle
shim. Median wall times were 40.595 ms for Python, 12.051 ms for XSH and
12.032 ms for mise. Paired raw ratios were 0.296× Python (0.278–0.297) and
0.989× mise (0.986–1.028). It remains exploratory VM evidence.

## X1: command readiness

The [Change](x1-readiness-change-vm/) and [Scenario](x1-readiness-scenario-vm/)
bundles cover all ten readiness rows on KVM, with three warmup blocks and
three or thirty retained blocks per row. Both compare raw fresh-process
elapsed time; the two closure rows compare only XSH and Python.
The Scenario's untimed closure profile separates configuration, lock lookup,
and graph execution. Recovering TOML declaration order is part of preparing
the configuration and remains inside the timed command. These are not native
performance qualification runs.

The Scenario missed the 1.25× mise target on all eight matched rows
(paired medians 2.21–4.69×). Against Python, XSH improved three rows and
regressed seven; the two closure rows were 3.54× and 4.49×. The closure-j4
profile observed 225 ms in configuration load, including 206 ms in TOML
order recovery and 6.5 ms in graph preparation, versus 55 ms running
checks. The single profiled/unprofiled wall-time comparison is diagnostic
only and does not establish profiling overhead.

## X2: bare-tool installation

The [three-block Change](x2-install-change-vm/) compares the warm cache
hit and cold tiny and 1 MiB fixtures. The raw paired XSH/Python ratios
are 0.452×, 0.262×, and 0.382×; XSH/mise ratios are 0.835×, 0.553×,
and 0.638×, respectively. The unchanged Python baseline, XSH adapter
source closure, runner identities, paired timings, and validation controls
are in the bundle. These are exploratory KVM observations, not native
qualification or equivalence for partial installs.

## X3: imported reconciliation

The [Change](x3-reconcile-change-vm/) covers two-invocation sessions on KVM.
Raw paired XSH/Python ratios were 0.478× at jobs 1 and 0.508× at jobs 4, with
three retained blocks per row and no failed controls. This is exploratory
VM evidence, not native qualification; there is no mise counterpart.

## X4: integrated native macOS Scenario

The [Scenario](x4-scenario-macos/) measures all 15 scoped rows against one
integrated application tree (`b2a87af`) on native macOS arm64 (Apple M5 Max,
18 CPUs, macOS 27.2.1, AC power, host-load gate valid before and after). It
retains 3 warmups and 30 blocks per row and compares raw fresh-process wall
time with no startup subtraction. Contestants: the unpatched XSH pin built
for aarch64-apple-darwin, the frozen Python reference `497ea44` on
python-build CPython 3.15.1, and pinned mise v2026.12.2 (`macos-arm64`).
Every semantic control passed; the bundle replays exactly. Admission used
the macOS launch observer, so the recorded exec chain ends at `/bin/sh`.

Against Python, XSH improved ten rows, regressed four (independent-16-j1,
layered-j1, closure-j1, closure-j4) and was inconclusive on chain-16. It met
1.25x mise on five of eleven matched rows (the three install rows,
independent-16-j4, layered-j4), missed four small readiness rows and was
inconclusive on chain-16 and layered-j1. Absolute times are not comparable
with the VM bundles: process launch is much slower on this host. Per-row
values are in the [roadmap disposition](../../docs/roadmap.md#x4-bounded-optimization-and-disposition).
This workstation run is the first native evidence for aarch64-apple-darwin;
it qualifies no Linux target.

[Closure profiles](x4-toml-order-profile-macos/) before and after the single
TOML order-recovery optimization are untimed `xsht profile` attribution on
the same host, not timings. The
[pre-optimization Scenario](x4-pre-optimization-macos/) times the ten
readiness rows against the frozen tree `b027638` in a separate run with the
same host and contestants. Compare its paired XSH/Python ratios with the final
bundle's, not raw medians across runs.

## XSH-217: TOML declaration-order adoption

The [adoption Scenario](xsh217-scenario-macos/) reruns the X4 command on the
same host and contestants against tree `7b25e53` and XSH pin `ca8306045`,
which reads check order through `toml.declared_keys`. It keeps 3 warmups and
30 blocks per row; every semantic control passed and the built-in load gate
was valid before and after. The stricter post-run host check read just over
its limit because of unrelated workstation load, so treat it as evidence, not
a performance pass. Compare its paired ratios with the frozen
[X4 Scenario](x4-scenario-macos/); values are in the
[roadmap](../../docs/roadmap.md#xsh-217-toml-declaration-order).

## P3: archive imports on cached tool paths

[Original rows](p3-archive-common-vm/) (30 retained blocks) and
[expanded rows](p3-archive-expanded-vm/) (three-block pilots) compare the
archive-import change with the runtime frozen as the R5 candidate
(`5381e9a`). The original rows still miss 1.25×. All times below are net of
paired Python startup; the paired delta and interval for the production
change use raw buildlib runtimes.

| Workload | R5 source net | Candidate net | Candidate/mise net | Paired raw delta |
| --- | ---: | ---: | ---: | ---: |
| `ready-installed` | 89.011 ms | 85.059 ms | 4.609× | −3.569 ms |
| `installed-cache-hit` | 59.933 ms | 53.159 ms | 2.370× | −6.512 ms |

The paired raw candidate/baseline 95% intervals exclude 1 for these two rows
(0.934–0.998 and 0.894–0.925); the other original rows are inconclusive.
Pre-change fresh-process import profiles attributed roughly 21 ms to
`buildlib.tools` on installed readiness and 29 ms on a cache hit, including
archive and scratch-directory modules that neither command uses.

## P3: single-check readiness

The [original rows](p3-single-common-vm/) compare the single-check path with
the archive-import slice. The [expanded pilots](p3-single-expanded-vm/) compare
the stacked runtime with the frozen R5 candidate. The original rows still
miss 1.25×.

| Workload | Before net | After net | Candidate/mise net | Paired raw delta |
| --- | ---: | ---: | ---: | ---: |
| `ready-one` | 52.919 ms | 42.905 ms | 3.356× | −10.298 ms |
| `ready-installed` | 72.922 ms | 63.655 ms | 3.969× | −8.994 ms |

The paired raw candidate/baseline 95% intervals are 0.832–0.856 and
0.885–0.903. The other original rows are inconclusive. In the pre-change
single-check import profile, `concurrent.futures` accounted for about 8 ms,
mostly importing logging; a validated single-check closure does not need the
worker pool. The measured source (`50b6f4b`) and the restacked source
(`21cf627`) have identical production and harness files.

## P3: hashing imports on cached tool paths

The [original rows](p3-hash-common-vm/) compare deferred hashing imports with
the single-check slice. Cached single-pin installs and readiness do not hash
payloads; downloads, verification, and cache keys still use SHA-256.

| Workload | Before net | After net | Candidate/mise net | Candidate/mise raw | Paired raw delta |
| --- | ---: | ---: | ---: | ---: | ---: |
| `ready-installed` | 67.288 ms | 55.775 ms | 3.376× | 4.171× | −10.192 ms |
| `installed-cache-hit` | 54.445 ms | 45.220 ms | 1.989× | 2.540× | −9.366 ms |

The paired raw candidate/baseline 95% intervals are 0.840–0.889 and
0.811–0.890. The other original rows are inconclusive, and all nine
still miss 1.25×.

The [expanded pilot](p3-hash-expanded-vm/) covers 34 selected buildlib-only
rows against the frozen R5 runtime. Its three-block comparisons are
exploratory, not speedup or regression verdicts.

## P3: URL imports on cached tool paths

The [two selected rows](p3-url-common-vm/) compare deferred URL imports with
the hashing-import slice. Source lock validation and release URL construction
still use the standard URL parser. The run qualifies only these two rows.

| Workload | Before net | After net | Candidate/mise net | Candidate/mise raw | Paired raw delta |
| --- | ---: | ---: | ---: | ---: | ---: |
| `ready-installed` | 54.057 ms | 50.857 ms | 3.277× | 4.068× | −2.353 ms |
| `installed-cache-hit` | 42.996 ms | 38.462 ms | 1.799× | 2.414× | −4.235 ms |

The paired raw candidate/baseline 95% intervals are 0.941–0.975 and
0.910–0.935. Neither row reaches 1.25×.

## P3 stack against frozen R5

The [nine-row scenario](p3-stacked-common-vm/) interleaves the frozen R5
runtime with the stack through deferred URL imports. Three rows improved;
the other six paired candidate/baseline comparisons were inconclusive.

| Workload | R5 net | Stack net | Stack/mise net | Stack/mise raw |
| --- | ---: | ---: | ---: | ---: |
| `ready-one` | 54.561 ms | 44.212 ms | 3.246× | 4.280× |
| `ready-installed` | 77.132 ms | 51.106 ms | 3.184× | 3.970× |
| `installed-cache-hit` | 58.116 ms | 38.833 ms | 1.810× | 2.406× |

All nine still missed 1.25× net of startup. This VM run does not qualify
native platforms.

## P3: atomic-write and diagnostic imports on bare cache hits

The [two selected rows](p3-cache-miss-common-vm/) compare the bare tool
cache paths with the URL-import slice. Atomic publication, standard-layout
asset naming, and error hints still load their existing helpers when needed.

| Workload | Before net | After net | Candidate/mise net | Candidate/mise raw | Paired raw delta |
| --- | ---: | ---: | ---: | ---: | ---: |
| `ready-installed` | 54.121 ms | 54.513 ms | 3.218× | 4.024× | +0.544 ms |
| `installed-cache-hit` | 41.074 ms | 38.944 ms | 1.622× | 2.248× | −1.976 ms |

The installed-cache-hit paired raw candidate/baseline 95% interval was
0.918–0.980; installed readiness was inconclusive (0.994–1.031). Neither
row reaches 1.25×.

## P3: command-specific CLI parser construction

The [nine-row comparison](p3-parser-common-vm/) uses main at `50cc94b` as
the baseline. The candidate avoids registering arguments for unrelated
commands when the first token identifies a command. Root help still uses
the full parser, and argparse still parses every invocation.

| Workload | Main net | Candidate net | Candidate/mise net | Paired raw ratio (95% CI) |
| --- | ---: | ---: | ---: | ---: |
| `ready-one` | 43.205 ms | 42.138 ms | 3.269× | 0.984 (0.970–0.992) |
| `ready-installed` | 50.358 ms | 49.122 ms | 3.368× | 0.982 (0.972–0.994) |

The other seven rows were inconclusive. All nine still missed 1.25× on the
Ubuntu x86-64 VM; this is not native qualification.

## P3 round 2: deferred source-lock imports and serial readiness

The [nine-row comparison](p3-round2-common-vm/) interleaves clean main
(`50cc94b`) with the clean three-optimization stack (`42e8b0e`). Cached
tool paths no longer import the source-lock module; validation failures and
cache misses still use the existing lock code. Readiness runs a chain or a
one-job graph inline; parallel graphs and public `Graph.run()` still use
workers.

| Workload | Main net | Stack net | Stack/mise net | Paired result vs main |
| --- | ---: | ---: | ---: | --- |
| `ready-one` | 47.657 ms | 46.824 ms | 3.192× | Inconclusive |
| `ready-chain-16` | 74.189 ms | 61.181 ms | 2.185× | Improvement |
| `ready-independent-16-j1` | 74.191 ms | 63.212 ms | 2.186× | Improvement |
| `ready-independent-16-j4` | 66.234 ms | 67.279 ms | 3.326× | Inconclusive |
| `ready-diamond` | 64.155 ms | 61.876 ms | 3.600× | Inconclusive |
| `ready-installed` | 55.125 ms | 51.727 ms | 2.984× | Improvement |
| `installed-cache-hit` | 38.309 ms | 35.613 ms | 1.571× | Improvement |
| `local-fixture-install-tiny` | 94.143 ms | 94.798 ms | 2.581× | Inconclusive |
| `local-fixture-install-1mib` | 118.259 ms | 117.848 ms | 2.158× | Inconclusive |

All nine rows missed 1.25×. The host gate was valid, all 79 controls passed,
and 1,584 observations were retained. This VM run does not qualify a native
host.

## P3 round 3: one-pass tool archive extraction

The [nine-row comparison](p3-round3-common-vm/) interleaves clean main
(`340c7fe`) with the clean extraction candidate (`d86dd3b`). Assets
still pass size and SHA-256 verification before extraction, and the
installation is published only after all members pass validation.

The 1 MiB install improved from 108.060 to 103.637 ms net of paired
Python startup (paired raw ratio 0.971; 95% CI 0.958–0.984). The cache-hit
row also measured an improvement, but it does not execute the changed
extraction path. The other seven results were inconclusive. All nine
missed 1.25×. The host gate was valid, all 79 controls passed, and 1,584
observations were retained. This VM run does not qualify a native host.

## P3 round 4: parallel readiness and tools CLI imports

The [120-block readiness repeat](p3-round4-parallel-vm/) compares main
(`b99cf05`) with a candidate that starts plain threads only for parallel
readiness. The parallel rows improved; the one-check row bypasses the new
scheduler and did not reproduce the earlier regression (paired raw ratio
1.000; 95% CI 0.994–1.005).

The [120-block install repeat](p3-round4-install-vm/) pairs the scheduler
with and without the deferred signal and error-timestamp imports. Warm
install improved from 37.690 to 36.325 ms net; both cold rows improved in
this repeat but were inconclusive in the full comparison.

The [60-block nine-row comparison](p3-round4-common-vm/) interleaves clean
main (`b99cf05`) and the clean two-change stack (`2581e48`). The four-job
independent graph improved from 59.261 to 51.049 ms net, diamond from
57.106 to 49.540 ms, and warm install from 34.246 to 33.541 ms. The other
six rows were inconclusive and all nine missed 1.25×. The host gate was
valid, all 79 controls passed, and 3,024 observations were retained. This
VM run does not qualify a native host.

## P3 round 5: readiness startup

The [120-block nine-row comparison](p3-round5-common-vm/) interleaves clean
main through #71 (`ce510d2`) with a local candidate (`9e09bf8`) that constructs
only the top-level subparser named by the first token, retaining argparse and
the full parser for root help and unknown commands. Main is the accepted
runtime; the candidate was not accepted or pushed. All nine paired comparisons
were inconclusive. On `ready-one` it measured 43.204 → 42.972 ms net (paired
raw ratio 0.995, 95% CI 0.987–1.002); on `ready-installed`, 47.255 → 47.671 ms
net (ratio 1.002, 95% CI 0.999–1.014). All nine main rows missed 1.25×. The
host gate was valid, all 79 controls passed, and 5,904 observations were
retained. Only loopback was present in the guarded namespace; the host
canary was unreachable. This is VM evidence, not native qualification.

Separate diagnostic runs used the same CPython release and generated project
fixtures under a network namespace. These instrumented phase medians (seven
fresh invocations per row) are not shootout scores. Import times include
module-level initialization and nested imports; the installed environment
phase includes the tool import, lock load and cache lookup.

| Phase (ms) | `ready-one` | `ready-installed` |
| --- | ---: | ---: |
| CLI module import | 17.330 | 16.953 |
| Parser construction | 5.246 | 5.160 |
| Argument parsing | 0.204 | 0.202 |
| Project import | 11.342 | 11.204 |
| Project TOML load and validation | 1.045 | 1.039 |
| Environment and tool resolution | 0.092 | 4.453 |
| Tool module import | — | 3.952 |
| Tool lock load | — | 0.098 |
| Validated cache lookup | — | 0.276 |
| Child execution and supervision | 1.245 | 1.177 |

The `-X importtime` traces showed roughly 7.7–7.9 ms cumulative for argparse,
5.3 ms for targets, 4.2 ms for subprocess, and 2.9 ms for DAG import. The
DAG module's dataclass initialization still resolved the lazily imported
`Literal` annotation in a separate exploratory variant, so that variant did
not avoid the typing import and did not advance to a paired run.
