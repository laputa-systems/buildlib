# Prebooted VM checkpoints for integration tests

This note answers one question: can Buildlib offer content-addressed, immutable, prebooted QEMU checkpoints to eligible integration tests, with an isolated writable overlay per test, without changing default test behavior? It records the investigation, the proposed design for a first implementation, the acceptance checks, and the decisions that remain with the owner. No checkpoint code is in `vm.xsh`, no store exists by default, and fresh-boot, installer and boot-chain tests keep their own paths.

The trigger is the owner's review of the macOS 27 emulation campaign. The upstream Tabphone project reports a content-addressed checkpoint restore at 1.91 s against an 86.72 s cold boot on an M4 Max. Those numbers are not reproduced here. They are a hypothesis about the gain from replacing boot and userspace initialization with a restored machine state, not a performance promise.

## What the investigation measured

The measurements below are from the `sentry` macOS host (Mac17,7, Apple M5 Max) running macOS 27.3.1 (Darwin 27.3.0 arm64, 16 KiB host pages, 18 CPUs), with QEMU 11.2.0 from Homebrew (binary SHA-256 `d4879d32c434568a096720be2120ac221df818e6e714eeae7fe816f1a3aabe6d`). The guest is a 512 MiB, one-vCPU Alpine 7.3.9-0-virt kernel (`76c75d9e…`) with an initramfs whose `/init` mounts proc, sysfs and devtmpfs, prints `BARRIER_READY`, then prints `TICK` every 200 ms. The host snapshots at that barrier with QMP `stop` and `migrate` to a file. Restore starts QEMU with `-incoming defer`, loads the file with `migrate-incoming`, then sends `cont`. These are cheap probes, not a benchmark campaign: five snapshot rounds, and restore samples that were page-cache warm unless stated.

| Accelerator | Cold boot to `BARRIER_READY`, median [min-max] | Snapshot size | Snapshot time | Restore load | Spawn to first `TICK` | `cont` to first `TICK` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| HVF, 512 MiB | 276.5 ms [266.2-300.5] | 64.9 MiB | 533.4 ms | 67.5 ms | 274.6 ms [265.9-293.4] | 102.5 ms [99.5-107.3] |
| TCG, 512 MiB | 1558.6 ms [1526.4-4515.5] | 64.7 MiB | 542.2 ms | 74.1 ms | 351.3 ms [330.9-471.7] | 158.8 ms [145.5-201.6] |

What these numbers say:

- **TCG is where a trivial guest gains.** Restore to the first guest output is 4.4x sooner than cold boot on this minimal guest (`351.3` against `1558.6` ms). The macOS 27 desktop proofs run TCG, which is why the owner's question matters for that campaign. The gain comes from skipping the kernel and init path, which is slow under TCG.
- **HVF gets no gain on a trivial guest.** Cold boot is already `276.5` ms and restore from spawn is `274.6` ms. Process start, QMP connection and memory mapping dominate once the kernel boot is short. A real guest whose userspace initialization takes seconds can still gain from restore under HVF, but that gain must be measured at the consumer's barrier.
- **The snapshot is used memory, not guest RAM.** QEMU's migration stream took 64.9 MiB for a 512 MiB guest. The earlier `benchmarks/vm-backends` shootout saw the same property: 87.7 MiB for a 256 MiB q35 guest and 833.6 MiB for a 1.5 GiB cargo guest. Firecracker saves the whole RAM size. Snapshot size, restore load and first useful command still need measuring for the 1.5 GiB and 4 GiB desktop guests.
- **Snapshot creation is not free.** It took about half a second even for this guest. A cold run that builds a checkpoint for the first time can be slower than a fresh boot; the gain comes from reused entries.

The probes also tested disk state, isolation and freshness, because a migration stream alone does not answer them:

