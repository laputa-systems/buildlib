# Roadmap

This is the single plan for this repository. Current state and open work are below; deferred work is tracked in [work/tickets](../work/tickets).

## Status

**Current state: XSH is Buildlib's implementation.**
The XSH modules in `src/buildlib/xsh/` implement the shared buildlib operations, the pinned tool installer, project readiness, tasks, `release-gate`, `ci-filter` and `vm`. Consumers install the setup action with `executor: xsh` or vendor the pinned XSH module release through `bootstrap/buildlib-tasks`; `executor: python` is refused and v0.16.1 is the last release that carried it.

Verification is native: `make lint` type-checks the XSH sources with the pinned `xsht`; `make test-native` runs every native test; `make coverage` runs `xsht test --cov`; `make mutate-xsh` disables each refusal on a scratch copy and requires a native test to fail, with unreachable checks recorded in `scripts/mutate-xsh-accepted.txt`.

**Owner direction, 2026-12-17: Forge promotion is on the critical path.** Buildlib owns the pinned rustc/backend acquisition, packaging and publication boundary for the fleet Forge campaign. Consume the exact reviewed candidate, prove native acquisition and actual backend selection without target fallback, preserve independent cold codegen and warm cache evidence, and retain the pinned LLVM/reference rollback route. Promote consumer pins only on existing consumer qualification; a cache hit or fork refresh is not acceptance. Keep unrelated Buildlib/XSH correctness work moving.

Performance conclusion: native XSH readiness and installation measured on Linux x86-64 and macOS arm64 were faster than the former Python implementation on install and cached paths, near parity with Python and short of mise for small readiness graphs, and the offline mise targets were not met. Timing does not gate routine CI; CI checks correctness.

## Distribution-independent environments

