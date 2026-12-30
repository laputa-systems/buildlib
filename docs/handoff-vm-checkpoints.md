# Handoff: prebooted VM checkpoints design

Wind-down record from the VM checkpoints investigation, 2026-12-30 23:15Z. This is the durable continuation note for the owner and the next thread.

- **Integration checkout:** `/Users/josh/repos/laputa-systems/buildlib`, `main` at `e5200e7` before this handoff commit. The local `main` is fast-forwarded to `origin/main`.
- **Delivered PR:** [`laputa-systems/buildlib#204`](https://github.com/laputa-systems/buildlib/pull/204), `docs(vm): design note for prebooted VM checkpoints`, branch `docs/vm-checkpoints`, head `c8e526a6b89858e7180be80ce11b5efe15242311`, MERGEABLE and CLEAN with 23 of 23 checks passed. It is left open for the owner. It adds `docs/vm-checkpoints.md` and a roadmap entry; no code, store or default behavior changes, and `vm.xsh` is untouched.
- **Worktree:** `.work/wt/vm-checkpoints` (branch `docs/vm-checkpoints`) is kept because `worktree-retire` refuses to retire a branch that is not merged into `main`. Retire it after #204 merges, from the main checkout: `worktree-retire .work/wt/vm-checkpoints --into main`.
- **Probe scratch:** `.work/tmp/vmck` (503 MiB on sentry) was deleted during this wind-down; the measurements, inputs and reproduction steps are preserved in `docs/vm-checkpoints.md` under "What the investigation measured" and "Reproduce the probes". Nothing from this thread is on m1-max or threadripper.

## What was delivered

`docs/vm-checkpoints.md` is a bounded feasibility investigation and design note for content-addressed, immutable, prebooted QEMU checkpoints for eligible integration tests. It covers:

- Bar permit boundary and eligibility: eligible tests opt in with a barrier after full guest initialization and a freshness handshake; fresh-boot, installer, boot-chain, upgrade and recovery tests stay fresh-only. Virgl and venus guests, and kiosk at its current ready marker, are refused or fresh-only until prototyped.
- Identity: one SHA-256 key over kernel, initrd, generation and profile, cmdline, machine and accelerator, CPU, vCPU and RAM, guest page size, emulator binary SHA-256 and version, normalized device argv, disk bases, checkpoint format and Buildlib revision, host compatibility, and barrier and freshness versions. Missing or unknown input refuses and names the field.
- Storage: `<store>/<key>/` with `manifest.json`, `vmstate`, frozen barrier qcow2 per disk and `prebarrier.log`; staging plus one rename, read-only entries, a shared `flock` per key for lookups and restores, exclusive non-blocking for prune, and last-use retention.
- Disk isolation: base disk, frozen barrier overlay, fresh per-test overlay; restore never writes into the store.
- Freshness: `RESUME <seed> <unix seconds> <nonce>` after `cont`, guest applies seed and clock, writes new identity, then `RESUMED <nonce>`; this is the restore-complete point.
- Host interface in `vm_checkpoint.xsh`: `checkpoint_key`, `checkpoint_store`, `checkpoint_acquire`, `checkpoint_capture`, `checkpoint_restore` returning `Restored {key, guest: vm.Guest, console_socket, qmp, prebarrier_log, resume_ms}`, `checkpoint_publish`, `checkpoint_evict`, `checkpoint_release`, `checkpoint_prune`; store named by `BUILDLIB_VM_CHECKPOINT_STORE` (unset means no lookup and fresh boot only).
- Twelve acceptance checks and a list of what was not proven.

Key probe results on the `sentry` Mac (Mac17,7 Apple M5 Max, macOS 27.3.1, QEMU 11.2.0, 512 MiB one-vCPU Alpine guest):

- TCG cold boot to the barrier was 1558.6 ms against 351.3 ms restore from spawn (4.4x). HVF was 276.5 ms against 274.6 ms (no gain on a trivial guest). The migration stream held 64.9 MiB of used pages.
- Disk writes are not in the migration stream; fresh overlays over the frozen barrier disk isolated two concurrent restores.
- Two restores produced identical RNG bytes and a stale clock, so the guest handshake is mandatory. Tabphone's 1.91 s against 86.72 s is treated as an upstream hypothesis, not reproduced.

## What remains

1. **Owner decisions:** whether to fund implementation of `vm_checkpoint.xsh` and its native fake-QEMU tests; whether Laputa's `system/qemu.xsh run_test` opts into restore; the default `BUILDLIB_VM_CHECKPOINT_KEEP` (proposed 4) and whether a shared store may default under `${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-vm-checkpoints`; whether to prototype virgl and kiosk now or keep them fresh-boot only.
2. **Buildlib implementation:** new opt-in `src/buildlib/xsh/vm_checkpoint.xsh` with native tests against fake QEMU and QMP fixtures, `make lint`, `make test-native`, `make mutate-xsh` coverage, and no guest-booting CI. The twelve acceptance checks in `docs/vm-checkpoints.md` are the definition of done. Deferred work is tracked as `work/tickets/BLIB-30.json`.
3. **Laputa opt-in:** `system/qemu.xsh run_test` must call the module for an eligible profile and use a socket console for the `RESUME` line; the current `-serial stdio` loop cannot receive it. The proof must consume the protocol line before reading test input, or carry the handshake on a separate virtio-serial port.
4. **mac consumer:** terminal and XTTY (2D virtio-gpu) prototype first; Workstation and kiosk only after a virgl restore prototype, otherwise record the refusal. Inputs and needs are in [`laputa-systems/mac#30`](https://github.com/laputa-systems/mac/pull/30) (`docs/vm-checkpoints.md`). Restored runs must match cold runs and the terminal screenshot digest before the checkpoint arm counts; a required fresh-boot arm stays.
5. **Measurements:** paired cold and restored runs on sentry and threadripper at each profile's barrier with warm and cold page cache and recorded host shader and pipeline cache state, before any adoption outside an opted-in prototype.

## How to resume

1. Merge #204 (`docs/vm-checkpoints.md` and the roadmap entry land on `main`), then from the main checkout retire the merged lane: `worktree-retire .work/wt/vm-checkpoints --into main`.
2. Read `docs/vm-checkpoints.md` and open `work/tickets/BLIB-30.json` with `todo show BLIB-30`.
3. Create a new worktree under `.work/wt/<name>` with `create_worktree`, implement `vm_checkpoint.xsh` against the interface and acceptance checks, and keep `vm.xsh` and every default path unchanged.
4. Coordinate the Laputa `run_test` opt-in in `laputa-systems/laputa` and the mac prototype in `laputa-systems/mac#30`; use sentry or threadripper for any guest work, never m1-max.
5. For measurement details, the surviving design note carries the inputs, hashes and reproduction commands; `.work/tmp/vmck` no longer exists and can be recreated from that section if needed.