- **Disk writes are not in the migration stream.** A guest wrote two markers to a virtio-blk overlay. Restoring the saved state over a fresh overlay backed only by the original base image did not see either marker. The disk the guest sees at the barrier is part of the checkpoint identity and must be restored beside the machine state.
- **Fresh overlays over a frozen barrier disk isolate tests.** Copying the barrier overlay to a read-only file and restoring twice, each with its own new qcow2 overlay over that frozen file, let both restores see the barrier disk markers. A write made by one restore was absent from the other's disk, and the frozen overlay was unchanged. Two concurrent restores from one entry behaved the same, at 619 and 631 ms from spawn to a serial command reply under HVF.
- **Restored guests need a freshness handshake.** Two restores from the same checkpoint produced the same `/dev/urandom` bytes (`7af29e4e6f335529` in the concurrent pair and `d8dd16163e214e4f` in the earlier pair) and a clock frozen at the snapshot moment (`NOW 1798661666` while the host was at `1798661668`). Process identity, entropy, clock and per-test writable state are not made fresh by QEMU. The fleet already requires a fresh identity, entropy, clock and network state before a restored guest runs anything, and Laputa's Firecracker restore sends a 32-byte seed for the same reason.

These probes stop at machine restore and a serial command. They do not boot a Laputa generation, start Wayland, use a virtio GPU, or take a screenshot after restore. They do not reproduce the 1.91 s and 86.72 s figures.

## Constraints the design inherits

- `vm.xsh` shares supervision, not machine construction. Consumers build their own QEMU argv. A checkpoint path must keep the consumer's argv and add only what restore needs.
- Every guest runs with `-run-with exit-with-parent=on`; a restored guest keeps the same supervision and teardown behavior as a fresh one.
- Snapshots are opt-in. A restored guest gets a fresh identity, entropy, clock and network state before any test action.
- Nothing invalid is published: an entry is checked complete in staging and moved into place by one rename. Readers verify it before use.
- Buildlib's own tests run against a fake QEMU and never boot a guest. Real migration proof belongs in the consumer on its host, as with existing VM supervision.
- A cache is transport, not authority. The checkpoint store never turns a hit into a passing test; the test's assertions run unchanged against the restored guest.
- The first Laputa consumer already has a Firecracker barrier store (`LAPUTA_FC_BARRIER_STORE`) with a SHA-256 input key, atomic directory publication, read-only entries, a per-key flock and last-use retention. The QEMU checkpoint should reuse those rules rather than invent a second lifecycle. `xvmm` shows the stricter single-file publication model; its reasoning about one publication point matters when an entry has more than one file.

## Proposed design

### Checkpoint boundary and eligibility

A checkpoint captures one machine at a barrier after full guest initialization and before per-test state. The barrier is a protocol between the consumer's guest and the host, not a fixed Buildlib marker: the guest prints a ready marker after its initialization is complete, and waits for a resume line before starting the actions a test will assert.

What belongs in the checkpoint:

- machine state at the barrier: CPU, RAM, device and interrupt state via QEMU migration;
- the writable disk state at the barrier: kernel and generation disk contents as seen through the guest's disk;
- pre-barrier console output, recorded as evidence but not replayed into the fresh console log.

What stays fresh for every test:

- a new writable qcow2 overlay over the frozen barrier disk;
- a new QEMU process, QMP socket, serial console socket and log, screenshot paths and temporary directory;
- a fresh 32-byte seed, clock reading and nonce delivered in the resume handshake, plus new machine-id, SSH host keys and any other per-boot identity the guest normally creates;
- network connections and leases, which must not cross the barrier.

Eligible tests are integration tests whose useful work happens after a single, fully initialized generation. The mac consumer's terminal and XTTY proofs are the first candidates, both 2D virtio-gpu guests. Compositor, input, graphics and userspace proofs can follow once their own barrier and freshness steps exist.

These stay on the fresh path with no checkpoint shortcut:

- fresh-boot tests and boot time measurements;
- installer and provisioning tests, including interrupted install and rollback;
- kernel, firmware, bootloader and boot-chain tests;
- upgrade, activation and recovery tests of the installed system;
- tests that change machine shape, CPU, memory, disk layout or firmware variables;
- kiosk and Workstation proofs while they use virgl, until a prototype shows that their graphics state survives save and restore and a restored screenshot is pixel-identical. Upstream virtio-gpu migration covers 2D resources and scanout; `virtio-gpu-virgl.c` registers no vmstate and the venus large-blob path adds a migration blocker. A refusal is the correct default for those paths.

A test opts in explicitly by calling the checkpoint API with its barrier and freshness hooks. A test that does not call it never consults the store. With no store configured, eligible tests still boot fresh. Each eligible proof keeps a required fresh-boot arm in CI; the checkpoint arm is added measurement and evidence, not a replacement gate.

The consumer's existing ready marker can be the barrier when the proof already waits for host input after it. The mac terminal and XTTY proofs emit `LAPUTA_TINYLAND_TERMINAL_PROOF_READY` or the profile's marker after the session is ready and then wait for host input; that is the right point. A proof whose marker follows checks the restore would skip cannot use it at that point. The kiosk proof emits its marker after keyboard, broker, application and scanner checks, so kiosk is not eligible at its current barrier; it needs a new pre-check barrier in Laputa's proof before a checkpoint can cover it.

### Identity and invalidation

One SHA-256 key names an entry. Its input is a canonical manifest whose fields cover everything that can change the saved bytes or the restored behavior:

| Field | Why it is in the key |
| --- | --- |
| checkpoint format schema | A new store format or manifest encoding invalidates old entries. |
| Buildlib module digests | Any change to `vm_checkpoint.xsh` or its `vm.xsh` dependency rebuilds once. |
| QEMU binary SHA-256 and version string | A Homebrew, apt or locally built QEMU of the same version is a different emulator; a version string alone does not distinguish them. |
| machine string and accelerator | `virt,accel=tcg,highmem=on` and `virt,accel=hvf,highmem=on` are different machines, as are q35 and microvm. |
| CPU model and configuration | `-cpu max` against `-cpu host`, plus any feature overrides. |
| vCPU count and guest RAM | Device topology and migration memory layout depend on them. |
| guest page size | The guest's `AT_PAGESZ` (4096 against 16384) changes userspace and kernel behavior; it is recorded by the consumer's proof, not inferred from the host. |
| generation identity | The Laputa `generation.json` digest together with the profile name and target, or the initramfs digest for a direct-boot proof. It names the installed system. |
| kernel and initramfs SHA-256 | Different boot inputs give different state even at the same barrier. |
| full kernel command line | A profile proof flag or console argument changes what the guest does before and after the barrier. |
| normalized QEMU argv template | The device graph: drives, GPU variant, serial, network and other devices. Per-run path tokens are placeholders, not values. |
| disk base identities | For each disk, its id, base format, base SHA-256 and size. |
| barrier and freshness protocol version | A changed marker or handshake is not compatible with an old entry. |
| host compatibility | Host CPU identity and feature flags, host kernel release, host page size and accelerator. A key names one host class, not a portable image. |

The key is the SHA-256 of the canonical JSON of these fields. Timestamps, directory paths, the person who built the entry and retention counters are not in the key. Two builds with the same inputs therefore name the same entry. A missing or unknown input is refused before any lookup or start and names the field; nothing defaults.

A manifest beside the files records the key, the full inputs, and the size and SHA-256 of every file in the entry. Lookup recomputes the key from the inputs and verifies every entry file against the manifest before offering it. A missing file, a digest mismatch, a wrong key or an absent base disk is a miss or a refusal, never a restore. A restore that fails evicts the entry so the next run builds a new one.

Because the host identity is part of the key, entries never move between hosts and live migration is out of scope. Changing kernel, generation, machine, CPU, emulator or page size produces a new key. Old entries are removed by retention, not by in-place invalidation.