The [static Linux tool API](tools.md#offline-static-tools) runs installed programs
without inherited environment variables or a host PATH fallback. The first
consumer proof ran the locked fleet jaq on Alpine x86-64 twice with a separate
aarch64 output target. Run `make test-native TESTS=test_capture_static` for
the offline regressions. This does not qualify a cross build or a sandbox.

The [SDK module](tools.md#laputa-static-c-sdk) selects the published Laputa
SDK, matching loader and LLVM compiler by native Linux triple. On x86-64 and
ARM64, usr's su-exec built as a static PIE with no host PATH and matched
byte for byte between glibc Linux and Alpine on each architecture.

[BLIB-31](../work/tickets/BLIB-31.json) tracks the development root through
the Boxes default image switch. The [dev-musl producer](tools.md#offline-dev-musl-compiler-root)
assembles the pinned compiler, XSH core, epsh, Git, jaq and CA certificates offline and provides
a dispatch-only two-architecture reproducibility and immutable prerelease workflow.
On x86-64, repeated roots and OCI manifests match and Git, C, jaq and XSH run
without networking. The workflow still needs to be run after merge; ARM64
runtime qualification, published artifact consumption, Boxes workloads and
rollback checks remain open. The default image is unchanged.

Remaining acceptance work

- Prove isolation from undeclared files, host tools and network access. Test
  missing and corrupt inputs, cold acquisition and repeated offline builds with
  identical outputs and independently verified cache contents.
- Build and export deterministic root filesystems for x86_64 and aarch64
  Linux musl. Compare bytes across Alpine and glibc Linux hosts, then run the
  exported tools on each architecture. Keep Alpine supported. Native macOS
  arm64 support for this API and qualification await a connected host.

## Campaign: One C build engine

**Done on 2026-12-23.** The owner approved it on 2026-12-22 as phase 2 of the north star. The module is [`c_build.xsh`](../src/buildlib/xsh/c_build.xsh), and Laputa builds its C packages and its Linux kernel through a pinned release of it; `pm/make.xsh` is deleted ([laputa #112](https://github.com/laputa-systems/laputa/pull/112)).

git-build keeps upstream configure and make. A complete trial port of its zlib and libcurl builds passed every check with identical object files, but added 192 lines, an XSH pin and a Buildlib pin to remove 9 lines: configure still has to run, so the module only replaced the short `make` call. The trial is branch `refactor/c-engine` in git-build (574c363). Use the module where a project already describes its own compile graph, as Laputa does, not to wrap an upstream build that needs its own configure step.

The module holds what was Laputa's `pm/make.xsh`: typed compile, archive and link steps with declared inputs and outputs, compiler depfiles and command stamps. This extends Buildlib below the workflow level for C and C++ builds described as typed graphs. It doesn't parse Makefiles, and Cargo, Ninja and GN keep their own graphs. That is the scope of this campaign, not a permanent limit: Buildlib may later take over more of a large upstream's graph where that shows a clear benefit.

**A Buildlib change that can alter an artifact must change its cache key** (owner, 2026-12-22). Recording Buildlib's revision as provenance does not stop a stale artifact from being reused. `BUILD_EPOCH` in `c_build.xsh` is part of the artifact key of every Laputa package whose recipe imports the module, and `c_build_test.xsh` fails when the recorded build changes under the same epoch.

**Nothing invalid may be published** (owner, 2026-12-23). A lock, stamp, receipt or artifact identity is checked complete in memory or in staging, then moved into place in one rename; a refusal leaves the old bytes. [#151](https://github.com/laputa-systems/buildlib/pull/151) fixed the one writer that renamed first and checked after. The other lock, receipt, release-asset and tool-install writers already check first (read 2026-12-23). Consumers do not move to a Buildlib release without that fix.

This engine is the only build graph we grow (owner, 2026-12-22); do not add a second abstraction. Keep declarative tasks apart from cacheable build actions. The task runner (`check_graph.xsh`) orders commands that inherit the environment, and its declared effects are informational, so a task result must never be cached or shared as if it were hermetic. Only an action whose inputs, outputs, command and environment are all declared and checked may be reused.

Scope is that one module. Laputa keeps its package graph, fingerprints, execution and Kbuild code.

## Prebooted VM checkpoints (design note, not adopted)

[`docs/vm-checkpoints.md`](vm-checkpoints.md) is a bounded feasibility investigation of content-addressed, immutable, prebooted QEMU checkpoints for eligible integration tests, requested after the macOS 27 emulation campaign review. It changes no default: `vm.xsh` is unchanged, no store exists, and fresh-boot, installer and boot-chain tests keep their own paths. The upstream Tabphone report (1.91 s restore against 86.72 s cold boot on an M4 Max) is not reproduced; the note treats it as a hypothesis.

Probes on one Apple M5 Max under macOS 27.3.1 with QEMU 11.2.0 measured a 512 MiB, one-vCPU Alpine guest: TCG cold boot to a trivial barrier took 1558.6 ms against 351.3 ms restore from spawn (4.4x), while HVF saw no gain on that guest (276.5 ms against 274.6 ms) and the migration stream held used memory only (64.9 MiB). Disk writes are not in the migration stream, fresh qcow2 overlays over a frozen barrier disk isolate concurrent restores, and two restores shared identical RNG bytes and a stale clock, so the note requires a guest-reseed handshake before a restored test runs.

The proposed first increment is one opt-in module, `vm_checkpoint.xsh`, a directory store named by `BUILDLIB_VM_CHECKPOINT_STORE`, a SHA-256 key over kernel, generation, machine, CPU, emulator binary, guest page size, initrd, cmdline, device graph, disk bases and host compatibility, and the ten interface needs recorded by [`laputa-systems/mac#30`](https://github.com/laputa-systems/mac/pull/30). The note lists acceptance checks, refusal rules (virgl and venus until a prototype proves them, kiosk until its barrier moves), what stays fresh-boot only, and open owner inputs: whether to fund the implementation and a Laputa `run_test` opt-in, the default retention count, and whether a shared store may live under the XDG cache.
