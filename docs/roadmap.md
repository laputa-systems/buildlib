# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

**R5: the 50-row expanded registry and replayable VM reference are frozen.**
R0–R4 benchmark coverage is implemented in the stack through
[PR #56](https://github.com/laputa-systems/buildlib/pull/56)
(`5381e9a2f1a1e3620f83514ed34e1db78b378cca`); the R5 evidence lives in
[the result index](../benchmarks/results/README.md). It identifies every
source and harness via the bundles' recorded commits and digests. The original
nine rows have a new 30-block comparison against `c70c224`; all nine candidates
still miss 1.25x. The 41 expanded rows are guarded three-block VM pilots, not
performance passes, and preserve their separate baseline/candidate and matched
mise lanes.

**P3:** the [cached archive-import comparison](../benchmarks/results/README.md#p3-archive-imports-on-cached-tool-paths)
improved installed readiness and warm cache hits against the frozen R5 runtime.
The [single-check path](../benchmarks/results/README.md#p3-single-check-readiness)
then reduced net `ready-one` from 52.919 to 42.905 ms.
[Deferring hashing imports](../benchmarks/results/README.md#p3-hashing-imports-on-cached-tool-paths)
reduced net installed readiness from 67.288 to 55.775 ms and the cache hit
from 54.445 to 45.220 ms. The [URL-import follow-up](../benchmarks/results/README.md#p3-url-imports-on-cached-tool-paths)
reduced the two selected rows to 50.857 and 38.462 ms net, respectively.
The [full stack comparison against frozen R5](../benchmarks/results/README.md#p3-stack-against-frozen-r5)
showed improvements on single readiness, installed readiness, and the warm
cache hit; all nine original rows still missed 1.25×.
The [bare-cache follow-up](../benchmarks/results/README.md#p3-atomic-write-and-diagnostic-imports-on-bare-cache-hits)
improved only the cache hit, to 1.622× mise net of startup in that selected run.

The merged P3 stack through [PR #71](https://github.com/laputa-systems/buildlib/pull/71)
is on main at `ce510d2`. [Round 2](../benchmarks/results/README.md#p3-round-2-deferred-source-lock-imports-and-serial-readiness)
reduced parser construction, deferred source-lock imports on cached paths, and
ran serial graphs inline (#66–#68). [Round 3](../benchmarks/results/README.md#p3-round-3-one-pass-tool-archive-extraction)
made verified extraction one pass (#69); the 1 MiB install improved from
108.060 to 103.637 ms net in the full matrix. [Round 4](../benchmarks/results/README.md#p3-round-4-parallel-readiness-and-tools-cli-imports)
removed executor startup from parallel readiness and deferred readiness-only
CLI imports on tools commands (#70–#71). Its full comparison improved the
four-job independent graph (59.261 → 51.049 ms), diamond (57.106 → 49.540 ms),
and the warm cache hit (34.246 → 33.541 ms); the 120-block repeat did not
reproduce the earlier single-check regression.

The [120-block Round 5 comparison](../benchmarks/results/p3-round5-common-vm/)
gives the latest matched VM results for merged main. Ratios are medians of
paired buildlib times net of Python startup divided by mise wall times.

| Workload | Main net (ms) | Main / mise net |
| --- | ---: | ---: |
| `ready-one` | 43.204 | 3.223× |
| `ready-chain-16` | 58.327 | 2.239× |
| `ready-independent-16-j1` | 59.286 | 2.162× |
| `ready-independent-16-j4` | 51.953 | 2.856× |
| `ready-diamond` | 49.547 | 3.102× |
| `ready-installed` | 47.255 | 3.009× |
| `installed-cache-hit` | 33.534 | 1.642× |
| `local-fixture-install-tiny` | 89.265 | 2.600× |
| `local-fixture-install-1mib` | 105.622 | 2.157× |

All nine still miss 1.25×. The [Round 5 profile](../benchmarks/results/README.md#p3-round-5-readiness-startup)
found about 17 ms in CLI module loading, 11 ms importing the project module,
and 5 ms constructing the parser on both readiness rows. Project parsing
took about 1 ms, and child supervision about 1.2 ms. Installed readiness
added about 4 ms importing the tool module; lock loading and the cache check
together took under 0.4 ms. Child execution and parsing alone cannot explain
the readiness gap; fresh imports and module initialization are larger costs.
Cold installs also incur verified download and archive decompression and
extraction. Restricting CLI subparser construction further improved none of
the nine rows conclusively, and deferring the DAG typing import did not
remove it from startup. No Round 5 runtime change qualified; the measured
startup opportunities tested on this VM are exhausted.

**Next:** track native qualification under P4. All 50 rows are explicitly
unavailable for native Linux x86-64 musl, Linux arm64 musl, and macOS arm64
in this collection. The VM measurements do not substitute for them. The
normal CI smoke runs offline correctness controls without comparing elapsed
time.

The [P2 baseline and attribution](../benchmarks/README.md#p2-baseline-linux-x86-64)
records 30 measured blocks plus three warmups on an Ubuntu x86-64 VM
using CPython 3.15.1/mise musl binaries with a separately supplied musl loader.
All nine common rows miss 1.25x (median paired ratios 3.02x–8.77x); `ready-one`
is 112.24 ms versus 12.88 ms. Bare Python startup was 12.04 ms median.
These are historical VM observations, not native Alpine qualification.
The original [P2 raw bundle](../benchmarks/results/p2-vm/) is now retained
and replays its raw-scored summary; it predates R0 sample admission.

The first P3 import experiment predates R0. On the same VM, deferring project
and tool imports reduced the single-check median from 113.66 to 67.36 ms
(mise: 13.14 ms); installed-tool readiness showed no clear change. The
nine-row comparison does not qualify the expanded campaign.

The second import experiment deferred HTTP/TLS imports. Installed readiness
fell from 120.06 to 91.04 ms and the install cache hit from 96.95 to 71.42 ms.
A separate guarded 30-block diagnostic found 12.26 ms median bare Python
startup versus 11.09 ms for mise's single check, leaving 1.55 ms of median
paired headroom against the unadjusted 1.25x budget. That VM diagnostic is
not a bound on native performance.

A guarded nine-row VM comparison before R0's sample-admission work missed
1.25x even after normalization. Median paired candidate ratios ranged from
2.39x to 5.05x; the 1 MiB local install was 145.40 ms raw, 126.40 ms net, and
52.20 ms for mise. These are reported observations from the old matrix,
not R0/R5 evidence or native qualification.

R0–R5 make the benchmark requirements of BLIB-6, BLIB-7, BLIB-8, and BLIB-9
**immediate campaign work**. Their [backlog records](../TODO.md) remain open until
their evidence exists; planning is not completion. Other backlog work stays
deferred. Update this status with accepted source/harness/evidence identities,
next slice, and unavailable proof as work lands.

## Charter and decisions

- **Owner:** remain standard-library-only Python; expand the offline suite with
  demanding, self-contained tasks. Fixtures must be generated here: no checkout,
  private configuration, live service, or source archive from another project is
  needed to reproduce them.
- **Prescribed:** retain the 1.25x mise target only for equivalent operations.
  Buildlib-specific workflows compare baseline/candidate; their completion is not
  a mise win. Keep all existing error, integrity, containment, and cleanup behavior.
- **Owner decision (Joshua, 2026-12-03):** exclude paired bare Python startup
  from the matched buildlib/mise score, while retaining raw latency and ratios.
  R0 owns this scoring change. Do not adjust mise's measured time.
- **Prescribed:** build realistic metadata, file layouts, sharing, and state
  transitions with bounded payloads. Do not add compilers, a generic incremental
  build engine, a dependency registry, production test switches, or sleeps to make
  a workload look complex. Consumer-style selection/staging stays in a thin fixed
  benchmark driver around existing public APIs.
- **Prescribed:** land correctness/measurement R0–R4 and collect R5 before resuming
  broad P3 optimization. An in-flight import experiment may finish, but its old
  nine-row result cannot qualify the expanded campaign. Repair a broken harness
  or a correctness failure in its own commit; do not trade it for better timing.
- **Delegated:** module splits and fixture helper organization are the executor's
  choice within `benchmarks/` and `tests/`. Preserve the named workloads, operations,
  scales, state matrix, and output oracles below. A fixture change gets a new
  identity and an unchanged-source rerun; it cannot silently bless a candidate.
- Repository-local edits and offline runs fit this campaign. Release publishing,
  dependency/pin adoption elsewhere, system policy changes, and fetching during
  measured work are outside it. Keep scratch in `.work/`; set
  `TMPDIR="$PWD/.work/tmp"`. Full stress runs require an explicit manual request.
- One integrator owns shared harness files. Disjoint workload modules may be
  implemented in parallel after R0, in `.work/wt/<lane>`, but timed runs are serial.
  After each slice, review its evidence and update Status before selecting work.
  Use Conventional Commits with a benchmark scope and slice ID in the body.
- On a failed slice, retain the cause and evidence; make at most two targeted
  repair attempts per root cause before parking it with a retry condition. Continue
  independent work. Do not retry noisy timing until it happens to pass.

## Goal and boundary

Make buildlib's common operations at least **80% as fast as mise**, while retaining
Python and its current public behavior. For the same workload:

```text
buildlib net time = raw buildlib elapsed time - paired bare Python startup
normalized ratio = buildlib net time / raw mise elapsed time
target: normalized ratio <= 1.25 (at least 80% relative speed)
```

This is a per-workload target, with raw and net milliseconds and raw ratios
reported alongside it.
Do not reinterpret it as buildlib taking 80% of mise's time. An aggregate cannot
hide a missed common-operation target. A result whose uncertainty straddles the
threshold is inconclusive. The adjustment does not change the latency a user
experiences.

Measure fresh CLI processes, configuration and environment resolution, installed
tool handling, dependency execution, and verified local artifact installation.
Remove public-network variability with small deterministic fixtures and an OS
network guard. Preserve real validation, hashing, extraction, and publication.

Do not expand buildlib's feature surface to resemble mise, change its lock schema,
add runtime dependencies or native accelerators, or introduce a resident service
to hide Python startup. In-process measurements are attribution only. Existing
build systems and native publication checks remain authoritative.

## Sequence

| Step | Work | Acceptance |
| --- | --- | --- |
| P1/P2 | Reuse the in-flight shootout and its initial baseline | Retain all nine rows and their recorded limitations; import the accepted harness without discarding this expansion |
| R0 · M | Harden sample admission, comparison, and replay; owns `benchmarks/shootout.py`, `workloads.py`, `guard.py`, `local_transport.py`, `tests/test_shootout.py`, and Make targets; requires P1 | Harness tests reject successful-but-wrong samples, missing contenders, and leftovers; one paired `ready-one`/install smoke proves the path; see R0 |
| R1 · M | Deliver the `prepare-repeat` pilot and reusable local fixture mapping; owns preparation workload module/tests; requires R0 | One complete cold/warm/partial/changed-pin journey with exact outputs and request counts, then a three-block exploratory comparison |
| R2 · M | Add `lock-scale`, `fetch-state`, and `install-layouts`; owns input/install workload modules/tests; requires R1 | All specified states and corruption/fallback controls pass; selected Change runs emit validated baseline/candidate observations |
| R3 · M | Add `ready-layered`, `ready-closure`, and `native-evidence`; owns readiness workload module/tests; requires R0 | Exact closures, states, native evidence, jobs, environment selection, and failure propagation are verified; matched and buildlib-only rows stay separate |
| R4a · M | Add `release-tree` and `release-assembly`; owns release workload module/tests; requires R0 | Exact archive inventories, determinism, manifests, and 20-asset checksum coverage; paired Change run |
| R4b · M | Add `binary-tree`; owns binary workload module/tests; requires R0 | Exact discovered files, inspection fields, normalized byte ranges, and digests; paired Change run |
| R5 · M | Freeze and retain the expanded baseline and operating path; owns registry, README, result bundle/re-summary, CI smoke; requires R1–R4 | Every required row represented; 30-block native comparisons where available; raw bundle replays its summary; unavailable rows explicit; `make test` and `make lint` |
| P3 | Optimize measured costs in small steps | Paired before/after evidence, unchanged correctness, and required tests/lint for each accepted change |
| P4 | Qualify the candidate and add a durable operating path | Repeatable native results, correctness smoke in normal CI, controlled performance comparison, consumer checks before release |

R2, R3, R4a, and R4b can use disjoint workload modules after their prerequisites;
their shared driver/registry integrations remain serial. A slice's local proof is
the selected harness tests plus the selected controls/Change command below, not
the entire performance matrix. Run the full correctness/lint suites after R0, R5,
accepted production optimizations, and closeout. Do not run Full to test selection.

### R0: qualify each observation and exercise both revisions

The inherited `measure()` admits timed runs using exit status alone, while the
detailed validators run on separate controls. Close this gap before adding rows:

1. Give every row an explicit setup/reset, command, untimed postcondition validator,
   and expected completed work. Validate **every warmup and measured sample** after
   stopping its timer, before resetting its state. Parse readiness JSON for the
   exact unique selected check set and states; inspect every install payload,
   returned path, mode, and link target against independent expected data. Validate
   workflow outputs and reuse identities per sample. Save validation outcomes with
   the sample. Wrong output, timeout, missing work, or failed cleanup makes the row
   incomplete and the run nonzero; retain the failure, never replace it with a rerun.
2. Keep production validation inside timing. Oracle construction/inspection and
   marker-heavy ordering probes stay outside timing. Run execution-once/order/cwd/
   environment/resource controls on **each contender's exact workload definition**.
   New workflows emit a small completed-work receipt as part of their actual timed
   work; keep it identical between baseline/candidate. Detailed I/O/syscall/API
   counters belong to separate attribution runs, not hidden timed monkeypatches.
3. Add `--baseline-source` alongside existing `--source` (candidate). Interleave
   baseline/candidate/mise within each fixed-seed randomized block; omit mise only
   on explicitly buildlib-only rows. Natural direct-argv remains a separate lane.
   For matched rows, interleave bare `python -c pass` with the same interpreter
   and startup flags in every block. Subtract it from each buildlib observation
   in that block before computing the ratio and interval. Record raw ratios too.
   Record each revision, dirty digest, actual imported `buildlib` path, interpreter,
   command, fixture/state identity, and lane order. Refuse accidental same-tree,
   wrong-import, or missing-lane comparisons; allow an explicitly labelled A/A
   self-check. Use one harness revision and interpreter for all lanes.
4. Start each lane in its own session and track the controlled fixture descendants,
   using fixture-registered PIDs/session IDs when a fixture detaches. Keep the 60-second
   sample deadline, bound captured output at 8 MiB, and allow five seconds for
   teardown. Kill/reap owned processes on timeout, signal, and oracle failure;
   verify cleanup before another sample. Add a stuck-grandchild control. If owned
   descendant cleanup cannot be established, stop the run as incomplete. This is
   fixture containment, not a portable supervisor for arbitrary detached programs.
5. Retain the pinned competitor and effective OS network guard. Replace the hard
   dependency on a personal `perf-gate-ready` installation with a small repository-
   local pre/post host check or a documented optional adapter. The standard path
   must be self-contained. Record its method, thresholds, contention/CPU allocation,
   and `valid`, `busy`, or `unavailable` result. Missing telemetry needed by that
   method permits exploratory observations only; it cannot qualify timing.
   Preserve busy-host samples as diagnostic/inconclusive. Never mistake candidate-
   caused OOM/oversubscription for external noise.
6. Add deterministic harness tests with exit-zero wrong JSON, duplicate/missing
   checks, damaged installed bytes, wrong source imports, missing lanes, invalid
   selection, and forged success after timeout. Prove these cannot produce a
   qualifying result. Exercise A/A metadata and paired-statistic wiring without
   asserting a noisy timing threshold in ordinary CI.

Extend `make shootout`; do not create another benchmark framework. The interface
below is **work to implement**, not a claim that these flags already exist:

```sh
make shootout-list
make shootout-check PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="<tool/host arguments> --workloads prepare-repeat"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="<tool/host arguments> --baseline-source .work/reference --source . --workloads prepare-repeat --controls-only"
make shootout PYTHON=/path/to/python3.15 SHOOTOUT_ARGS="<tool/host arguments> --baseline-source .work/reference --source . --workloads prepare-repeat --tier change"
```

`<tool/host arguments>` expands to the existing pinned `--mise`,
`--python-provenance`, and `--host-details` arguments on matched rows; buildlib-only
selections do not require mise or a probe compiler unless they use a native probe.
Document complete examples without placeholders when the interface lands. Registry
entries name area, lane, scale, state, requirements, work counts, estimated/observed
cost, command, and output path. Support names/areas, explicit skips with reasons,
and a side-effect-free `--dry-run`. Unknown or empty selections fail. Preflight only
selected requirements (including free space), and fail before fixture generation
when one is missing. Keep the original nine rows as the default selection until a
caller explicitly selects the expanded suite.

| Tier | Proof and sampling | Run policy |
| --- | --- | --- |
| Edit | Harness/fixture/oracle tests; no timing claim | Seconds target, CI |
| Change | Selected standard-scale controls, three warmup blocks and three measured blocks | Minutes estimated; exploratory only |
| Scenario | Selected standard-scale rows, three warmups and 30 measured blocks | Controlled runner; tens of minutes estimated; record actual cost |
| Full | Explicit larger-scale/density sweeps after Scenario works | Manual request only; never default or ordinary CI |

Use `python -m pytest -q tests/test_shootout.py` plus each workload module's tests
for Edit. R0's end-to-end pilot uses `ready-one` and the tiny install with the new
contender/validation path. Subsequent slices use their named selections and the
controls/Change commands above. Fixture/runtime/competitor acquisition, state reset,
oracle inspection, and attribution instrumentation stay outside timing. The
workload's local transport, streaming validation, extraction, and publication stay
inside timing.

### R1–R4: required self-contained workloads

All counts below are fixture specifications, not copied application source.
Generate data with a recorded seed, schema, generator revision, and SHA-256; freeze
the actual manifest before running. Use deterministic mixed text and binary-like
content, never all-zero padding. Exact input bytes, entropy, compression settings,
worker count, output format, and state restoration match across contenders. Provide
a reduced Edit fixture with the same topology/failure classes, but do not substitute
it for a standard-scale Scenario result. Each named state is a separate result row.

#### `prepare-repeat`: complete preparation revisited by later commands

- Generate a 38-record source lock: 12 shared inputs, eight for each of the three
  supported target triples, and two shared records excluded by role. Select exactly
  20 inputs for one target. Include unique identities with repeated URL basenames;
  store downloads by digest plus basename. Each shared input is 256 KiB, each
  target input 128 KiB, and each excluded record 32 KiB: 6.0625 MiB total, with
  4 MiB selected per target. Keep these sizes exact across all repetitions.
- Generate five existing registered tool entries with three target assets each;
  use `rg`, `fd`, `cmake`, `node`, and `llvm`. Include flat executable rename and
  single-root `bin/share/libexec` layouts with safe internal links. Use the
  `install-layouts` payload specification (128 files/512 KiB per asset, eight
  links); fixtures are inert except native probes. R1 implements the reusable
  five-tool fixture; R2 adds its standalone states and two-asset case.
- In one fresh-process driver, load/filter sources, call real `locks.fetch_input`
  for all 20, load the tools lock, call real `tools.install` then `tools.cached`
  for all five, and write a canonical ready receipt. Execute exactly four total
  passes, reloading the locks each time and writing distinct numbered receipts.
  Also measure a session of four fresh invocations, timing the whole session as
  its own row. These two startup shapes
  are separate; an in-process loop cannot replace the session.
- Required initial states: all caches empty; fully prepared; valid source cache
  with tools absent; six selected sources and two tools missing; one selected input
  pin changed with its old digest still present; one tool pin changed. For the
  target-switch control, prepare only target A, with distinct digests for every
  target-specific source/tool asset. Switching to target B fetches eight new
  inputs and five tool assets, reuses all 12 shared sources, and selects none of
  A's target assets. This validates selection, not foreign-architecture execution.
- After every sample, require four complete receipts with exact target, 20 input
  identities, five installed tool identities, and expected paths/hashes/modes.
  The warm path has zero transport; a changed source/tool requests only that
  identity, and the remaining three passes reuse it. Untouched cache objects keep
  bytes and publication identity. Controls record exact request/extraction/verify
  counts; successful samples cannot omit a pass or cache verification.
- This is baseline/candidate work. Keep the driver fixed and report its full time;
  separately profile time in lock load, verification, installation, and receipt
  emission. Do not claim a mise match for this composed contract.

#### `lock-scale`: large catalogs and a small selected closure

- Generate 32-, 512-, and 2,048-entry source locks, distributed across shared and
  three target scopes and five roles. Include versions, valid HTTPS mirror lists,
  sizes/digests, license/purpose, and preserved extension fields with a small nested
  object. `load_sources` accepts arbitrary extension data: do not invent validation
  for fields it does not constrain.
- Time a fresh process loading the whole lock, selecting a target/role subset,
  performing 64 predetermined `SourcesLock.get` lookups spread through the catalog,
  and consuming every returned field into a deterministic receipt. Retain the
  whole-document cost even when few entries are selected. No network/file fetch.
- Independently check every record, lookup result, and selected name. Controls put
  a duplicate name, malformed digest, Boolean size, or missing required field near
  the end, including an unselected entry: full-lock validation still must reject it.
  Record entries and bytes; use the size sweep to expose growth, with in-process
  loading only as separate attribution. This is baseline/candidate work.

#### `fetch-state`: source verification, repair, and mirror fallback

- Generate 24 distinct pinned objects: 16 × 32 KiB, four × 256 KiB, and four ×
  1 MiB (5.5 MiB total). Use two declared HTTPS URLs per input, mapped by the
  benchmark transport to local files/errors. Preserve the real streaming hash,
  size checks, `verify_file`, atomic staging, and `fetch_input` mirror order.
- Time all 24 in a fixed order, with separate states: empty destinations; all valid;
  six missing; two same-size corrupt objects with restored mtimes plus two truncated
  objects; one changed pin at the same logical destination; first mirror unavailable
  and second valid for four designated objects. Reset **before every sample**.
- Require all final identities, exact selected objects, and no change to valid
  untouched destinations. Warm means zero transport plus content verification,
  not existence checks. Corrupt entries are repaired from valid fixtures; both
  mirrors wrong, oversized data, symlink destination, and injected interruption are
  failure controls. They must not publish a new success or a partial usable object.
  A pre-existing invalid destination need not disappear: preserve the API's actual
  failure contract and distinguish it from newly published bad data.
- Snapshot request order/bytes, verified bytes, and temporary-file cleanup in
  diagnostics. Keep failure/recovery results separate from successful throughput.
  This is baseline/candidate work; it is not public-network performance.

#### `install-layouts`: multiple tools and their real cache contracts

- Reuse the five-tool fixture. Each selected asset has 128 regular payload files
  totaling 512 KiB, nested resource directories, required executable probes, and
  eight safe relative symlinks where supported. Exercise flat rename, one top-level
  directory, and `bin` with `share/libexec`; include paths with spaces and Unicode.
  Add the existing `kache`/`kache-engine` two-asset case as a separate buildlib-only
  row, with matching release tags and exact combined cache identity. Each archive
  supplies its required executable; the combined output must contain exactly
  `kache` and `kache-engine`. Do not require arbitrary resource files from those
  two archives to survive the existing special-purpose merge.
- Required rows: empty installations; all installed; three installed/two absent;
  one changed digest; and readiness using all five installed tools. Use the same
  requested tools, archive bytes, layouts, and selected executable on a mise row;
  its native backend must actually perform equivalent work. Otherwise record that
  row as non-equivalent and retain baseline/candidate evidence.
- Verify complete payload inventories after each sample, including safe links,
  modes, rename behavior, and unchanged warm publication identity. For controls,
  remove a required executable, remove its executable bit, or redirect its symlink
  outside the cache and call **`tools.cached`/readiness**: these must fail. Keep
  traversal/unsafe-archive controls and failed second-asset publication controls.
- Do not change production semantics to match the oracle: `tools.install`'s
  existing-directory fast path is not a full payload hash check, and `tools.cached`
  checks required executables and containment, not every byte. The oracle checks
  the known fixture outside timing; source-cache rehashing belongs to `fetch-state`.

#### `ready-layered`, `ready-closure`, and `native-evidence`

- `ready-layered`: define 48 checks as eight shared roots, 24 middle checks (three
  per root), eight joins (one per group of three), and eight leaves (each depending
  on two adjacent joins, wrapping around). Run jobs 1 and 4 with identical native
  child bytes and matched shell argv. Use the same entire graph on both contenders.
  Record exact selected nodes, execution-once and prerequisite-order controls,
  maximum concurrency, and per-row readiness JSON. Do not assert exact completion
  order for independent nodes or subtract summed child durations from wall time.
- `ready-closure`: embed that graph in 256 valid configured checks and select its
  leaves via one profile. The remaining 208 checks are unrelated and must never
  execute; include other profiles and project environment overrides. A decoy
  executable earlier on the inherited PATH proves the locked program is selected.
  Assert cwd and environment precedence. This is buildlib-only configuration/
  selection evidence; do not compare it with mise reading a pruned 48-check file.
- Failure controls: fail one shared root, derive the exact blocked closure from
  the fixture graph, and prove independent branches complete. Include cycle,
  missing dependency, duplicate task name at the Graph API, and resource-exclusion
  controls. Resource locking is not a common mise score. After one check changes
  state, a second invocation must observe it; readiness is not a persistent cache.
- `native-evidence`: eight native-evidence checks, eight quiet checks, and one
  final dependent check, jobs 1 and 4. Emit independently constructed valid JSON
  at roughly 1 KiB and 48 KiB per native check, with up to 64 unique subchecks and
  exact operation/target/evidence fields. Stay below the 65,536-byte output limit.
  Require every expected evidence record and overall readiness. Empty, malformed,
  wrong-operation, failed, skipped-only, and over-limit output are failure controls;
  include a descendant holding stdout open and retain deadline/cleanup tests.
  This is buildlib-only because the evidence contract differs from mise's.

#### `release-tree` and `release-assembly`: complete artifact production

- `release-tree` has four rows: 2,048 versus 32 regular files crossed with a neutral
  `bin/lib/share` versus nested application-bundle layout, each with exactly
  16 MiB regular payload bytes and 128 directories. Keep the same entropy proportions;
  include executable/nonexecutable files, 64 internal relative symlinks, paths with
  spaces/Unicode, and at least 16 paths longer than 100 bytes. No native SDK is needed.
- A fresh driver inventories/hashes with production hashing APIs, calls
  `release.create_archive` at fixed epoch/prefix and its unchanged xz preset, builds
  and writes the manifest, then writes **and verifies** `SHA256SUMS`. Time the whole
  command. Separate phase timings are attribution, not substitute headline rows.
- Independently inspect every archive member, bytes/digests, type, link target,
  normalized uid/gid/names/time, and 0755/0644/0777 mode rules. Repack from a renamed
  root with perturbed source mtimes and creation order; require identical archive
  bytes under the same runtime/compression settings. Extract into a path containing
  spaces and verify the full inventory. Changed content, executable classification,
  or symlink target must produce the expected changed inventory, never a stale hit.
- `release-assembly` uses three generic products across three supported target
  triples plus one fixture product: **ten archive/manifest pairs**, each archive
  with 32 files totaling 256 KiB and embedded provenance. All share one source
  revision and source-lock digest. Time exact-set validation, embedded/external
  identity checks, copy/reverification into fresh staging, and checksum write/verify.
  Assembly policy is the fixed driver; it is not a new buildlib release-manager API.
- Require exactly 20 assets plus `SHA256SUMS`, sorted coverage with every asset once,
  matching target/product/version/revision/lock identities, and verified copied
  bytes. Controls: missing member, duplicate basename across input directories,
  unexpected extra asset/target, mismatched embedded revision, swapped archive,
  corrupted copy, and existing destination. Fail without a completed receipt;
  do not invent an atomic whole-directory release guarantee for buildlib helpers.
  Both release workloads are baseline/candidate only; archive size is reported
  alongside time and memory, never improved by changing compression or omitting data.

#### `binary-tree`: discovery, inspection, and normalization at distribution scale

- Extend the byte-built fixture patterns in `tests/binaries.py`. Generate a 1,024-
  regular-file tree with 128 valid ELF and 128 valid Mach-O images, 768 non-binaries,
  and 32 symlinks. Each image is 48 KiB and each nonbinary 4 KiB (15 MiB total),
  with valid format offsets and deterministic nonzero content. Vary header, linkage,
  interpreter/rpath, hardening, build-id, UUID/signature metadata cases. Use a
  64-file reduced fixture for Edit and the full tree for standard Scenario.
- Time fresh-process discovery via `find_elfs`/`find_machos`, `inspect` on every
  discovered image, and digesting every `normalized_bytes` result. Consume all
  results in a receipt. Do not execute generated images or require cross-toolchains.
- The generator separately declares exact discoveries, fields, and byte ranges
  allowed to normalize. Require unchanged bytes outside those ranges, expected
  normalized digests, and an unchanged source tree. Never use candidate inspection
  to generate its own expected answer. Put truncated header, bad-offset, and
  malformed load-command cases in rejection controls, not successful scan counts.
- Pure parsing runs on every supported host. Actual `codesign` validation is a
  separate macOS-only integration result; absence is visible and cannot be replaced
  by a mocked signature claim. This is baseline/candidate evidence for BLIB-8.

### R5: evidence retention, interpretation, and resuming optimization

Freeze a machine-readable registry of every original and expanded row, with lane,
scale/state, required/unsupported status, and reasons for exclusions. A selection
may qualify only itself; it cannot mark unrun rows or the campaign complete. Keep
failures and recovery controls visible. Three target labels on one host do not
qualify three hardware platforms.

Retain a compact, checksum-identified result bundle containing fixture/generator
identities, state manifests, commands/provenance for each contender, controls, all
ordered samples and validation results, host validity, and summary. Commit the
small text evidence under `benchmarks/results/<run-id>/` (omit generated trees and
binaries), or use an already-authorized durable artifact location with a checksum
and documented retention. A local `.work/` pathname alone is insufficient. Add
`--summarize <bundle>` that recomputes intervals and outcomes from raw observations
without launching tools or running workloads; its output must reproduce the saved
summary. Recover the P2 bundle if available, otherwise keep it labelled reported
and rerun the unchanged source; never manufacture its missing raw observations.

Keep P2's 30-block, three-warmup, paired-bootstrap method and per-row 1.25x target
for matched mise work. Report candidate/baseline and candidate/mise separately;
baseline/candidate-only rows have no invented mise ratio. For these new rows, first
establish the baseline and report improvement, regression, or inconclusive from
the paired interval and absolute delta. There is no approved extra percentage
budget: a completed run alone is not a performance pass. Preserve exit-code
semantics: invalid/incomplete work exits nonzero; a valid timing target miss is
reported as missed, not turned into a correctness-CI failure. Do not use a geometric
mean, a faster large-file row, or an altered fixture to conceal a startup miss or
an unexplained measured regression in another required row.

Wall time is primary. Record completed files/bytes, archive/output/cache sizes,
and verification/reuse work. Profile CPU, Python allocations, process/filesystem
counts, and I/O separately to explain changes. Memory reports name their scope:
process peak is not simultaneous process-tree peak; never sum child peaks. If only
sampled tree RSS is available, label it an estimate, including shared-page and
short-peak limits. Missing resource telemetry is explicit. Avoid privileged cache
dropping or host reconfiguration; distinguish fresh process, source cache, tool
install state, output state, and uncontrolled OS page cache in every result.

After R5, resume P3 using this matrix. Keep import/startup optimization ambitious,
but do not optimize only the nine small rows or only amortized large workloads.
BLIB-6–9 close only when their workload, correctness, comparison, and attribution
requirements are actually delivered. The native/platform proof still outstanding
is tracked under P4; it does not block independent local benchmark implementation.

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

Keep a separate startup diagnostic for attribution. The historical P2 baseline
was scored on raw wall time; R0 normalizes matched ratios as described above.
Use `-X importtime`, targeted profiling, and subprocess/filesystem counts in
separate diagnostic runs. Do not benchmark an instrumented competitor against
an uninstrumented one.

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

Use in-process microbenchmarks only to explain a measured end-to-end cost. R1–R5
make the release, verified-fetch, binary, and operating-path requirements of
BLIB-6–9 active prerequisites. Retain their baseline/candidate rows throughout
optimization; a favorable CLI shootout cannot close those requirements.

### P4: qualify and keep it runnable

Run the first controlled comparison on an available native supported host, then
qualify macOS arm64 and Linux x86-64 musl. Run Linux arm64 when its runner is
available; record an unavailable target explicitly without extending the supported
platform set. A result on one host does not establish fleet-wide parity.

Retain R5's cheap offline harness/correctness smoke in normal CI. Keep full wall-time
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

### Needs environment

The initial report does not qualify native macOS arm64, Linux x86-64 musl, or
Linux arm64. On each available native host, run the same frozen selections through
the documented controls and `--tier scenario` command with its prepared Python
3.15+ and host-matched pinned mise artifact. Record a missing host/runtime/network
guard as unavailable proof and continue local implementation; do not replace it
with an emulated or differently linked claim. Actual `codesign` checks additionally
require macOS and real locally prepared signed images; byte-built images prove
only parser/normalization behavior. Full larger-scale sweeps remain manual-only.

## References

- [Pinned mise release](https://github.com/jdx/mise/releases/tag/v2026.12.2)
- [Pinned project diagnostics](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/docs/configuration/project-diagnostics.md)
- [Pinned local-file HTTP backend](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/docs/dev-tools/backends/http.md)
- [Pinned mise settings](https://github.com/jdx/mise/blob/0fcd81954543cce79e4777fda01ad3d32872efcf/settings.toml)