### Storage format and publication

The store is a directory named by the consumer or by `BUILDLIB_VM_CHECKPOINT_STORE`. One entry is a directory named by its key:

```text
<store>/
  <key>/
    manifest.json
    vmstate
    prebarrier.log
    disk/<disk-id>.qcow2
  .staging/<random>/
  .locks/<key>
```

- `vmstate` is QEMU's migration stream, written by `migrate` to a file in staging.
- `disk/<disk-id>.qcow2` is the frozen barrier overlay for each writable disk. Its backing is the consumer's immutable base disk, bound by SHA-256 in the manifest. If the base path moved while the base bytes are unchanged, restore may copy and rebase the small barrier overlay into the run directory, never modify the published entry.
- `prebarrier.log` is the console output up to the barrier marker. Restore copies it to the run directory as evidence. The fresh console log for the restored QEMU starts empty, so no existing watcher sees old markers twice.
- `manifest.json` is canonical JSON with the key, inputs, file sizes and digests, and each disk's base identity. It contains no credentials.

Publication follows the existing rules. A builder writes everything under `<store>/.staging/<random>/`, fsyncs when the store is shared, sets files read-only, then renames the directory to `<store>/<key>`. If two builders race, the first rename wins and the loser adopts the winner's entry after verifying it. A reader holds a shared `flock` on `<store>/.locks/<key>` from lookup through its restore. A pruner takes the lock exclusively without waiting and skips busy entries. A crashed builder's staging directory is swept after an hour. A directory is used instead of a single container because qcow2 overlays need a stable backing path and QEMU writes its migration stream as its own file. A single-file container that packs all state and disks can come later if the store needs to move between hosts; that is not the first requirement.

A store entry can be read-only media. Every restore creates fresh overlay files in the run directory, removes them with the run directory, and never writes into the store.

### Disk overlays and memory

Each writable disk at restore is a flat two-level qcow2 chain:

```text
base disk (immutable, consumer-owned)
  └── barrier overlay (immutable, in the checkpoint entry)
        └── per-test overlay (fresh, run directory, deleted with the run)
```

`vm.overlay` already creates a qcow2 overlay whose base is never opened for writing; the same operation creates the per-test overlay over the frozen barrier disk. The per-test overlay is one `qemu-img create` call and costs almost nothing. Base images are not copied. The barrier overlay holds only writes the guest made before the barrier, which is small in the probe (393 KiB after boot with two 4 KiB markers) and grows with userspace state.

Memory is a full migration stream in the first version. QEMU already stores only used pages, which is why the probe's 512 MiB guest saved in 64.9 MiB. Incremental memory snapshots using dirty bitmaps, or a container that subsets RAM, are deferred until a consumer measures that full-stream restore is too slow or too large. The probe did not test memory deltas and QEMU's block dirty-bitmap support is orthogonal to migration state.

### Freshness handshake

Every eligible guest implements a small barrier protocol before its test work. The guest prints its ready marker, waits for one protocol line on the console, applies it, prints `RESUMED <nonce>`, and only then begins its normal wait for host input. The host sends the line after it resumes the machine:

```text
RESUME <64 hex chars of seed> <unix seconds> <nonce>
```

The guest applies the seed to its kernel RNG (for example by adding entropy as root), sets its clock from the supplied time or another justified source, writes a new machine-id and any SSH or session keys it generates, clears per-boot temporary state, then prints `RESUMED <nonce>`. The host requires `RESUMED` with the matching nonce within the deadline; this point is where a restore is complete for both host and timing purposes. A missing or mismatched reply is a failed restore and evicts the entry. `vm.console_send` and a socket console deliver the line; a `-serial stdio` guest cannot receive it from the supervisor, so restore requires the consumer to use `vm.console_argv` or an equivalent write channel.

