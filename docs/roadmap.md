# Roadmap

This is the single plan for this repository. Current state and open work are below; deferred work is tracked in [TODO.md](../TODO.md).

## Status

**Current state: XSH is Buildlib's implementation.**
The XSH modules in `src/buildlib/xsh/` implement the shared buildlib operations, the pinned tool installer, project readiness, tasks, `release-gate`, `ci-filter` and `vm`. Consumers install the setup action with `executor: xsh` or vendor the pinned XSH module release through `bootstrap/buildlib-tasks`; `executor: python` is refused and v0.16.1 is the last release that carried it.

Verification is native: `make lint` type-checks the XSH sources with the pinned `xsht`; `make test-native` runs every native test; `make coverage` runs `xsht test --cov`; `make mutate-xsh` disables each refusal on a scratch copy and requires a native test to fail, with unreachable checks recorded in `scripts/mutate-xsh-accepted.txt`.

**Owner direction, 2026-12-17: Forge promotion is on the critical path.** Buildlib owns the pinned rustc/backend acquisition, packaging and publication boundary for the fleet Forge campaign. Consume the exact reviewed candidate, prove native acquisition and actual backend selection without target fallback, preserve independent cold codegen and warm cache evidence, and retain the pinned LLVM/reference rollback route. Promote consumer pins only on existing consumer qualification; a cache hit or fork refresh is not acceptance. Keep unrelated Buildlib/XSH correctness work moving.

Performance conclusion: native XSH readiness and installation measured on Linux x86-64 and macOS arm64 were faster than the former Python implementation on install and cached paths, near parity with Python and short of mise for small readiness graphs, and the offline mise targets were not met. Timing does not gate routine CI; CI checks correctness.

## Queued campaign: Opt-in Penryn artifact profile

**Owner direction, 2026-12-24:** support the ThinkPad X200 (Core 2 Duo P8600, Penryn) as the oldest x86-64 hardware in scope without slowing the modern fleet. Linux musl remains the ABI. Penryn is the qualification floor, not a promise to support every x86-64-v1 processor. Existing standard targets, optimization flags, releases, pins, cache behavior and routine CI stay unchanged. Bun and OpenCode (including custom JavaScriptCore builds) are explicitly out of scope.

1. **CPU-0 — Contract first.** Record the actual flags of representative current producers and freeze the existing standard profile per producer; do not silently homogenize them. Amend Stuff's build-repository contract before changing shared lock or manifest schemas. Define an explicit opt-in `penryn` CPU profile separate from the target triple; use compiler-appropriate Penryn/Core 2 flags or a more portable target, never SSE4.2, POPCNT, AVX or newer unguarded instructions. Do not introduce a new default or a mandatory native profile.
2. **CPU-1 — Identity and cache.** Extend existing target, release, lock and build-action identity mechanisms only where needed. The normalized profile, effective flags and toolchain inputs must distinguish incompatible artifacts and cache keys (including kache); existing standard names and locks remain valid and unambiguous. Validate before publication and preserve atomic rollback. Use feature requirements rather than CPU brand strings for compatibility decisions. Do not grow a second build graph or packaging system.
3. **CPU-2 — Two real consumers.** Qualify a Penryn XSH bootstrap artifact and one small native tool required by usr, using existing producer workflows and pinned inputs; only generalize shared APIs after both demonstrate the need. Build on a modern host, never require the X200 to compile the toolchain. Expand only to tools that block the scoped usr journey, in order of dependency.
4. **CPU-3 — Qualification and handoff.** Add on-demand release smoke tests under a restricted QEMU Penryn CPU model (no host CPU passthrough) and confirm the final bootstrap/tool journey on the physical P8600. Negative tests cover incompatible or unknown feature requirements, wrong-profile selection, cache separation, digest failures and preservation of the previously selected artifact. Pin the reviewed outputs for usr's [consumer campaign](https://github.com/joshuarli/usr/blob/main/docs/roadmap.md#queued-campaign-x200-compatibility). Keep legacy builds opt-in, cached and reused, not an unconditional release matrix expansion.

Acceptance: the pinned legacy artifacts run on the P8600 without SIGILL; the standard profile retains its existing compiler flags and artifact selection; the normal CI/release matrix does not grow. Compare representative standard artifacts under identical inputs and verify no performance-affecting compiler or runtime changes were introduced. If a standard artifact changes, explain and independently qualify it before promotion. No broad legacy rebuild or performance hillclimb; correctness and the end-to-end consumer journey first.

## Campaign: One C build engine

**Done on 2026-12-23.** The owner approved it on 2026-12-22 as phase 2 of the north star. The module is [`c_build.xsh`](../src/buildlib/xsh/c_build.xsh), and Laputa builds its C packages and its Linux kernel through a pinned release of it; `pm/make.xsh` is deleted ([laputa #112](https://github.com/laputa-systems/laputa/pull/112)).

git-build keeps upstream configure and make. A complete trial port of its zlib and libcurl builds passed every check with identical object files, but added 192 lines, an XSH pin and a Buildlib pin to remove 9 lines: configure still has to run, so the module only replaced the short `make` call. The trial is branch `refactor/c-engine` in git-build (574c363). Use the module where a project already describes its own compile graph, as Laputa does, not to wrap an upstream build that needs its own configure step.

The module holds what was Laputa's `pm/make.xsh`: typed compile, archive and link steps with declared inputs and outputs, compiler depfiles and command stamps. This extends Buildlib below the workflow level for C and C++ builds described as typed graphs. It doesn't parse Makefiles, and Cargo, Ninja and GN keep their own graphs. That is the scope of this campaign, not a permanent limit: Buildlib may later take over more of a large upstream's graph where that shows a clear benefit.

**A Buildlib change that can alter an artifact must change its cache key** (owner, 2026-12-22). Recording Buildlib's revision as provenance does not stop a stale artifact from being reused. `BUILD_EPOCH` in `c_build.xsh` is part of the artifact key of every Laputa package whose recipe imports the module, and `c_build_test.xsh` fails when the recorded build changes under the same epoch.

**Nothing invalid may be published** (owner, 2026-12-23). A lock, stamp, receipt or artifact identity is checked complete in memory or in staging, then moved into place in one rename; a refusal leaves the old bytes. [#151](https://github.com/laputa-systems/buildlib/pull/151) fixed the one writer that renamed first and checked after. The other lock, receipt, release-asset and tool-install writers already check first (read 2026-12-23). Consumers do not move to a Buildlib release without that fix.

This engine is the only build graph we grow (owner, 2026-12-22); do not add a second abstraction. Keep declarative tasks apart from cacheable build actions. The task runner (`check_graph.xsh`) orders commands that inherit the environment, and its declared effects are informational, so a task result must never be cached or shared as if it were hermetic. Only an action whose inputs, outputs, command and environment are all declared and checked may be reused.

Scope is that one module. Laputa keeps its package graph, fingerprints, execution and Kbuild code.
