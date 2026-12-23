# Roadmap

This is the single plan for this repository. Current state and open work are below; deferred work is tracked in [TODO.md](../TODO.md).

## Status

**Current state: XSH is Buildlib's implementation.**
The XSH modules in `src/buildlib/xsh/` implement the shared buildlib operations, the pinned tool installer, project readiness, tasks, `release-gate`, `ci-filter` and `vm`. Consumers install the setup action with `executor: xsh` or vendor the pinned XSH module release through `bootstrap/buildlib-tasks`; `executor: python` is refused and v0.16.1 is the last release that carried it.

Verification is native: `make lint` type-checks the XSH sources with the pinned `xsht`; `make test-native` runs every native test; `make coverage` runs `xsht test --cov`; `make mutate-xsh` disables each refusal on a scratch copy and requires a native test to fail, with unreachable checks recorded in `scripts/mutate-xsh-accepted.txt`.

**Owner direction, 2026-12-17: Forge promotion is on the critical path.** Buildlib owns the pinned rustc/backend acquisition, packaging and publication boundary for the fleet Forge campaign. Consume the exact reviewed candidate, prove native acquisition and actual backend selection without target fallback, preserve independent cold codegen and warm cache evidence, and retain the pinned LLVM/reference rollback route. Promote consumer pins only on existing consumer qualification; a cache hit or fork refresh is not acceptance. Keep unrelated Buildlib/XSH correctness work moving.

Performance conclusion: native XSH readiness and installation measured on Linux x86-64 and macOS arm64 were faster than the former Python implementation on install and cached paths, near parity with Python and short of mise for small readiness graphs, and the offline mise targets were not met. Timing does not gate routine CI; CI checks correctness.

## Campaign: One C build engine

**Approved by the owner and started on 2026-12-22**, after Laputa reached SH1 and Buildlib's Python was deleted ([#145](https://github.com/laputa-systems/buildlib/pull/145)). It is phase 2 of the north star. First slice: the module and its build epoch in Buildlib, then Laputa consuming it. git-build follows. BLIB-23 in [TODO.md](../TODO.md) owns the design and acceptance.

Buildlib takes over Laputa's `pm/make.xsh`: typed compile, archive and link steps with declared inputs and outputs, compiler depfiles and command stamps. This extends Buildlib below the workflow level for C and C++ builds described as typed graphs. It doesn't parse Makefiles, and Cargo, Ninja and GN keep their own graphs. That is the scope of this campaign, not a permanent limit: Buildlib may later take over more of a large upstream's graph where that shows a clear benefit.

**A Buildlib change that can alter an artifact must change its cache key** (owner, 2026-12-22). Laputa's `BUILD_EPOCH` does this by hand beside the module it protects. Once the module is a pinned dependency, recording Buildlib's revision as provenance does not stop a stale artifact from being reused. BLIB-23 has the design.

**Nothing invalid may be published** (owner, 2026-12-23). A lock, stamp, receipt or artifact identity is checked complete in memory or in staging, then moved into place in one rename; a refusal leaves the old bytes. [#151](https://github.com/laputa-systems/buildlib/pull/151) fixed the one writer that renamed first and checked after. The other lock, receipt, release-asset and tool-install writers already check first (read 2026-12-23). Consumers do not move to a Buildlib release without that fix.

This engine is the only build graph we grow (owner, 2026-12-22); do not add a second abstraction. Keep declarative tasks apart from cacheable build actions. The task runner (`check_graph.xsh`) orders commands that inherit the environment, and its declared effects are informational, so a task result must never be cached or shared as if it were hermetic. Only an action whose inputs, outputs, command and environment are all declared and checked may be reused.

Scope is that one module and two consumers, Laputa and git-build. Laputa keeps its package graph, fingerprints, execution and Kbuild code. BLIB-23 has the steps and acceptance. Stop there if git-build does not get simpler.