The `RESUME` line is protocol, not test input. A consumer that adopts the checkpoint owns one of two ways to keep them apart: its post-barrier proof reads and consumes the `RESUME` line before it starts reading its own commands, or the checkpoint carries a separate guest channel such as a virtio-serial port for the handshake. The mac terminal and XTTY proofs currently read the console for typed input after their ready marker, so adopting the checkpoint includes that one-line protocol change in Laputa's proof. A proof that cannot be changed stays on the fresh path.

The guest hook is consumer-owned because only the guest knows how to reseed its RNG, set its clock, rewrite identity files and restart its display or service state. Buildlib owns the host side: generating the seed and timestamp, sending them, verifying the reply, and recording the handshake result in the restore evidence. A checkpoint entry does not hold credentials: the barrier is before login, passwords or test secrets, and a guest that needs a test password uses a private store deleted with the run.

The probe showed why each part is required: two restores printed the same RNG bytes and the snapshot's clock. QEMU restored a consistent machine, not a fresh identity.

### Consumer interface

A new opt-in module, `src/buildlib/xsh/vm_checkpoint.xsh`, reuses `vm.xsh` for process supervision, log watching, console I/O and QMP. `vm.xsh` keeps its current public surface and tests. The checkpoint module's first API is:

```text
type CheckpointInputs = {
  schema: Int,
  buildlib: Str,
  qemu_sha256: Str, qemu_version: Str,
  machine: Str, accelerator: Str, cpu: Str, smp: Int, memory_mib: Int,
  page_size_bytes: Int, generation: Str,
  kernel_sha256: Str, initrd_sha256: Str, cmdline: Str,
  argv: List[Str],
  disks: List[CheckpointDisk],
  barrier: Str, freshness: Str,
  host: CheckpointHost,
}

type CheckpointDisk = {id: Str, base_sha256: Str, base_format: Str, base_path: Path, size_bytes: Int}
type CheckpointHost = {cpu: Str, kernel: Str, page_size_bytes: Int}

export proc checkpoint_key(inputs: CheckpointInputs) -> Result[Str, Error]
export proc checkpoint_store() -> Result[Path?, Error]
export proc checkpoint_acquire(store: Path, inputs: CheckpointInputs)
  -> Result[CheckpointLease?, Error]
export proc checkpoint_capture(store: Path, inputs: CheckpointInputs, argv: List[Str],
  run: CheckpointRun, ready: Str, failures: List[Str], deadline: Int)
  -> Result[Checkpoint, Error]
export proc checkpoint_restore(checkpoint: Checkpoint, run: CheckpointRun, deadline: Int)
  -> Result[Restored, Error]
export proc checkpoint_publish(store: Path, stage: Path, inputs: CheckpointInputs)
  -> Result[Checkpoint, Error]
export proc checkpoint_release(lease: CheckpointLease) -> Result[Unit, Error]
```

`CheckpointRun` holds the per-run paths: run directory, QMP socket, console socket and log, screenshot directory and fresh overlays. `Restored` returns `{key, guest: vm.Guest, console_socket, qmp, prebarrier_log, resume_ms}`. The `guest` is the same `vm.Guest` that `vm.start` returns, so `vm.watch`, `vm.wait_exit`, `vm.stop`, `vm.qmp_query` and screenshot calls apply unchanged. `resume_ms` runs from process spawn to the guest's `RESUMED` line; a consumer measuring cold and restored runs uses that boundary for the restored arm and its ready marker for the cold arm. `prebarrier_log` is a copy of the entry's recorded pre-barrier console output placed in the run directory, not appended to the fresh console log. The manifest records its digest as well as its bytes, and `vm.watch` counts only the fresh log, so marker counting neither duplicates nor drops pre-barrier markers. `Checkpoint` holds the verified entry path, manifest and lease. The module also exports `checkpoint_evict` for a failed restore and `checkpoint_prune` for retention. A consumer lookup is:

