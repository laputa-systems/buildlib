# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

**Owner direction, 2026-12-17: XSH cutover is the next P0, with release automation.**
Buildlib's XSH cutover is the fleet's next shared-infrastructure priority:
qualify the XSH executor natively on Linux x86-64 and aarch64, move the remaining
Python-importing consumers, make `xsh` the default `executor`, then delete the
Python implementation once consumers reach parity. Finish the authoritative XSH
task runner and thin Make shims under the fleet's Makefile contract (semantic
parity required; GNU Make behavioral parity only where a caller depends on it).
Performance targets such as the offline mise campaign do not gate this flip;
macOS arm64 qualified on 2026-12-22. Evidence that the
Python default hurts consumers now: its musl CPython needs musl 1.2.5, so it fails
in Ubuntu-based containers (musl 1.2.4); asterinas#20 had to set
`executor: xsh`. Buildlib also owns the release and candidate-acquisition
primitives of [continuous foundational delivery](https://github.com/laputa-systems/stuff/blob/main/docs/roadmap.md#campaign-continuous-foundational-delivery-approved-2026-12-17): automatic exact-green
Linux-first releases (Kache and Buildlib first) and exact-candidate consumption
for consumers. This overrides older Status items where they conflict.

**Owner priority, 2026-12-16: Forge promotion is on the critical path.** Buildlib owns the pinned rustc/backend acquisition, packaging and publication boundary for the [fleet Forge campaign](https://github.com/laputa-systems/stuff/blob/main/fleet/catalog.toml). Coordinate with Forge, XSH and Asterinas: consume the exact reviewed candidate, prove native acquisition and actual backend selection without target fallback, preserve independent cold codegen and warm cache evidence, and retain the pinned LLVM/reference rollback route. Promote consumer pins only on existing consumer qualification; a cache hit or fork refresh is not acceptance. Keep unrelated Buildlib/XSH correctness work moving.

**Immediate next work (2026-12-14):** [Buildlib tasks and thin Make shims](#campaign-buildlib-tasks-and-thin-make-shims). Start with the smallest XSH task slice and existing Make entry points. Keep current bootstrap qualification and Python rollback intact.

- **XSH executor qualified natively on Linux and made the default (2026-12-19).**
  The pin is XSH `88bad0d5` (static, with an `xsht` pin and `bootstrap/xsh-products`,
  which acquires both and writes the provenance `make test-xsh` needs). On hosted
  `ubuntu-26.04` and `ubuntu-26.04-arm` (native, no emulation), `make test-xsh
  XSH_AREA=all` passes every area and the setup action with `executor: xsh` installs,
  selects and re-selects from cache the locked tools, in the Alpine container too.
  `88bad0d5` carries the XSH-545 fix for `xsht check` rejecting
  `const ALL = targets.TRIPLES` in `tool_cache.xsh` when two entry files reach it through
  different module paths ([repro](https://github.com/laputa-systems/buildlib/pull/120#issuecomment-7871158943));
  earlier pins back to `a9b1734f` fail that check.
  The action and `setup/run` now default to `xsh`; `executor: python` is the rollback and
  the setup workflow keeps its Linux Python rows. The tool cache key includes the executor.
  macOS arm64 followed on 2026-12-22: on an M1 Max with macOS 27.2, cold and cached
  installs of `gluon`, `rg` and `ffmpeg-runtime` and a cold install of `cpython` select
  the locked tools, a planted copy ahead of them is refused, and its jobs here use `xsh`.
  Remaining before the Python
  implementation can go (local checkouts and Stuff's dependency inventory, 2026-12-19): 75
  repositories use the setup action and take `xsh` when they move their pin from
  `v0.15.0`; 17 pin the `laputa-buildlib` wheel, and about 20 import it, vendor
  `bootstrap/buildlib-run` or run `python -m buildlib` (chromium-build, ctrs, niceforge and
  smolrunners, bun-build, cmake-build, ffmpeg-build, node-build, python-build, zig-build, img,
  manganese, obscura, pi-build, shck, sc4, tf, crabc, usr, stuff). Each needs its
  scripts ported to the XSH modules, which cover `hashing`, `locks`, `release`, `targets`,
  `elf`, `macho`, `archive` (as `safe_extract`) and `tools`. A consumer that uses the
  wheel from `uv` or `buildlib-run` rather than the action is unaffected by the default.
- **Offline mise campaign (2026-12-14, branch `perf/beat-mise`): targets not met.**
  On Linux x86-64 musl with the shipped XSH `439ecf3d`, large installs (XSH at least
  Python's throughput) and the Python-free warm offline setup pass. No warm resolution,
  single-check, cache-key or readiness-graph target passes; reconciliation passes at
  four jobs and is inconclusive at one. The launcher now gives `tools cache-key`,
  `cached` and `install` entries of their own, which took `cache-key` from 0.344 to
  0.150 of Python's time; it measured 11.8 ms against a 5 ms target. The [result tables](../benchmarks/README.md#results-on-linux-x86-64-musl-2026-12-14)
  have every row. Next: XSH [#250](https://github.com/laputa-systems/xsh/pull/250) and
  [#257](https://github.com/laputa-systems/xsh/pull/257), a pin move and a rerun; then
  the XSH owner's decision on re-verifying cached programs, which is most of the
  remaining load cost. `make campaign PYTHON=/path/to/python3.15` reproduces the run on
  another host; arm64 musl and macOS arm64 are unmeasured. These targets do not gate
  the default executor.
- **Python library ported to XSH (2026-12-14, branch `port/buildlib-xsh`):** every
  public buildlib operation has an XSH module or command, and the Python tests' behavior
  assertions run against them (`make test-xsh XSH_AREA=all`). Library tests pass on
  `e60163ca` and on the released `439ecf3d`, Linux x86-64 only; `5cafd2c0b` cannot load
  several modules. Python stays for two reasons: sibling
  repositories import it or run `python -m buildlib`, and it is the parity oracle and
  rollback. `benchmarks/` stays in Python: it measures the Python lanes, is imported by
  Python tests and replays retained evidence. See [tool setup](tools.md). Known differences
  from Python:
  - ELF 64-bit fields above the signed range read as negative integers with the same bits.
  - A JSON float with no fraction decodes as an integer, so lock `extra` values and
    manifest values read back through XSH lose the `.0`.
  - Lock URL validation does not repeat Python's NFKC host check.
  - A lock document with a duplicate key or an integer beyond 64 bits is refused; Python
    reads it.
  - Extraction validates every member before writing, stages beside the destination, and
    requires a hardlink to name an earlier member.
  - Extraction refuses what the native unpacker cannot reproduce: member names, link
    targets or destinations that are not UTF-8; a hardlink to, or a write through a symlink
    of, a file that a later member replaces; a hardlink to its own name (`tar -cf x a a`
    writes one); a tar header that is not a file's but carries data; bzip2- and
    LZMA-compressed zip members; GNU sparse tar members; and a symlink that takes more than
    40 links to resolve. Python extracts these. A path used as both a directory and
    something else is refused by both.
  - XSH's archive reader parses some unusual headers differently from `tarfile` and
    `zipfile`, and the port cannot detect it: a global PAX `path` and a GNU header's prefix
    field are ignored; a zip entry not marked as made on Unix loses its mode and symlink
    type; a zip name without the UTF-8 flag is read as UTF-8 rather than CP437; and a zip
    entry with a directory mode but no trailing slash, or with different local and central
    names, is accepted.
  - Release archives have the same tar bytes as Python's; the xz container differs.
    Member names must be UTF-8.
  - A failing graph probe reports its message without the exception type name.
  - There is no single `buildlib` command: use `install.xsh` and `buildlib.xsh`, whose
    help text is shorter than Python's.
- **Standalone XSH module archive (2026-12-11):** [the review branch](https://github.com/laputa-systems/buildlib/tree/feat/standalone-xsh-modules) at `9d6167a` stages an immutable-release candidate with `make stage-xsh-release`, without publishing. Two clean exports matched byte-for-byte. The 54,700-byte ZIP has SHA-256 `62666c4cbc2d8dad32c4571f2f03fa6e9d344a760de6d36e5699c56efe627151`; Linux Alpine x86-64 cold, corrupt, offline warm, and Python rollback controls passed through usr. Next: review the producer, use the accepted revision, verify an immutable owned release and its bytes before changing the usr lock, then qualify each required platform. The setup action's existing XSH opt-in is separate; no consumer default or public Python entry point has changed.

**XSH spike: closed at X4 (2026-12-04). Behavior: scoped parity, including
rolling callback dispatch since the XSH-216 adoption. Performance: mixed,
native macOS arm64 only. Migration: the X4 prerequisite is met. See the
[operational consumer](#operational-consumer-usr-named-locked-tools) and
[bootstrap plan](#python-free-bootstrap-acquisition-and-rollout-plan).** The XSH pin is
`e60163ca5089894c8401657dc70e9d30424f1e51`, which contains the fleet's `30a551d1` and
later fixes. The X4 evidence below was measured on `cd30aa848`, built unpatched for
aarch64-apple-darwin, which added work lists (XSH-216, used by
`check_graph.reconcile`; [adoption](#xsh-216-work-list-reconcile)),
the macOS temporary-root fix (XSH-215), and the `set.empty()` record-argument
fix (XSH-220). `toml.declared_keys` (XSH-217)
still supplies check order. `make test-xsh XSH_AREA=all` passes every scoped area. The frozen
15-row [X4 Scenario](../benchmarks/results/x4-scenario-macos/) measures
`b2a87af` on the previous pin; the
[adoption Scenario](../benchmarks/results/xsh217-scenario-macos/) measures
`7b25e53` on the new one (see
[TOML declaration order](#xsh-217-toml-declaration-order)). Both replay
exactly. The separate [work-list adoption](../benchmarks/results/xsh-worklist-macos/)
measures current reconciliation. Earlier VM bundles stay as exploratory
history. Nothing in this campaign remains to resume.

**Python-free bootstrap, producer slice (2026-12-12): published.**
The standalone module archive is reproducible: staging one commit yields identical
bytes on Linux x86-64 with Python 3.14.8 and 3.15.1 and on macOS arm64 with 3.15.1,
and the `release` workflow stages twice and requires identical output. The branch's
modules stage to a 54,694-byte `buildlib-xsh.zip` (SHA-256
`ae3d003eb54448688dbf60f475f71356e45625d4d829d45d1ee144e71d1d9e8f`); the earlier
54,700-byte candidate (`62666c4c`) predates the lint fix below, and the published
bytes will be those of the approved main commit. The `release` workflow published it
on 2026-12-12 as the immutable pre-release
`release-aaf451d01ff8573a6e2d8c468299a827bdbb4986`: `buildlib-xsh.zip`, those 54,694
bytes and that digest, plus `SHA256SUMS`. The buildlib XSH pin moved to `e60163ca`.
`make test-xsh XSH_AREA=all` passed on Alpine Linux x86-64 (musl, static-pie XSH
`e60163ca`, unpatched, built on the host by another session). Two things came out of it: the harness
hardcoded `/usr/bin/true`, which Alpine lacks (it now falls back to `/bin`); and
`xsht check` on the new pin rejected the redundant parentheses in
`tool_selection.xsh`'s `hex4`, which `test-xsh` does not lint, so they are removed and
`xsht check` over every module in `src/buildlib/xsh` now exits 0. Not done: Linux arm64
(no arm64 XSH build at the pin exists, and none was built), macOS requalification on the
new pin (deferred to the owner's laptop), usr's cold/offline/rollback controls on the new
pin and archive, the setup action default, and usr's lock. The next slice is the usr
lock move. usr's `main` accepts only `wheel` library rows; `archive` rows are on usr's
`feat/standalone-xsh-library` branch, which `main` has left far behind. usr pins the
0.13.0 wheel's modules, and five published modules differ from them, so the move changes
behavior as well as transport and needs usr's own sync checks.

**Python performance: closed by owner decision, target unmet.** The retained
120-block result measures `ce510d2`, not a fresh run of today's checkout.
All nine original rows miss 1.25x mise after the authorized Python startup
adjustment. Native qualification and the expanded rows' missing evidence remain
unavailable/deferred. See [closeout](#closed-campaign-python-performance).

No buildlib release or consumer pin was changed.

**TASK1, XSH tasks for `lint` and `clean` (2026-12-14, branch `feat/task-runner-pilot`):**
`bootstrap/buildlib-xsh tasks`, `plan` and `run` run two pilot tasks on `check_graph`'s
scheduler ([tasks](tasks.md)). `make lint` and `make clean` keep their recipes: with an empty
runtime cache the launcher first downloads XSH, which writes to stderr, and offline it fails
where `make clean` succeeds. `tests/test_tasks.py` needs `XSH_LIBRARY` and is outside
`make test-xsh`, so CI skips it. The tracked Make targets:

| Class | Targets | Called from |
| --- | --- | --- |
| Orchestration | `test`, `lint`, `coverage`, `mutants-diff`, `test-xsh`, `shootout`, `shootout-list`, `shootout-check` | `ci.yml` (`test`, `shootout-check`, `mutants-diff`), `lint.yml` (`lint`); the rest by hand |
| Real file dependencies | none: every target is `.PHONY` | |
| Deletes, downloads or release files | `clean` removes four root paths; `campaign` downloads pinned XSH and mise; `stage-xsh-release` writes release files and publishes nothing | `release.yml` (`stage-xsh-release`); `clean` and `campaign` by hand |

**TASK2b, pinned XSH task consumer entry (2026-12-14, branch `feat/task-consumer-entry`):**
[`bootstrap/buildlib-tasks`](../bootstrap/buildlib-tasks) is the vendored consumer entry;
`bootstrap/buildlib-tasks.lock` combines the `bootstrap/xsh-runtime.lock` target records
with the release ZIP's `archive` and `module` rows. It verifies the runtime and the ZIP's
byte count and SHA-256, extracts the modules with the pinned XSH runtime without Python,
verifies every module digest, publishes the module directory atomically in the shared
XSH cache, and reacquires a corrupt or partial cache. `bootstrap/buildlib-xsh` keeps its
in-repo routes and shares the acquisition code. `scripts/stage_xsh_release.xsh` puts the
combined consumer lock rows in the release notes. `tests/test_tasks.py` covers a consumer
fixture cold from a local archive, warm offline, corrupt and partial cache reacquisition,
a failing step status and an unknown task (2). Next: move Stuff's pilot to the entry and
re-run TASK2 Make parity.

## Charter

- Decide and keep going within the requested repository-local work. Record a
  decision only when a later slice depends on it. Park work that requires an
  unavailable environment or an effect outside this campaign.
- Keep the shipped Python package, public contracts, tests, and benchmark
  evidence intact. The experimental XSH implementation is an owner-authorized
  exception to the old campaign's Python-only implementation boundary; it does
  not add dependencies to the Python package.
- Establish behavior before optimizing it. Fix a broken oracle, a correctness
  regression, or an invalid measurement in its own commit. Never exchange
  validation, cleanup, or completed work for a better time.
- Use the existing harness and generated offline fixtures. No consumer checkout,
  private configuration, live service, or external source archive is needed to
  reproduce a workload. Prepare runtimes and tools outside measured intervals.
- Use `.work/` for fixtures and worktrees, and set
  `TMPDIR="$PWD/.work/tmp"` after creating that directory. One integrator owns
  shared harness/schema files; timed runs never overlap builds or other timings.
- Commit small accepted slices with Conventional Commits and the slice ID in the
  body. After each slice update Status with its source, proof, unresolved cause,
  and next slice. Do not leave another resume point elsewhere in this document.
- Diagnose before retrying. Allow at most two targeted correctness/loop repairs
  per root cause; then park the affected slice with a minimal reproducer and a
  retry condition. Continue independent work. No sampling until a target passes.
- Selected Edit, Change, and Scenario runs belong to this campaign. Full/stress
  sweeps remain manual-only. Normal CI checks correctness, not elapsed-time ratios.

## Sequence

The XSH-specific pilot targets and flags are implemented in X0. The extra
baseline-XSH flags are optional future work in X4.

| Slice | Outcome and ownership | Prerequisites | Local acceptance |
| --- | --- | --- | --- |
| TASK1 | XSH task vertical slice and Buildlib pilot | Existing XSH graph and pinned bootstrap | Read-only validated plan; ordered lint; guarded cleanup through the old targets. |
| TASK2 | Pinned consumer entry, Make parity and Stuff pilot | TASK1 | Consumer fixture runs the task CLI cold and warm offline without Python; old Make, new Make and direct runner agree for the selected targets and callsite modes. |
| TASK3 | Reuse and measured rollout | TASK2 | Two consumers justify any common factory; matched performance and rollback evidence before fleet adoption. |
| BLIB-23 | [One C build engine](#campaign-one-c-build-engine) from Laputa's `pm/make.xsh` | BLIB-19 and Laputa SH1 | Laputa and git-build build through Buildlib's module; the replaced code is deleted. |
| X0 · M | Freeze references, add XSH contender admission and raw-score replay, and deliver one real `ready-one` pilot. Owns `benchmarks/shootout.py`, `selection.py`, `workloads.py`, `evidence.py`, shared tests/Make targets, and initial `xsh/` entry/library skeleton. | Existing Python harness and prepared XSH product. | Existing harness tests; `make test-xsh XSH_AREA=pilot`; `shootout-check` and three-block Change for `ready-one`; old and new bundles replay exactly. |
| X1 · M | Config-driven readiness library and CLI, installed-tool lookup, graph/scaling parity. Owns `xsh/` readiness/config/graph modules, their native tests, and readiness differential cases. | X0. | `make test-xsh XSH_AREA=readiness`; `shootout-check` then selected Change/Scenario for `readiness,ready-layered,ready-closure`; all ten rows and required controls represented. |
| X2 · M | Verified bare-tool installation and cache hits. Owns `xsh/` tool/fetch modules, `benchmarks/xsh/` local transport, and install differential cases. | X1 semantic and scope checkpoint; freeze its shared tool/graph interface first. | `make test-xsh XSH_AREA=install`; controls and Change for the three original install rows; exact bytes/layout/state and rejection controls. |
| X3 · M | Shared graph-library callback/reconciliation implementation and independent imported consumer. Owns the required graph edits (integrator, serial), `xsh/examples/`, consumer tests, and `benchmarks/reconcile_*` fixtures/oracles. | X1 shared graph interface. | `make test-xsh XSH_AREA=reconcile`; rerun readiness parity for shared graph edits; controls and Change for proposed `reconcile-library` rows at jobs 1 and 4; initial/repeat receipts and failure/resource controls agree with Python. |
| X4 · M | One profile-guided optimization pass at most, retained comparison, and a bounded decision. Owns only the measured cause, evidence/index, and campaign status. | X1–X3 parity, or an explicit parked outcome for a blocked slice. | Full scoped XSH parity; `make test`, `make lint`; selected Scenario comparison and exact bundle replay; every required row has a verdict or a named limitation. |

X0 and X1 are serial. X2 and X3 may use separate worktrees after X1 only for
disjoint modules/tests; shared graph/tool changes and harness integration remain
with the integrator and run serially. Any new primitive needed by both is parent
work with a focused proof before the lanes resume. Each local acceptance should
take minutes, not a full performance sweep. Measure its actual cost in X0 and at
first use; split by behavior area if a local gate exceeds five minutes. Broad
tests/lint run after X0, after X2/X3 integration, and at X4.

## Campaign: Buildlib tasks and thin Make shims

Buildlib owns workflow execution above Cargo, Ninja, GN and native Make graphs.
Reuse the validated XSH graph and its resource-aware scheduler from
`src/buildlib/xsh/check_graph.xsh`. Readiness probes establish state; explicit
tasks perform work. A successful prior task is not a cache hit or permission
to skip a command. Keep the Python readiness/tool oracle and existing consumers;
do not write a parallel Python task engine.

1. **TASK1 — Freeze the public surface and ship one small vertical slice.**
   Inventory tracked first-party targets and callsites by purpose and risk:
   orchestration, actual file dependencies, and dangerous or externally
   visible work. Start in Buildlib with `lint` (two ordered commands) and
   `clean` (validate every path, including symlinks, before any deletion).
   Reuse the current pinned XSH bootstrap. Extend the existing XSH CLI with
   `tasks --json`, `plan <task> --json`, and `run <task>`. Validate the
   selected graph, typed arguments and resources before execution; plan never
   runs actions or downloads tools. Start with argv and typed XSH records,
   bounded concurrency, declared effects, and a meaningful exit status.
   No TOML task language, macro system, daemon or output cache for the pilot.
2. **TASK2 — Prove the Make façade, then dogfood Stuff.** Use Buildlib's
   working shim as a reference and migrate Stuff's `repomod-lint` and
   `lint` closure, leaving unrelated targets untouched. Compare old Make,
   new Make and direct Buildlib for default goal, public targets and
   supported overrides, argv byte boundaries, cwd and environment, stdout
   and stderr, status, filesystem effects, failures and SIGINT. Test actual
   uses of `-n`, multiple goals and `-j`; keep the old path where parity
   is not proved. Don't double-schedule prerequisites or start independent
   pools under Make's jobserver. Verify ordered steps and resource exclusion
   with synthetic failure controls. Prove rollback by restoring the old
   entry point in a clean worktree. Do not migrate deployments or releases
   in these pilots.
3. **TASK3 — Extract from two real callers; qualify before expanding.**
   If pilots repeat a pattern, extract a typed XSH graph factory (the
   “macro”), not textual substitution. Add a small declarative sugar only
   if it is demonstrably simpler than typed XSH. Try one bounded Chromium-build
   orchestration path after pilot parity, working with the Kache lane. Keep
   compiler DAGs in their tools and delegate deployment to IaC. Compare
   matched warm, Python-free/offline no-op, planning and real-workflow
   runs against existing GNU Make and optionally equivalent mise tasks.
   Report startup and end-to-end cost separately; set a tolerable budget
   from the measured baseline before rollout. Don't gate routine CI on noisy
   timing. Migrate only when overhead is acceptable and duplicate policy is
   actually removed. Coordinate fleet rollout with [Stuff's campaign](https://github.com/laputa-systems/stuff/blob/main/docs/roadmap.md#campaign-buildlib-tasks-and-thin-make-shims).

## Campaign: One C build engine

**Approved by the owner on 2026-12-22; queued, not started.** It is phase 2 of
[the north star](https://github.com/laputa-systems/stuff/blob/main/docs/north-star.md)
and starts after the Python library is deleted (BLIB-19) and Laputa reaches SH1.

Buildlib takes over Laputa's `pm/make.xsh`: typed compile, archive and link steps
with declared inputs and outputs, compiler depfiles and command stamps. This extends
Buildlib below the workflow level for C and C++ builds described as typed graphs.
It doesn't parse Makefiles, and Cargo, Ninja and GN keep their own graphs. That is
the scope of this campaign, not a permanent limit: Buildlib may later take over more
of a large upstream's graph where that shows a clear benefit.

**A Buildlib change that can alter an artifact must change its cache key** (owner,
2026-12-22). Today Laputa's `BUILD_EPOCH` does this by hand, beside the module it
protects. Once the module is a pinned dependency, recording Buildlib's revision as
provenance does not stop a stale artifact from being reused. BLIB-23 has the design.

This engine is the only build graph we grow (owner, 2026-12-22); do not add a second
abstraction. Keep declarative tasks apart from cacheable build actions. The task runner
(`check_graph.xsh`) orders commands that inherit the environment, and its declared
effects are informational, so a task result must never be cached or shared as if it were
hermetic. Only an action whose inputs, outputs, command and environment are all declared
and checked may be reused.

Scope is that one module and two consumers, Laputa and git-build. Laputa keeps its
package graph, fingerprints, execution and Kbuild code. BLIB-23 has the steps and
acceptance. Stop there if git-build does not get simpler.

## Campaign: XSH buildlib spike

### Goal and decisions

State: **closed at X4; see the disposition below**.
Determine whether ordinary XSH can implement a useful buildlib library with lower
fresh-process cost, while preserving the tested contracts. The longer-term goal
is to remove Python from operational tooling. This spike supplies evidence for
that migration; it does not perform it.

- **Owner:** stop Python micro-optimization, try an XSH port, and compare with
  mise. Preserve the Python implementation as the runnable behavioral reference.
- **Prescribed:** implement application policy in ordinary imported XSH modules.
  Use native standard operations for codecs, hashing, filesystem work and process
  supervision. No buildlib-specific Rust builtin, generated fixture-specific
  program, Python subprocess, precomputed readiness result, or hidden daemon.
- **Prescribed:** fresh XSH preparation is timed: source/module loading, checking,
  lowering, verification, execution, and report emission through process exit.
  A standalone Rust runtime does not make an XSH program ahead-of-time compiled.
  Use the shipped execution mode; do not add a program cache, AOT system, or
  persistent execution service as an entry fee for this experiment.
- **Prescribed:** new cross-language scores use raw elapsed time. Historical
  Python-net scores and their replay semantics remain unchanged. Keep the
  per-row 1.25x mise target only for equivalent operations.
- **Prescribed:** preserve existing config/lock formats and the supported subset's
  observable reports, exit behavior and effects. Unsupported commands, tool
  layouts and native-evidence checks fail explicitly before doing work; they are
  never silently reinterpreted or marked passing.
- **Delegated:** choose XSH module names and typed function/record shapes within
  `xsh/`. Prefer a thin CLI and reusable library with ordinary helper/import
  factoring. Preserve behavior rather than Python class syntax. Freeze the
  shared interface before X2/X3; do not flatten the library to win a benchmark.
- **Delegated with bounds:** a missing reusable XSH capability may get a small
  local reproducer and experimental runtime patch, with source/build/digest and
  patch retained. At most one narrowly scoped runtime repair belongs to the
  spike; anything requiring a new execution architecture is a parked dependency.
  Pushing changes to XSH or another repository requires a separate grant.
- The first pass delivers scoped parity and logs performance. X1 proceeds to X2
  and X3 when its controls pass and it fits these boundaries; a mise target miss
  alone does not trigger premature tuning. If the runtime cannot meet the core
  contracts within the repair bound, park dependent work and finish X4's report.

### Baseline and source map

Freeze these identities before changing the harness. A newer reference requires
a separately named comparison and rerunning its controls; do not silently replace
a reference inside an experiment.

| Role | Starting identity and treatment |
| --- | --- |
| Python behavior/reference checkout | `497ea4481d365510de1bd2afb0a09fa47d203877`, prepared Python 3.15+ with recorded distribution, build, executable and digest. This checkout needs a new same-host measurement. |
| Historical optimized Python evidence | `ce510d256e69c5914a9967dcb080e93397cf2dc4`, Round 5 VM evidence in the closed campaign below. It is a retained observation, not the new host's baseline. |
| XSH runtime | `66a1e397e4f66e2553d34e164376c492bc83e58e` (the X0–X4 pin; `xsh/runtime.lock` is now `ca83060`), locally built locked `release` products, x86-64 GNU/glibc, no runtime patch. See the [refreshed provenance](../benchmarks/results/x0-ready-one-xsh66-vm/provenance.json). The frozen [original pilot](../benchmarks/results/x0-ready-one-vm/provenance.json) used `14151381cf51f5c079c1214fe483edfc914cd052`. |
| Mise | v2026.12.2, source `0fcd81954543cce79e4777fda01ad3d32872efcf`; use the verified official host-matched release artifact and keep it pinned within the experiment. |
| Harness, application and fixtures | Record separate harness revision, XSH application source closure/digest, Python reference revision, fixture/config digests, selector, jobs, seeds and generated-state manifests. |

The previous Python campaign's target is unmet. For X0, the frozen Python
reference passed 616 tests (51.37 s) and both lint checks; the integration
branch baseline passed 620 tests (50.54 s) and both lint checks before changes.
The initial Edit harness/replay check took 28.39 s. In the accepted VM pilot the
native/type and differential checks took 0.44 s, the guarded controls 2.09 s,
and the guarded Change run 2.38 s. Both the historical and pilot summaries
replayed exactly. Native hardware was unavailable and no musl XSH product
was prepared here; the KVM host passed the load check but remains exploratory.

Reuse these owners:

| Existing owner | Use in this campaign |
| --- | --- |
| `src/buildlib/project.py`, `__main__.py`, `docs/project.md`, `tests/test_project.py` | Configuration, command readiness, reports, environment and lifecycle reference. |
| `src/buildlib/dag.py`, `_readiness.py`, `tests/test_dag.py` | Selection, validation, scheduling, resources and probe/apply/verify behavior. |
| `src/buildlib/tools.py`, `locks.py`, their tests, `docs/tools.md` | Lock validation, distinct cache paths, integrity, extraction and publication. |
| `benchmarks/workloads.py`, `readiness_matrix.py`, `tests/test_shootout.py` | Existing native probe, common fixtures, graph controls and external oracles. |
| `benchmarks/shootout.py`, `selection.py`, `lane_process.py`, `guard.py`, `host_gate.py`, `evidence.py` | Selection, isolation, host admission, timing, cleanup, retention and replay. |
| `benchmarks/README.md`, `benchmarks/results/` | Existing commands, immutable evidence and explicit platform availability. |

The XSH standard library already exposes typed command plans, owned process
handles/waits, TOML/JSON, SHA-256 and archives. That is source evidence for trying
the port, not proof of semantic equivalence. X0's real pilot and subsequent
controls establish the latter. XSH's existing startup results use a different
workload/product/host and must not be divided by buildlib's VM mise timings.

### X0: ground the experiment and prove the harness

Add only the machinery needed to launch and validate a real XSH contender.
The current harness assumes Python checkouts/import routes, fixed contender sets,
and Python startup subtraction on the original nine rows. Replacing an argv alone
would not establish a valid comparison.

1. Add `--xsh PATH`, `--xsh-source CHECKOUT`, and
   `--xsh-provenance FILE` to the existing shootout entrypoint. In this explicit
   mode, `--source` identifies the frozen Python reference; it retains its old
   meaning when XSH mode is absent. Reject ambiguous Python candidate options.
   The provenance file records the runtime source/build/target/digests above.
   Verify the executable and actual imported XSH source closure, not just a
   version string or the script passed on the command line.
2. Model the required contenders explicitly: Python/XSH/mise for matched rows,
   Python/XSH for buildlib-specific rows. Version new raw scoring and replay.
   Keep all existing bundles replayable under their recorded scoring policy;
   reject missing/duplicate lanes, wrong sources, invalid observations, or an
   unsupported selection presented as success.
3. Retain the 50 existing row definitions and historical availability records.
   Add per-contender support and reasons without deleting unported rows. The
   initial scope uses 13 existing rows and adds two reconciliation rows; the
   other 37 existing rows remain unported for XSH, not implied passes.
4. Add `make test-xsh XSH=... XSHT=... XSH_AREA=...` with areas
   `pilot`, `readiness`, `install`, `reconcile`, and `all`.
   It runs native XSH checks/tests and the selected Python-driven differential
   cases. Missing/stale runtimes and empty/unknown selections are failures for
   this target; required cases cannot silently skip. Keep the normal Python
   test entrypoint usable without XSH. Add only cheap harness checks to ordinary CI.
5. Deliver a minimal but real `"$XSH" xsh/buildlib.xsh -- check PROFILE --json`
   path: import a library module, read the generated TOML, execute its configured
   argv with the actual cwd/env, and emit validated output. This pilot claims
   only `ready-one`, not graph or installer parity.
6. Prove admission by changing a receipt/output while preserving exit zero and
   requiring rejection. Test wrong runtime/source identity, missing contender,
   failed guard, leftovers, and an unsupported row. Replay one historical
   Python bundle and the pilot's new raw bundle exactly. Do not build a generic
   contender framework before this end-to-end pilot works.

The Python harness and fixture preparation may remain Python. The timed XSH
process and its implementation helpers must not invoke Python. Use the existing
native child probe; include an untimed process/launch observation that detects a
Python fallback. Do not reject the parent harness merely because it uses Python.

### X1: config-driven readiness and scaling

Support ordinary command checks through an imported library and the thin CLI.
Inventory the relevant Python tests into a machine-readable parity register
mapping each behavior to its reference test, XSH/differential test and status.
Mark exclusions with reasons. This register describes the scoped port, not
whole-package compatibility.

Preserve closed-key validation, types/defaults/bounds, named profiles and complete
graph validation before selecting the requested closure. XSH `.require(Type)`
allows extra fields; it cannot alone implement Python's unknown-key rejection.
Reject missing dependencies and cycles outside the selected closure too. Unknown
profiles, empty selections and malformed configuration never become successful
empty work.

Preserve inherited environment plus permitted string overrides, NUL/name/PATH
validation, target resolution, selected-tool PATH precedence over a decoy, cwd,
closed stdin and quiet ordinary output. Readiness never installs or downloads.
Resolve installed executables through the real lock/cache rules. Check required
program presence, executability and containment, without inventing full-payload
hashing for this path.

Preserve dependency and resource ordering, jobs limits, failure roots, direct
blocked prerequisites, continued independent branches, and dependency-ordered
reports. Use owned process lifetimes. Test deadlines, SIGINT/SIGTERM, a second
signal, descendant cleanup and no leftover work. XSH's default failure status
must not silently substitute for buildlib's observable exit/signal contract.
Compare structured errors and public hints; never expose discarded child output.
Native-evidence mode and `exec --require` are explicitly outside this first
subset and must reject clearly before launching work.

Required rows:

| Rows | Work | Comparison |
| --- | --- | --- |
| `ready-one`, `ready-chain-16`, `ready-independent-16-j1`, `ready-independent-16-j4`, `ready-diamond`, `ready-installed` | Existing six small readiness workloads, unchanged. | Python/XSH/mise, matched shell lane; direct argv separate. |
| `ready-layered-j1`, `ready-layered-j4` | Existing 48-node layered graph and sharing. | Python/XSH/mise. |
| `ready-closure-j1`, `ready-closure-j4` | Existing 256 configured checks, exact 48-node selection, locked executable ahead of a decoy. | Python/XSH only; no mise ratio. |

Run the same fixtures and independent oracles against both implementations.
Normalize only declared nondeterminism such as observed timestamps/durations and
fixture root paths; do not normalize away ordering, failures or missing fields.
Use additional deterministic config/graph variations to reject fixture-name
specialization. Freeze these controls before timing the candidate.

After controls pass, retain a three-block exploratory Change and a 30-block
Scenario for this selection. Attribute preparation separately from graph work
in untimed diagnostics. Record scope/runtime blockers now; performance tuning
waits for X4.

### X2: verified local installation and cache semantics

The XSH installer supports every single-asset layout in the tool table:
bare and bare-static tar.xz, std tar.xz with a flat or single top-level
payload, git's flat fallback, and mold's tar.gz. Paired kache assets remain
unsupported and reject explicitly. The archive path accepts regular files,
directories, contained symlinks and hardlinks to earlier members, and refuses
escaping links and special members. `make test-xsh XSH_AREA=install`
compares the published cache tree and selected program directory with
Python's `tools.install` for each layout and for three refused archives. It
uses XSH's ordinary permission-bit handling; exact Python behavior for
unusual directory modes and zero-mode members outside the fixtures is not
established. The fast path returns a pre-existing directory whose program
directory exists even if an executable is missing, as Python does, and
readiness separately rejects an unusable cache. A cached directory without its
program directory is removed and reinstalled, as in Python. The local adapter
is not a live HTTPS qualification.

Implement the supported bare-tool tar.xz path used by the existing `rg` fixture
as a reusable lock-driven operation. Tool names, targets, pins, digests, source
bytes and cache paths come from validated inputs and supported tool metadata;
the known fixture's checksum/output is never compiled into the implementation.
Document supported metadata/layouts and reject the others. Keep config/lock
formats unchanged.

Cover `installed-cache-hit`, `local-fixture-install-tiny`, and
`local-fixture-install-1mib` using identical archive bytes, expected SHA-256,
size, target, executable renaming, modes and payload inventories across all
three contenders. Preserve download verification, atomic file publication, safe
extraction, staged executable publication, and cleanup. An invalid payload must
not become a usable installation.

Keep the existing distinction: `tools.install` accepts its valid-directory
fast path without rehashing the complete payload or validating every executable;
`tools.cached`, used by readiness, checks required executables and containment.
The untimed oracle verifies full fixture bytes and publication identities after
each sample. Do not silently strengthen or weaken the timed operation.

The Python `benchmarks/local_transport.py` wrapper cannot serve as the XSH
launch path. Add a small benchmark-only XSH adapter under `benchmarks/xsh/`
that maps exactly declared release URLs to prepared local files, rejects unknown
requests, and enters the same XSH CLI/library verifier, extractor, publisher and
cleanup path. It may supply bytes/streams instead of network I/O; it cannot
supply verification results or pre-extracted files. Keep it out of production
URL/config interfaces. The whole adapter invocation remains inside timing, and
the OS network guard still contains every descendant.

Controls cover same-size corruption, truncation/wrong size, archive traversal,
absolute/link escapes and unsafe members, missing/wrong executable layout,
a partial prior state, and failed publication cleanup. Preserve the Python
reference's behavior for pre-existing state; do not assume all old files are
deleted on failure. Retain intentional non-equivalence with mise as a separate
control/outcome, never weaken buildlib to obtain a common-operation score.

### X3: an imported reconciliation-library consumer

The pin's `par-map` can run typed callbacks concurrently. It waits for the
whole batch rather than exposing individual worker completion. The scoped
journeys match Python's outcomes and callback counts, including concurrent
independent work and shared-resource exclusion. This does not establish
general scheduling parity for callbacks that wait for a successor of another
in-flight task; Python can dispatch that successor before the batch ends.

Implement any missing probe/apply/verify callback and reconciliation machinery
in the shared graph library in this slice. The integrator owns those edits
serially and reruns X1's readiness parity; the example cannot duplicate scheduler
or reconciliation policy. Then write a small ordinary XSH program under
`xsh/examples/` that imports that library and reconciles a generated directory
tree through typed callbacks. It must not shell out to the buildlib CLI or run
Python per task. Provide a Python reference driver around the frozen public
`dag.Graph` API. This is a self-contained consumer; no real home directory or
consumer repository is touched.

The generated journey and receipt oracle must establish:

- Selection/inspection before mutation; exact selected tasks and prerequisites,
  with unselected tasks never applied.
- Initial missing state is applied and verified. A second invocation reloads
  actual state; ordinary current tasks do not apply again.
- A current task with `reconcile=True` still applies and verifies on both
  invocations. Idempotent filesystem state does not mean zero reconciliation calls.
- A probe conflict prevents apply; an unsatisfied postcondition fails; failed
  and blocked prerequisites prevent downstream callbacks; an independent branch
  still completes. Preserve graph-ordered outcomes and public details.
- At jobs 4, independent work can overlap while shared-resource tasks cannot.
  Check this with bounded untimed coordination probes, not sleeps added to timed
  work. Jobs 1 and 4 perform identical completed work.
- Exact final tree, callback counts, task states and cleanup are independently
  checked. Wrong receipt/state with exit zero is rejected.

Add `reconcile-library-j1` and `reconcile-library-j4` under the
`reconcile-library` area. Each timed sample is a session of two fresh
consumer invocations against that sample's reset tree, with both startup costs
included; reset and final validation are outside timing. Failure/conflict/
concurrency cases are separate correctness controls. Freeze their expected
counts and results before the comparison. These rows compare Python/XSH only.

### Measurement and evidence contract

The existing [benchmark procedure](../benchmarks/README.md) remains the owner
of fixture preparation, guard enforcement, host admission, tiers and retention.
Extend it with the explicit XSH mode and commands, not another harness.

- **Headline:** raw monotonic wall time through process exit for every contender;
  raw paired XSH/Python and, where equivalent, XSH/mise ratios and added
  milliseconds. Report median, p95, dispersion and deterministic paired-bootstrap
  95% intervals. A mise target is demonstrated only when each claimed row's upper
  interval bound is at most 1.25. An interval straddling the target is inconclusive.
- Use fixed-seed randomized interleaving, initially three excluded warmups and
  30 retained blocks per row for Scenario; three-block Change runs are pilots.
  Keep all valid samples and their execution order. Invalid/failed work is
  retained and makes the row incomplete; no replacement sampling.
- For matched readiness, keep the same `/bin/sh -c` plus `exec` native-probe
  argv on all sides. Natural direct-argv XSH/Python is a separate lane. Retain
  common child bytes, config semantics, jobs, and actual selected executable.
- Fresh processes may have warm filesystem pages. Distinguish that from source,
  tool-install and output state; reset application state outside each timed
  sample. Do not call these workloads cold-machine tests.
- Keep the effective OS network guard, its independent child verification,
  isolated HOME/XDG/config/cache roots, fixed offline mise settings, host checks,
  deadlines, output bounds, and owned-process cleanup. No timing through
  `uv run`, acquisition/build/setup wrappers, or profiling.
- Production config parsing/validation, source preparation, selected dependency
  execution, required integrity work and publication remain timed. Independent
  result/receipt validation is outside the timer for every sample.
- Bare Python/XSH startup and preparation profiles are separate attribution;
  subtract neither from the new headline. Prefer XSH's own phase/profile tooling
  for XSH attribution and report its overhead separately. Keep historical Python
  startup-adjusted summaries under their original version/policy.
- Wall time decides this speed comparison. Also retain completed tasks/files/
  bytes, cache/output sizes, runtime size, and available memory/I/O/process
  observations. State telemetry scope and missing measurements; process peak is
  not simultaneous process-tree peak. Instrumented diagnostics never substitute
  for uninstrumented timings.
- Retain checksum-identified commands/provenance, controls, all ordered samples,
  outcomes, support/exclusion matrix and summary under
  `benchmarks/results/<run-id>/` using the existing pack/replay path.
  Commit compact evidence, not binaries or generated trees. A local `.work/`
  path alone is not retained evidence.
- All 15 scoped rows need an explicit outcome: 11 matched mise rows (the original
  nine plus two layered graphs), two closure rows, and two reconciliation rows.
  A subset can qualify only itself. Do not use a geometric mean or a larger
  workload to hide a startup miss. Unsupported/failing required rows block a
  complete scoped-parity claim; unported remaining library surfaces stay visible.

### X4: bounded optimization and disposition

**Disposition (2026-12-04).** Final tree `b2a87af`, unpatched pin
`66a1e397e`, measured natively on macOS arm64 (Apple M5 Max, macOS 27.2.1).

1. **Behavior: scoped parity passed, with one precisely bounded exception.**
   `make test-xsh XSH_AREA=all` runs the native tests and every differential
   step: pilot, lifecycle (normal exit, timeout, INT, TERM, queued INT+TERM),
   21 readiness cases, 4 cached-tool states, parallel TERM, 6 install cases,
   4 reconciliation journeys, and the scheduling step. All 15 rows' semantic
   controls passed in the Scenario. The exception is rolling callback dispatch:
   `check_graph.reconcile` waits for each resource-disjoint batch, so a task
   waiting on a ready peer outside its batch reaches its deadline. Python
   dispatches the freed slot. The `rolling` journey reproduces this difference
   and pins it; see the [parity register](../benchmarks/xsh/readiness-parity.json).
   Readiness's subprocess scheduler already dispatches as slots free and is
   unaffected. Closeout also fixed `observed_at`, which reported
   1970-01-01 on every platform, and macOS cleanup of a rejected install whose
   archive holds a non-searchable directory (runtime defect XSH-215; buildlib
   carries a failure-path workaround). Native evidence, `exec --require`, and
   paired kache installs stay outside the subset and reject explicitly. A second signal during the final re-raise window is not
   independently controlled.
2. **Performance: mixed.** The [Scenario](../benchmarks/results/x4-scenario-macos/)
   compares raw fresh-process wall time, 3 warmups plus 30 retained blocks,
   with paired-bootstrap 95% intervals. Process launch on macOS is far more
   expensive than on the earlier VM, which compresses multi-check ratios; do
   not compare these values with VM bundles. Verdicts are per row:

   | Row | Python ms | XSH ms | mise ms | XSH/Python (95% CI) | vs Python | XSH/mise (95% CI) | 1.25x mise target |
   | --- | ---: | ---: | ---: | --- | --- | --- | --- |
   | `ready-one` | 58.6 | 43.7 | 28.0 | 0.740 (0.725–0.758) | improved | 1.558 (1.531–1.600) | missed |
   | `ready-chain-16` | 268.4 | 264.0 | 217.6 | 0.988 (0.975–1.015) | inconclusive | 1.226 (1.201–1.263) | inconclusive |
   | `ready-independent-16-j1` | 276.1 | 289.7 | 215.6 | 1.049 (1.022–1.069) | regressed | 1.347 (1.286–1.407) | missed |
   | `ready-independent-16-j4` | 121.6 | 108.1 | 90.8 | 0.887 (0.874–0.893) | improved | 1.192 (1.178–1.205) | met |
   | `ready-diamond` | 91.1 | 76.9 | 52.4 | 0.842 (0.830–0.871) | improved | 1.427 (1.409–1.455) | missed |
   | `ready-installed` | 66.6 | 48.8 | 33.5 | 0.724 (0.698–0.760) | improved | 1.472 (1.412–1.531) | missed |
   | `installed-cache-hit` | 43.0 | 20.0 | 28.6 | 0.470 (0.462–0.479) | improved | 0.700 (0.692–0.715) | met |
   | `local-fixture-install-tiny` | 93.9 | 26.8 | 56.8 | 0.291 (0.279–0.298) | improved | 0.482 (0.458–0.494) | met |
   | `local-fixture-install-1mib` | 101.3 | 34.0 | 66.5 | 0.339 (0.332–0.344) | improved | 0.507 (0.496–0.519) | met |
   | `ready-layered-j1` | 734.7 | 793.8 | 625.6 | 1.067 (1.049–1.097) | regressed | 1.289 (1.221–1.329) | inconclusive |
   | `ready-layered-j4` | 313.3 | 303.5 | 286.1 | 0.956 (0.933–0.979) | improved | 1.051 (1.019–1.087) | met |
   | `ready-closure-j1` | 750.8 | 832.8 | — | 1.111 (1.078–1.132) | regressed | — | no mise row |
   | `ready-closure-j4` | 333.3 | 345.9 | — | 1.055 (1.029–1.081) | regressed | — | no mise row |
   | `reconcile-library-j1` | 94.1 | 54.4 | — | 0.553 (0.534–0.577) | improved | — | no mise row |
   | `reconcile-library-j4` | 90.7 | 49.0 | — | 0.550 (0.542–0.562) | improved | — | no mise row |

   Medians are raw; paired ratios need not equal the quotient of medians.
   Five of eleven matched rows meet the target, four miss and two are
   inconclusive. The misses are the small readiness rows, where XSH's fixed
   per-invocation cost (about 15 ms above mise for one check) dominates. XSH
   loses to Python only on the serial many-check rows (independent-16-j1,
   layered-j1, both closures), where per-check interpreter work accumulates.
   The single optimization pass replaced per-byte TOML order recovery with
   native string search; see [optimization](#x4-optimization-toml-order-recovery).
   Linux x86-64 musl and Linux arm64 musl remain unmeasured, and this one
   workstation run qualifies only aarch64-apple-darwin.
3. **Migration: recommend one XSH prerequisite, then a widened port.** The
   imported library factoring held up: readiness, installation and
   reconciliation share typed modules, and the example consumer uses the
   graph API without duplicating policy. Installation and reconciliation are
   1.8–3.4x faster than Python and beat mise on every install row; readiness is
   near parity with Python and short of mise on small graphs. Before
   presenting the callback library as interchangeable with Python's, XSH
   needs a callback completion primitive (a `par-map` that yields items as
   they finish, or wait-any over callback workers); the pin has no futures,
   channels or callback waits. Lower per-call interpreter cost (XSH-191)
   would help the serial many-check rows. Remaining unported surfaces:
   release assembly, ELF/Mach-O inspection and normalization, native-evidence
   readiness, `exec --require`, and paired kache assets. A widened port or
   operational migration needs its own plan and the owner's decision.

### X4 optimization: TOML order recovery

XSH maps are key-ordered, so the configuration loader rescans the TOML
source to recover check declaration order. The X1 profile put 206 of 225 ms
of configuration loading in that scan. The cause was an interpreted per-byte
loop: about 2 µs per source byte. String copying was ruled out; a proc call
with a 35 KB argument allocates about 2.5 KB, the fixed call cost. The pass
jumps over string bodies and keys with native `Str.find` (byte offsets),
skips key decoding when the table header already decides the result, and
decodes only non-bare keys. Validation and ordering rules are unchanged, and
a new native test of escapes, quote runs, quoted delimiters and non-ASCII
keys passes on both the frozen (`b027638`) and optimized scanners. No
runtime change was made.

The untimed `xsht profile` of `ready-closure-j4`, same fixture and runtime
([profiles](../benchmarks/results/x4-toml-order-profile-macos/)): `table_keys`
151.0 → 36.9 ms and 107 → 37 MB allocated; configuration load 166.0 → 47.7 ms;
whole `check` 225.0 → 92.9 ms. The timed
[pre-optimization Scenario](../benchmarks/results/x4-pre-optimization-macos/)
runs the ten readiness rows against `b027638` on the same host and contestants,
as a separate run rather than interleaved. Paired XSH/Python ratios moved from
1.309 to 1.055 on `ready-closure-j4`, 1.234 to 1.111 on `ready-closure-j1`, and
1.120 to 1.067 on `ready-layered-j1`; the closure-j4 XSH median fell from 452 to
346 ms. Rows with small configurations changed within run-to-run noise. The
optimization regressed no row, so it was accepted. Because the runs are
separate, compare paired ratios, not medians across bundles.

Once scoped behavior works, capture one untimed profile of the largest actionable
cost in an ordinary factored program. Freeze the first correct XSH implementation
as the pre-optimization reference. Spend at most one focused optimization pass
on one measured cause; keeping the first implementation is a valid choice.
Correctness repairs follow the separate two-attempt rule. Do not start another
optimization series because the ratio narrowly misses.

Use the existing harness for optional pre/post XSH interleaving as well as the
frozen Python/mise lanes. X4 may add
`--xsh-baseline-source CHECKOUT`, `--xsh-baseline PATH`, and
`--xsh-baseline-provenance FILE` to identify that extra XSH product explicitly;
require the complete set and record both application/runtime identities.
Do not overload Python's historical candidate/scoring mode. Keep runtime changes
and application changes distinguishable; a runtime fix needs the unchanged
application on both runtimes to attribute it.

Re-run affected controls, scoped parity and the selected Scenario matrix before
accepting the optimization. A repeatable regression in a required row needs a
demonstrated benefit and explanation; the default is to retain the first correct
implementation when the tradeoff is unconvincing or the result inconclusive.
Reject any gain caused by skipped work, altered fixtures, a weaker oracle, or
moving application policy into a special native shortcut.

Close this spike with three separate conclusions:

1. **Behavior:** passed scoped parity, or incomplete with exact blocked behaviors.
2. **Performance:** each measured row improved/regressed/inconclusive versus
   Python and target met/missed/inconclusive versus mise where matched.
3. **Migration:** recommend a wider port, recommend a specific XSH prerequisite,
   or park; explain library usability, remaining surfaces and platform evidence.

Missing native hardware can leave performance unqualified while implementation
work closes with a recorded limitation. It cannot produce a native pass. A
working library can be a promising migration candidate despite a mise miss;
that is a recommendation, not a performance success. Stop at this disposition:
a complete port or operational migration requires a separately planned campaign.

### XSH-217: TOML declaration order

XSH `ca8306045` adds `toml.declared_keys(text, path)`, which returns a
table's keys in first-definition order from the runtime decoder.
`check_config.load` calls it for `[checks]`; `toml_order.xsh` and its tests
are deleted, and their hard cases are XSH native codec tests. xsh master was
history-rewritten after X4: the old pin `66a1e397e` is on no branch, and its
tree equals master's `530415a90`. The temporary-root `close()` rework
(`92a94d40a`) was already in that tree, so the bump changes no cleanup
behavior, and the XSH-215 workaround in `tool_install.xsh` stays.

`make test-xsh XSH_AREA=all` passes at the new pin. The
[adoption Scenario](../benchmarks/results/xsh217-scenario-macos/) reruns the
X4 command on the same host and contestants (3 warmups, 30 blocks, every
control passing, built-in load gate valid before and after). Unrelated
workstation load kept the stricter post-run host check just over its 2-core
limit, so these timings are not a performance-gate pass. Paired XSH/Python
ratios against the frozen X4 bundle: `ready-closure-j4` 1.055 → 0.969
(regression → improvement; XSH median 346 → 324 ms), `ready-closure-j1`
1.111 → 1.076, `ready-independent-16-j1` 1.049 → 1.009 (regression →
inconclusive), `ready-layered-j1` 1.067 → 1.073. Other readiness rows moved
1–4% in XSH's favor; install and reconciliation rows, which read no TOML,
changed within noise. XSH still meets 1.25x mise on the same five rows, with
`ready-independent-16-j1` now inconclusive rather than missed.

### Commands and acceptance

**Existing commands, usable before X0:**

```sh
make shootout-list
python3.15 -m pytest -q tests/test_shootout.py
make shootout SHOOTOUT_ARGS='--summarize benchmarks/results/p3-round5-common-vm'
```

Use the prepared interpreter consistently via `PYTHON=/absolute/path/python3.15`.
These commands assume the documented Python/test prerequisites. X0 must report
a missing prerequisite before starting a run.

**X0 pilot commands:**

```sh
make test-xsh XSH=/absolute/path/xsh XSHT=/absolute/path/xsht XSH_AREA=pilot
make shootout-check PYTHON=/absolute/path/python3.15 SHOOTOUT_ARGS='--source /absolute/path/python-reference --xsh /absolute/path/xsh --xsh-source /absolute/path/buildlib-spike --xsh-provenance /absolute/path/runtime.json --mise /absolute/path/mise --python-provenance pinned-owned-runtime --host-details native-host --workloads ready-one'
make shootout PYTHON=/absolute/path/python3.15 SHOOTOUT_ARGS='--source /absolute/path/python-reference --xsh /absolute/path/xsh --xsh-source /absolute/path/buildlib-spike --xsh-provenance /absolute/path/runtime.json --mise /absolute/path/mise --python-provenance pinned-owned-runtime --host-details native-host --workloads ready-one --tier change --samples 3 --warmups 3'
```

All paths name prepared local inputs. X0 writes exact commands for the actual
host into provenance and updates `benchmarks/README.md`; the placeholders above
are a required interface, not a claimed existing execution result.

For X1 substitute `XSH_AREA=readiness` and the workload selector
`readiness,ready-layered,ready-closure`. For X2 use `XSH_AREA=install` and
`installed-cache-hit,local-fixture-install-tiny,local-fixture-install-1mib`.
For X3 use `XSH_AREA=reconcile` and `reconcile-library`.
At X4 use `XSH_AREA=all` and the union of those selectors with
`--tier scenario --samples 30 --warmups 3`. Use `--dry-run` first to inspect
the exact lanes and states; it must not generate fixtures. Run
`--summarize <retained-bundle>` to reproduce the saved summary without executing
contenders. The X4 before/after command adds the explicit baseline-XSH flags.

At each slice require all selected semantic controls to pass, every intended
node/byte/state transition to be verified, and zero owned leftovers. Scenario
validity and target outcomes are separate from correctness. A valid target miss
is reported as missed, not made a noisy elapsed-time CI failure.

### Needs environment and boundaries

The first decision-quality performance comparison should use one available native
supported host: Linux x86-64 musl, Linux arm64 musl, or macOS arm64. Prepare the
host-matched pinned XSH/Python/mise products, native probe compiler and functioning
network guard. Run the selected Scenario command above and record host validity.
A VM pilot can guide implementation but cannot qualify a native target.
Additional native platforms remain named unavailable until measured; three
target labels on one machine do not qualify three platforms.

This campaign permits repository-local experimental code, tests, compact evidence,
and documentation, with local prerequisite preparation outside timing. Preserve
the released Python package/API and its consumer contracts. Do not publish or
adopt a release, alter external pins, replace a real bootstrap, touch a real home
directory, change system policy, or push another repository as part of this work.

Full release assembly, ELF/Mach-O inspection/normalization, native signing,
native-evidence readiness, `exec --require`, every tool layout, and the
remaining expanded workloads are out of this first port's completeness claim.
The Python reference and harness stay live; the port does not authorize deleting
them. A future Python-free bootstrap must acquire and execute XSH independently
of the Python installer it replaces.

Research references: XSH's
[standard library](https://github.com/laputa-systems/xsh/blob/445834f6cff45b9d95ac8c7ffbe94f9b8f4355f5/docs/reference/stdlib.md),
[execution architecture](https://github.com/laputa-systems/xsh/blob/445834f6cff45b9d95ac8c7ffbe94f9b8f4355f5/docs/ARCHITECTURE.md),
and [userspace/substrate design](https://github.com/laputa-systems/xsh/blob/445834f6cff45b9d95ac8c7ffbe94f9b8f4355f5/docs/DESIGN.md)
explain the starting capability assessment. No performance result from another
workload or host is a buildlib/mise result.

## Closed campaign: Python performance

**Closed by owner decision (Joshua, 2026-12-04), with the performance target
unmet.** Accepted improvements and the expanded offline benchmark suite remain.
Further Python startup trimming, a Python daemon, or a native launcher are not
the next work. This is an economic stopping decision supported by the tested
profile/results, not proof of a universal lower bound for Python.

The final retained [Round 5 bundle](../benchmarks/results/p3-round5-common-vm/)
measures accepted runtime
`ce510d256e69c5914a9967dcb080e93397cf2dc4` through PR #71, with 120 retained
blocks and three warmups per row on the documented Ubuntu x86-64 VM, using
CPython 3.15.1 and the pinned mise musl product with a separately supplied loader.
Ratios below are medians of paired Python times minus paired bare Python startup,
divided by raw mise time, following the owner's 2026-12-03 scoring decision.
Raw elapsed times and ratios remain in the unchanged bundle.

| Workload | Accepted Python net ms | Net paired Python/mise | Outcome |
| --- | ---: | ---: | --- |
| `ready-one` | 43.204 | 3.223x | Missed |
| `ready-chain-16` | 58.327 | 2.239x | Missed |
| `ready-independent-16-j1` | 59.286 | 2.162x | Missed |
| `ready-independent-16-j4` | 51.953 | 2.856x | Missed |
| `ready-diamond` | 49.547 | 3.102x | Missed |
| `ready-installed` | 47.255 | 3.009x | Missed |
| `installed-cache-hit` | 33.534 | 1.642x | Missed |
| `local-fixture-install-tiny` | 89.265 | 2.600x | Missed |
| `local-fixture-install-1mib` | 105.622 | 2.157x | Missed |

The final parser experiment
`9e09bf82e6cd7a6e37a9d9b37660762195467763` was not accepted: all nine paired
comparisons were inconclusive. Separate diagnostics attributed about 17 ms to
CLI imports, 11 ms to project import and 5 ms to parser construction per fresh
readiness invocation, not per check in a graph. The tested low-risk trimming
opportunities stopped producing conclusive gains. These diagnostics do not prove
that every Python design has the same floor. The
[result index](../benchmarks/results/README.md#p3-round-5-readiness-startup)
retains attribution and the earlier accepted experiments.

Closeout does not convert missing evidence into completion:

- The frozen registry has 50 rows. The 41 expanded rows have guarded three-block
  VM pilots, not performance passes or regression verdicts.
- All native Linux x86-64 musl, Linux arm64 musl and macOS arm64 timings in that
  collection remain unavailable, as recorded in
  [availability](../benchmarks/results/availability.json). P4's outstanding native
  Python qualification is deferred; it is not a prerequisite for starting X0.
- Release, fetch and binary rows now have per-sample CPU, peak RSS and block
  I/O, a regression gate, and a native macOS arm64 Scenario with real signing
  ([evidence](../benchmarks/results/README.md#release-fetch-and-binary-resources-on-macos-arm64)),
  completing the BLIB-6–9 telemetry and correctness evidence. The busy-host
  results do not qualify performance. If a regression verdict is needed,
  rerun those rows on a quiet host with the [strict host checks](../benchmarks/README.md).
- Keep offline correctness smoke, validators, fixtures, retained raw bundles and
  replay available. Do not rewrite historical scores under XSH's new raw rule.

This closeout supersedes the old active P3/P4 sequence, the instruction to resume
P3 after R5, and the designation of every BLIB-6–9 evidence gap as immediate work.
Their original detailed workload/measurement specification remains available at
the [frozen Python campaign plan](https://github.com/laputa-systems/buildlib/blob/497ea4481d365510de1bd2afb0a09fa47d203877/docs/roadmap.md);
the implemented workload definitions, tests and benchmark procedure remain
authoritative for reused fixtures. Historical future-tense instructions are not
authorization to restart the closed campaign.

### XSH-216: work-list reconcile

XSH `cd30aa848` lets a `for` loop over `queue |> par-map(jobs:)` receive each
callback result as it finishes and push newly ready items. `check_graph.reconcile`
now mirrors the Python scheduler: after each completion it releases the task's
resources, blocks ready tasks with failed prerequisites, and starts ready tasks
in height-then-name order while slots and resources allow. The `rolling`
journey now requires XSH's receipt to equal Python's, and the parity register
marks rolling dispatch covered. The pin also contains XSH-215, so
`tool_install.xsh` drops its staging-cleanup workaround and closes the
temporary root directly. `make test-xsh XSH_AREA=all` passes at the pin.
The pin also fixes XSH-220, which rejected `set.empty()` as a record
argument, so the initial admission state takes `set.empty()` directly. The
[work-list adoption Scenario](../benchmarks/results/README.md#xsh-work-list-reconciliation-on-macos-arm64)
now measures `reconcile-library-j1` and `-j4` at this pin. X4 still measures
its historical batch scheduler. This adoption check does not reopen X4.

## Operational consumer: `~/usr` named locked tools

`sh sync tools fd` uses a real release pin on both macOS and Linux musl. It
needs the `fd` entry in `tools/sync/tools.lock.json`, size and digest
verification, atomic cache publication, and read-only executable validation.
Its remaining locked tools (bun, cpython, git, gluon, mold, zig) need the
std, top-level, flat-fallback and tar.gz layouts the XSH installer now
supports. It does not need general release assembly or binary inspection.

The opt-in now runs `sync tools` for the explicitly named `ast-grep`, `fd`,
`jaq`, and `rg` tools without Python. A POSIX shell launcher verifies the
pinned runtime before executing XSH. XSH installs and activates the tools,
records ownership, and emits the task report. Other workflows stay on the
legacy path and fail explicitly if selected with the opt-in enabled.
The executor and its remaining ports are tracked in usr's
[XSH sync executor campaign](https://github.com/joshuarli/usr/blob/main/docs/roadmap.md#campaign-xsh-sync-executor).
buildlib supplies `install.xsh` (install and `tools cached`) and the graph
library that campaign reuses.

The live journey passed on native macOS arm64 and native Alpine x86-64 musl
with no Python runner or bootstrap cache on the XSH path; the receipts are in
the commit that recorded this section. It checked Python-compatible ownership
fingerprints, partial-cache refusal, unchanged repeat, and rollback. Linux
arm64 remains untested. No runtime release or default pin changed. Live
runtime acquisition used a verified preseed.

## Python-free bootstrap acquisition and rollout plan

The first cutover must start `sync` on a fresh supported host without using
Python, `uv`, a wheel, an existing XSH, or the `fd` installer. Keeping Python
as a development oracle or as an explicitly selected user tool does not
violate that requirement. A Python-driven leaf comparison is an input to
this cutover, not proof of it.

The setup action's first buildlib call is `tools cache-key`. Its XSH
implementation is available through `src/buildlib/xsh/install.xsh`. On Linux
x86-64, usr's POSIX launcher fetched the pinned XSH `5cafd2c0b` and used
Buildlib modules from the source checkout to compute the key for Stuff's
`cpython git kache` selection. The cold and warm offline keys matched Python.
The setup action has an explicit `executor: xsh` opt-in for cache keys, ordered
installs including paired Kache, and selection receipts. Python remains the
default.

Buildlib can also package a deterministic standalone XSH module ZIP and its
consumer lock rows. An unpublished ZIP passed usr's cold `sync plan --json` and
an offline repeat on Linux x86-64 with every plan field matching the Python
oracle. The checked-in usr pin can move after an immutable ZIP is published.

1. **Ship independently runnable XSH products.** Require an immutable XSH
   release at or beyond `e60163ca` with the features the chosen closure uses.
   Verify macOS arm64 and static Linux musl binaries and their runtime floors
   before pinning them. The pin used in the pilot was built from source and
   does not have a published release at `release-e60163ca5089894c8401657dc70e9d30424f1e51`.
   Qualify Linux x86-64 and arm64 separately. Prefer a
   raw executable asset so stage zero does not need a general archive
   extractor. Vendoring binaries would enable a network-free first launch
   but would put platform binaries and updates in `~/usr` history. Building
   XSH on the target would add a compiler and dependency bootstrap. Neither
   is the default. If cold offline install is required, support pre-seeding
   the exact verified asset instead.
2. **Keep stage zero in POSIX `sh`.** Add a reviewable lock with target,
   immutable HTTPS URL, byte count, SHA-256 and XSH source revision. Select
   by `uname`, restrict redirect protocols, verify the full bytes, smoke-test
   the selected binary, and publish atomically to a separate digest-keyed
   cache. Use bounded lock waits and remove owned staging on failure or
   interruption. Verify the executable on a warm hit. Pair the runtime pin
   with the exact local XSH entry point and module revision. Do not hand
   stage zero to `buildlib-run`, `sync tools`, or a PATH-provided XSH.
3. **Port complete entry-point closures before changing the default.** The
   named bare-tool opt-in already covers the launcher through reporting.
   Stage zero now verifies a supplied lock and a preseeded runtime. Inventory `sync` with no arguments, `links`, `plan`, `doctor`, and the
   Alpine `install.sh` and `verify.sh` separately. They reach different
   Python modules and host operations. Include them, or explicitly keep them
   on a legacy path until ported. Never silently dispatch an unsupported
   XSH operation to Python. Do not remove `bootstrap/python.lock` or
   `buildlib-run` while supported operational callers still need them.
4. **Prove the complete launch and rollback on disposable homes.** Start
   with no Python commands or cached Python on PATH or disk within the
   test environment. Observe the exec chain from `sh` and exercise cold
   acquisition, warm offline start, corrupted cache, incorrect size and
   digest, concurrent starts, interruption, and unsupported hosts. Use the
   same lock, command status, report, and filesystem checks as the Python
   oracle. Require repeat convergence and a Python rollback against the
   XSH-produced state. Retain separate native macOS and musl receipts.
5. **Make adoption a separate decision.** Publish and pin only after the
   product and behavior gates pass. Keep an explicit legacy launcher while
   both paths exist. Never retry a failed mutating XSH run in Python
   automatically. Remove the Python bootstrap only after the agreed
   operational closure and rollback window have both cleared.

### Consumer tool CLI inventory and parity gate

The 2026-12-12 inventory used tracked files in fleet checkouts and a GitHub
code-search cross-check for action and bootstrap references. It counts static
call sites before expanding workflow matrices. The local scan includes pinned
action revisions in use and development checkouts that can differ from GitHub's
indexed branches.

| Caller | Commands and flags in use | Tool targets |
| --- | --- | --- |
| Buildlib `setup/action.yml` via `setup/run` | `tools cache-key --lock`, `tools install --lock --cache`, and `tools receipt --lock --cache --receipt`, each with the requested tool list. All resolve the runner target. Checkout tests also use the local action. | macOS arm64 and Linux x86-64/arm64, including Ubuntu runners selecting musl assets and x86-64 Alpine container jobs |
| Buildlib `kache-restore/`, `kache-save/` | Shell and Actions cache steps. Save runs the Kache that setup selected on PATH or uses a store already stopped by the container build. | macOS arm64 and Linux x86-64/arm64 |
| Buildlib `forge-restore/`, `forge-save/` | Shell and Actions cache steps. Restore locates Forge on PATH and its adjacent backend. Fleet references are in XSH's `ci.yml` and `lint.yml`. Buildlib's own `setup.yml` exercises the local actions. | Linux arm64 in XSH CI and Linux x86-64 in Buildlib smoke |
| Stuff `docker/musl/Dockerfile` | Three calls to `tools install kache --lock --cache --target`. The printed directory supplies both Kache executables. | Linux x86-64/arm64 |
| Stuff `docker/owned-tools/Dockerfile` | `tools install --lock --cache --target` once per tool in the fetch stage for `cmake cpython fd ffmpeg-runtime git gluon jaq kache llvm mold oxish rg ssh`. It moves each installed tree using the printed program directory. | Linux x86-64/arm64 |
| Stuff `deploy/musl-linux.Dockerfile` | `tools install node --lock --cache --target` with the architecture from `uname -m`. | Linux x86-64/arm64 |
| `img/scripts/setup-dev` | `tools install llvm mold ffmpeg-play-sdk cmake git --lock .github/tools.lock.json` through the vendored bootstrap. It saves the ordered directory list to `.work/musl/tools`. | Linux x86-64/arm64 |
| Manganese `scripts/setup-dev` | Two `tools install --lock .github/tools.lock.json` calls through the vendored bootstrap, for `git` and `cpython`. | Alpine x86-64 |
| usr `tools/code-mode/ci-pi.sh` | `tools install node --lock tools/sync/tools.lock.json --cache` through the vendored bootstrap. | macOS arm64 and Linux x86-64/arm64 |

There are nine direct consumer CLI sites outside `setup`, all `tools install`.
The tracked callers did not invoke `tools lock`, `check`, or `exec --require`.
Python has no `tools which` subcommand. The oracle for XSH's `tools cached`
is `buildlib.tools.cached`, which returns the program directory without an
install or repair. Existing Python API users include Stuff's `scripts/dev-tools`
through `scripts/owned-tools.py`, ctrs's `scripts/setup-dev` through
`scripts/dev-tools.py`, and usr's `tools/sync/installer.py`. The Python installer
verifies the locked byte count and SHA-256. Schema 1 has no per-asset signature
field or signature verification step in this CLI.

The bootstrap shim forwards Python argv. Generic Python uses include the
Makefiles in bun-build, cmake-build, ffmpeg-build, node-build, zig-build,
smolrunners, shck and usr, the Buildlib setup smoke check, usr's sync and Alpine
provisioning, the bun-build and node-build release controllers, and scripts in
ctrs, img, play and smolrunners. Those call paths reach Python modules or scripts
independently of the three tool operations. A CLI port alone cannot retire the
bootstrap shim.

The fleet uses 405 pinned action references in 151 workflows across 82
repositories. These comprise 177 setup, 112 Kache restore, 112 Kache save,
two Forge restore and two Forge save steps. The duplicate Graviola checkout
is counted once. Buildlib itself adds seven local setup steps and two local
steps for each of the four store actions. The fleet references to setup select
its default executor. Runner types in the list cover jobs that use one of the
five actions. `Lx` is Linux x86-64, `La` is Linux arm64, and `M` is macOS arm64.
Workflow paths are relative to each checkout's `.github/workflows/`.

To refresh the inventory, search each checkout with `git grep -n -E` for
`laputa-systems/buildlib/(setup|kache-restore|kache-save|forge-restore|forge-save)@`,
`-m buildlib`, `buildlib-run`, and `setup/buildlib`. Inspect each matched
action's containing job and matrix for the runner architecture, and follow
wrapper scripts through to the command or Python entry point they execute.

<details>
<summary>Fleet workflow call sites by checkout</summary>

- `big-pile-of-zig` — `ci.yml` (Lx, La), `qualification-macos.yml` (M)
- `bleep` — `lint.yml` (Lx), `test.yml` (Lx)
- `bt` — `lint.yml` (La), `release.yml` (Lx, M), `test-macos.yml` (M), `test.yml` (Lx)
- `crabc` — `ci.yml` (Lx)
- `ctrs` — `ci.yml` (Lx)
- `defuddle-rs` — `ci.yml` (Lx, La), `lint.yml` (La)
- `ghostty` — `release.yml` (Lx, La)
- `iac` — `check.yml` (Lx)
- `img` — `ci.yml` (M), `release.yml` (Lx, La, M)
- `iphone` — `ci.yml` (Lx)
- `ish` — `ci.yml` (Lx, La, M), `lint.yml` (La)
- `kache` — `ci.yml` (Lx, La, M)
- `laputa-systems/ast-grep` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/bbtree` — `lint.yml` (La), `test.yml` (La)
- `laputa-systems/bun-build` — `lint.yml` (La)
- `laputa-systems/cargo-mutants` — `test.yml` (La)
- `laputa-systems/chromium-build` — `ci.yml` (La, M), `release.yml` (M)
- `laputa-systems/cmake-build` — `ci.yml` (Lx), `lint.yml` (La), `qualify.yml` (Lx, La, M)
- `laputa-systems/crabtables` — `lint.yml` (La)
- `laputa-systems/deser` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/diff-pretty` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/doas-rs` — `ci.yml` (La)
- `laputa-systems/e` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/expat-parity` — `lint.yml` (La), `test.yml` (M)
- `laputa-systems/fastermod` — `lint.yml` (La), `mutation-trial.yml` (La, M)
- `laputa-systems/fd` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/ffmpeg-build` — `ci.yml` (La), `lint.yml` (La), `release.yml` (Lx, La, M)
- `laputa-systems/fz` — `lint.yml` (La)
- `laputa-systems/gluon` — `ci.yml` (M), `lint.yml` (La)
- `laputa-systems/graviola` — `lint.yml` (La), `test.yml` (Lx, La)
- `laputa-systems/harfrust` — `lint.yml` (Lx), `test.yml` (Lx)
- `laputa-systems/hi-lite` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/hickory-dns` — `ci.yml` (La)
- `laputa-systems/jaq` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/kbvm` — `lint.yml` (La), `test.yml` (La)
- `laputa-systems/laputa-ui-dashboard` — `ci.yml` (Lx)
- `laputa-systems/laputa` — `ci.yml` (Lx)
- `laputa-systems/leveldb-rs` — `ci.yml` (La)
- `laputa-systems/lexopt` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/manganese` — `ci.yml` (Lx)
- `laputa-systems/mdevd-rs` — `ci.yml` (Lx)
- `laputa-systems/miniserde` — `lint.yml` (La), `test.yml` (La)
- `laputa-systems/node-build` — `ci.yml` (La), `lint.yml` (La), `release.yml` (Lx, La, M)
- `laputa-systems/oxish` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/ptytest` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/python-build` — `ci.yml` (La)
- `laputa-systems/rage` — `lint.yml` (La)
- `laputa-systems/rawzip` — `lint.yml` (La), `test.yml` (La)
- `laputa-systems/rg` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/rust-brotli` — `lint.yml` (La), `test.yml` (La)
- `laputa-systems/rust-fontconfig` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/rustix` — `ci.yml` (Lx), `lint.yml` (La)
- `laputa-systems/rustls` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/rustybench` — `ci.yml` (La, M), `lint.yml` (La)
- `laputa-systems/smolith` — `ci.yml` (Lx, La), `lint.yml` (La), `macos.yml` (M)
- `laputa-systems/srv` — `lint.yml` (La)
- `laputa-systems/stuff` — `ci-regression.yml` (La), `ci.yml` (Lx, M), `lint.yml` (La), `release.yml` (Lx)
- `laputa-systems/tm` — `lint.yml` (La)
- `laputa-systems/vault` — `ci.yml` (Lx, La), `lint.yml` (La)
- `laputa-systems/webpki` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/xsh` — `ci.yml` (La), `lint.yml` (La), `release.yml` (Lx, La, M)
- `laputa-systems/zig-build` — `ci.yml` (Lx)
- `laputa-systems/zlib-rs` — `ci.yml` (La), `lint.yml` (La)
- `laputa-systems/zstd-rs` — `ci.yml` (La), `test.yml` (La)
- `laputa-systems/zzz` — `ci.yml` (Lx), `lint.yml` (Lx), `release.yml` (Lx)
- `loc` — `ci.yml` (Lx, La, M), `lint.yml` (La), `mutation-trial.yml` (Lx, La, M)
- `lz` — `ci.yml` (Lx, La, M), `lint.yml` (La)
- `mold` — `test.yml` (Lx)
- `obscura` — `ci.yml` (M)
- `pi-build` — `ci.yml` (La), `lint.yml` (La)
- `play` — `ci.yml` (Lx), `ctrs.yml` (Lx), `macos.yml` (M)
- `pytest-parallel` — `ci.yml` (La, M), `lint.yml` (La), `release.yml` (La)
- `shadowdriver` — `ci.yml` (Lx), `lint.yml` (La)
- `shck` — `test.yml` (Lx)
- `slsk` — `ci.yml` (La), `lint.yml` (La)
- `stats` — `ci.yml` (La)
- `tansu` — `ci.yml` (Lx), `lint.yml` (La)
- `tf` — `ci.yml` (Lx, M), `lint.yml` (M)
- `toolbox` — `ci.yml` (La, M), `lint.yml` (La)
- `usr` — `ci.yml` (Lx), `pi-offline-verify.yml` (La, M), `policy.yml` (La)
- `view` — `lint.yml` (M), `test.yml` (M)
- `vpn` — `lint.yml` (Lx)

</details>

Python and XSH use sorted JSON member names for lock and receipt diagnostics.
The port no longer needs [XSH #126](https://github.com/laputa-systems/xsh/issues/126).
`make test-xsh XSH_AREA=consumer-tools` checks the opt-in CLI against the
Python oracle on the revision in `src/buildlib/xsh/runtime.lock`. It compares
exit status, stdout, stderr, installed files and modes, and selection receipts.
A loopback release server handles cold requests and is stopped for the warm
install, cached lookup, and receipt checks.

Both implementations derive HTTP error text from the response code and the
standard phrase. The loopback suite verifies that `404 Asset never published`
produces `HTTP Error 404 Not Found`. The port no longer depends on
[XSH #135](https://github.com/laputa-systems/xsh/issues/135).
Both installers use the cache lookup's executable checks on warm entries,
including restored Kache pairs and entries published by a concurrent install.

## Later

Port further buildlib surfaces only when an operational consumer needs them.
Behavioral qualification on Linux musl does not qualify its performance.