1. derive `inputs`, call `checkpoint_acquire`; a hit leases and verifies an entry;
2. on a miss, call `checkpoint_capture` with the consumer's normalized argv on a fresh guest, wait for the barrier, pause, migrate, freeze the disk chain, write the manifest, and publish;
3. call `checkpoint_restore`; it creates fresh overlays from the frozen disks, substitutes the per-run placeholders, adds `-incoming defer`, starts QEMU through `vm.start`, loads state, resumes, performs the handshake and returns the guest;
4. on a refused or failed restore, evict the entry and report it. The test may then take the fresh-boot arm, which always remains available.

The argv template uses `@disk:<id>@`, `@qmp@`, `@console_socket@` and `@console_log@` placeholders in the places that differ per run. Restore refuses a template that has no placeholder for a writable disk, because it would otherwise open the immutable base or barrier disk writable. Capture substitutes concrete paths for the build run; restore substitutes fresh run paths.

The mac proofs currently go through Laputa's `system/qemu.xsh` `run_test`, which passes the whole argv with `-serial stdio` and owns a QMP input and screenshot loop. Using a checkpoint there needs a Laputa opt-in that calls `vm_checkpoint` for an eligible profile and adopts a socket console, or a v2 start and restore path in Laputa's runner. That is a canonical dependency and stays a separate integration step after this design. The mac proof's assertions still read post-restore console output and screenshots; its pre-barrier lines such as `LAPUTA_XTTY AT_PAGESZ=16384` or `AURORA_TERMINAL AT_PAGESZ=16384 sig_enforce=Y` are checked in the returned `prebarrier_log` evidence. A restored terminal proof must reproduce the existing `terminal.png` pixel digest before the checkpoint arm counts.

### Store location, lifetime and retention

`BUILDLIB_VM_CHECKPOINT_STORE` names the store directory. When it is unset, no checkpoint is read or written: every test boots fresh, matching today's behavior. A test or campaign can set a private store under `.work/tmp`; a shared campaign store lives under `${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-vm-checkpoints`, outside the repository. No checkpoint lives in `.work` as durable state and none is shipped as a release asset.

Entries contain guest RAM and disk state, so they are private to the user and host. Shared entries hold no credentials. A test that needs test passwords uses a private store and deletes it when the run ends. Files are mode 0444 after publication, directories 0555 except the store's staging and lock directories. `BUILDLIB_VM_CHECKPOINT_KEEP`, default 4, keeps that many entries by last use; every hit updates mtime, and prune skips entries with a held lease. The owner may prefer another default, a per-profile keep count or no automatic prune; that is an input below. Staging directories older than an hour are swept. An entry has no expiry date because any input change already produces a new key.

## Options compared

| Decision | Selected | Alternative | Why the alternative loses |
| --- | --- | --- | --- |
| Store format | Directory entry named by key, with manifest and separate files | Single file container, as `xvmm`'s snapshot publication | A single file gives one rename and one digest, but qcow2 overlays need a stable backing path and QEMU writes the migration stream as its own file. Packing them requires unpacking or materializing disks on every restore and a new container reader. Keep single-file as a future transport if entries must move between hosts. |
| Disk state | qcow2 backing chain: base, frozen barrier overlay, fresh per-test overlay | Copy the whole disk per checkpoint or per test | A full copy costs seconds and gigabytes. The chain is already supported by `vm.overlay`, and the probe showed the base and frozen overlay stay unchanged. |
| Memory state | Full QEMU migration stream | Incremental or dirty-bitmap memory snapshots | QEMU already stores only used pages (64.9 MiB for a 512 MiB guest). Delta memory needs device and host support the first consumer does not need yet. Measure full restore first. |
| Key | SHA-256 over canonical inputs and file digests | Version string or tick count | A version string cannot distinguish QEMU builds, kernel or generation changes, or host page sizes. Content addressing gives automatic invalidation. |
| Store root | Opt-in environment variable, unset disables | Always on under XDG cache | A default store changes behavior and leaves large guest state behind without the test asking for it. Opt-in keeps fresh boots the default. |
| Entry lifetime | Last-use retention with per-key leases | Time to live or manual cleanup only | Any input change already makes a new key; a TTL evicts entries that are still warm. Leases make pruning safe while concurrent runs hold an entry. |

## Acceptance checks for a first implementation

These are the conditions a prototype and then the production module must meet before any test uses a checkpoint in a required path.

1. **Key completeness.** The same inputs produce the same key. Changing each of kernel, generation, initrd, cmdline, page size, machine, accelerator, CPU, vCPU count, memory, each normalized argv token, GPU variant, disk base digest, QEMU binary digest and version, host CPU or host kernel, barrier or freshness protocol gives a different key. Two QEMU builds of one version hash differently.
2. **Manifest verification.** A missing, truncated, corrupted or extra file, a wrong key, or a mismatched digest makes lookup a miss or a refusal that starts no QEMU. A failed restore evicts the entry. A read-only store serves restores without a write.
3. **Publication and retention.** An interrupted build leaves no visible entry and no partial file; its staging is swept. Two builders of one key both succeed and share one entry. A shared lease prevents prune from removing an entry. Publisher and lookup concurrency, at least 8 processes with keep 1, leave no lock, staging or torn entry, matching Laputa's barrier-store test.
4. **Disk isolation.** Two concurrent restores from one entry each see the barrier disk, neither sees the other's writes, and both base and frozen barrier disk are byte-identical before and after. Each per-test overlay is created fresh and removed with the run. A writable argv without its disk placeholder is refused.
5. **Freshness.** Two restores produce different RNG output after the handshake, a clock near the host's current time, different machine-id and generated keys, and no inheritance of network connections. Missing, late or mismatched `RESUMED` fails restore and evicts. `grep` of the entry for a known test password finds nothing.
6. **No default change.** With `BUILDLIB_VM_CHECKPOINT_STORE` unset, every test boots fresh and `vm.xsh`'s existing tests are unchanged. Fresh-boot, installer and boot-chain tests never call the module or open a store. A checkpoint hit never marks a test passed without its normal assertions.
7. **Eligibility and refusal.** A guest without a barrier or freshness hook is refused. A device graph QEMU cannot migrate, including virgl and venus until proven, is refused before a store entry is written. A missing qemu migration capability or a QEMU without `exit-with-parent` is refused.
8. **Evidence.** A restored run carries `prebarrier.log` with the pre-barrier console digest from the manifest, has fresh QMP, console and screenshot paths, and its fresh console log contains no old ready marker. Its supervision matches `vm.start`: a killed supervisor leaves no QEMU running.
9. **Real guest measurement.** Paired cold and restored runs on each target host and guest profile record time to the first useful command and to completion of a real test action, with warm and cold page cache, recorded or fixed host shader and pipeline cache state, checkpoint size, creation time, host memory and PSS. Adopt only if a real task finishes sooner, including the cost of rebuilding invalidated entries, and every freshness check passes. The 1.91 s against 86.72 s figure is not accepted as evidence.
10. **Consumer proof.** The mac terminal and XTTY proofs pass with identical assertions and a pixel-identical screenshot from a restored guest. A kiosk or Workstation checkpoint is allowed only after a prototype shows virgl state survives and its screenshot matches; otherwise they remain fresh-boot only. Laputa's `run_test` uses the module through an explicit opt-in, not a changed default. The interface supports the mac scope's ten needs: a typed restore that returns `vm.Guest`, a barrier contract with no test action before it, a key whose refusal names the missing or mismatched field without silent cold fallback, per-test overlays, sockets, logs and screenshots with no writable open of checkpoint files, pre-barrier evidence, fresh guest identity, storage and retention rules, a restore label and key in receipts, a device-support statement, and an explicit restore-complete point (`RESUMED`).
11. **Native Buildlib tests.** The module has native tests with real files and fake QEMU and QMP fixtures covering keys, manifests, lock and publish races, prune, refusal paths, argparse placeholders and freshness verification. `make mutate-xsh` kills each refusal in a native test. No Buildlib CI job boots a guest; real migration evidence lives in the consumer.
12. **Scope.** No new service, scheduler, repository or release asset. The first implementation changes one new XSH module, its native tests, this design note and its roadmap entry. If the module needs compiled code, guest images or guest-booting CI, the existing Buildlib-to-`laputa-systems/vm` boundary applies.

## What was not proven

- The Tabphone numbers were not reproduced on this host, and this minimal guest is not a Laputa desktop. The 4.4x TCG result is cold boot to a trivial barrier; the desktop session still has to be measured at its own barrier.
- The probe used 512 MiB and one vCPU with no GPU and no firmware. The 1.5 GiB terminal and XTTY guests, the 4 GiB Workstation guest, UEFI firmware variables and the QMP input and screenshot loops were not exercised.
- 2D virtio-gpu migration, virgl migration, venus migration blockers and screenshot equality after restore were not tested. The refusal rule in the design is a precaution from their QEMU properties, not a measured result.
- Linux KVM was not tested here. The earlier `benchmarks/vm-backends` shootout measured q35 and Firecracker restore on Linux; a KVM checkpoint prototype still needs its own paired runs.
- Concurrent restores were tested at two guests, not at high fan-out. Cold-page-cache restore, PSS, memory pressure and disk growth were not measured.
- No checkpoint code, module, API or store exists yet. This note proposes them; it does not commit to production integration.

## Reproduce the probes

The probe used a downloaded Alpine aarch64 kernel and minirootfs and a Python standard-library QMP client. It needs `qemu-system-aarch64`, `qemu-img`, `python3`, `curl`, `cpio`, `gzip` and `tar`. No files were added to the repository by these runs.

```sh
mkdir -p .work/tmp/vmck && cd .work/tmp/vmck
curl -sS -o kernel.img \
  https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/netboot/vmlinuz-virt
curl -sS -o minirootfs.tar.gz \
  https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/alpine-minirootfs-3.25.1-aarch64.tar.gz
sha256sum kernel.img minirootfs.tar.gz
# 76c75d9e2f489ff3616ab70108891d4a5966e5dd96065a4bd17f0738c213e85a  kernel.img
# ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964  minirootfs.tar.gz
mkdir rootfs && tar -xzf minirootfs.tar.gz -C rootfs
```

Write `rootfs/init` as a PID 1 script that mounts proc, sysfs and devtmpfs, prints `BARRIER_READY`, and loops printing `TICK`. Pack it with `find . -print | cpio -o -H newc --quiet | gzip -1 > initramfs.gz`. Start QEMU with `-M virt,accel=hvf,highmem=on` or `accel=tcg`, `-cpu host` or `max`, `-smp 1 -m 512`, `-nographic -no-reboot -nodefaults`, a file serial console, a QMP Unix socket, `-kernel kernel.img -initrd initramfs.gz -append 'console=ttyAMA0 rdinit=/init panic=-1'`. Measure the time from process spawn to `BARRIER_READY`; issue QMP `stop`, then `migrate` to `file:<state>` and poll `query-migrate` until completed; issue `quit`. For restore, add `-incoming defer`, connect QMP, issue `migrate-incoming` with the same URI, poll `query-migrate`, issue `cont`, and measure to the first `TICK`.

The disk and freshness probes add a virtio-blk device whose overlay backs a 64 MiB raw base, write two 4 KiB markers from the guest before the barrier, and verify the same four points by creating a fresh qcow2 overlay over either the base or a copied read-only barrier overlay. The probe scripts used for these runs lived only under `.work/tmp/vmck`; they are not part of this change.
