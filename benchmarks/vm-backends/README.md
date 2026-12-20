# VM backend comparison for fleet test guests

Question: should `vm.xsh` gain a backend beyond QEMU q35 for fleet test guests?

Short answer: **not yet, but Firecracker snapshot restore is the one backend worth a
named workload's port.** On a shared host (loadavg1 5.8-8.2, with cells above 8
labeled `BUSY-HOST`) all three backends ran the same direct-boot guest and all 450
measured guests printed the validated completion marker. Firecracker cold boot and
restore beat QEMU q35 on latency, throughput, CPU and RSS; QEMU microvm lost to q35
on cold boot and added nothing that q35 plus Firecracker does not cover.
Firecracker's restore snapshot is 2.9x larger than QEMU's migration file, and
Firecracker is not QEMU: `vm.xsh` currently cannot supervise it.
See [Which fleet workload would gain](#which-fleet-workload-would-gain) and
[What `vm.xsh` would need](#what-vmxsh-would-need).

## Matched guest

One guest is used unchanged on every backend, every state and every concurrency:
1 vCPU, 256 MiB RAM, direct kernel boot of the host fleet kernel with an initramfs.

- Kernel: `/boot/vmlinuz-lts` (Alpine 7.3.10-0-lts), SHA-256
  `9c19c7d0ad43938714032751b48684d8af9346e79f57bc39d08588dbd388f625`. This is the
  candidate kernel of Laputa's direct-boot fleet guest proof
  (`laputa/tests/system/repo_snapshot_guest.xsh:1` and `trust_guest.xsh:11`), so it is
  the fleet's real kernel shape rather than a synthetic test kernel.
- Guest init: `guest/init.c`, vendored from Forge's memory-tagging research guest
  (`forge/.work/wt/mt-mte/research/memory-tagging/guest-init.c`), with one harness
  change: if `/hold` exists, PID 1 prints `GUEST-DONE` and pauses instead of powering
  off. That keeps the VMM measurable through `/proc/<pid>` until the harness stops it.
  The init still reads `tests.list`, runs the listed command with a timeout, and
  prints `RESULT <label> exit=<n> sig=<m>` and `GUEST-DONE tests=1 nonzero=0`. No new
  rootfs or distro image is built: the guest userspace is this fleet PID 1 plus one
  static workload binary.
- Workload: `guest/workload.c` is the fixed validated test in `guest/tests.list`. It
  prints `BENCH_READY`, sleeps 100 ms, hashes a generated 16 MiB buffer twice with
  FNV-1a, validates the digest against the host-computed `0x5a7c9dc5`, and prints
  `BENCH_WORK_OK hash=5a7c9dc5`. A wrong digest prints `BENCH_WORK_BAD` and exits 1.
- Initramfs: `main.xsh` compiles `guest/init.c` and `guest/workload.c` statically,
  packs them with `guest/tests.list` and `/hold` via `cpio -H newc | gzip -9`, and
  points every backend at that one file. Its SHA-256 is recorded in `results.json`
  for the run (cpio embeds file mtimes, so the hash can differ between runs; within a
  run all backends share the exact file).
- Boot arguments: QEMU `console=ttyS0 loglevel=3 rdinit=/init panic=-1`; Firecracker
  `console=ttyS0 reboot=k panic=1 pci=off rdinit=/init loglevel=3`. `-M q35,accel=kvm`
  and `-M microvm,accel=kvm`, `-cpu host`, `-smp 1`, `-m 256` for QEMU; Firecracker
  v1.19.0 with `vcpu_count=1`, `mem_size_mib=256`, `smt=false`.

Snapshot point (restore cells): after `BENCH_READY` is seen in the console and before
the workload finishes, the harness pauses the guest and saves it: QEMU via QMP
`stop` + `migrate` to a file, Firecracker via `PATCH /vm {"state":"Paused"}` +
`PUT /snapshot/create` (`Full`, one vmstate file + one memory file). Restore launches
a fresh VMM and loads that snapshot: QEMU `-incoming defer` + QMP `migrate-incoming`
+ `cont`; Firecracker `PUT /snapshot/load` (`File` mem backend, `resume_vm=true`).
Restore latency therefore covers process start, snapshot load, and the remaining
validated workload through its completion marker; cold latency covers process start,
kernel boot, and the whole validated workload through the same marker.

## What the harness measures

- `main.xsh` (XSH, using buildlib's `vm.xsh` for QEMU start/stop, console argv, and
  QMP execution; see the usage sites below) builds the guest, verifies pins, probes
  each backend twice before using it, creates and probes each snapshot, runs every
  cell, writes `results.json`, prints the table, and deletes the built initramfs and
  snapshot artifacts on success.
- Firecracker is the official static v1.19.0 release binary. Its tarball SHA-256
  `400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a` and binary SHA-256
  `2f356bb4eeb6b2a2d7985825f68d88025a15d61b3018143c641c692de9da7c7a` are pinned in
  `main.xsh`; it is downloaded into `.work/vm-bench/cache`, verified and staged at
  `.work/vm-bench/bin/firecracker`, never installed system-wide.
- Per guest, at the moment its completion marker appears: latency from VMM spawn
  (cold) or restore launch (restore) to marker; host CPU-seconds from
  `/proc/<pid>/stat` utime+stime (process leader aggregates threads); peak RSS from
  `/proc/<pid>/status` `VmHWM`; host write bytes from `/proc/<pid>/io` `wchar` (bytes
  the VMM wrote through write syscalls, including the serial console log); raw
  `write_bytes` is also kept in `results.json`.
- Per wave: throughput = validated guests x 3600 / wave wall time (launch through
  teardown of all VMMs); p50/p95 are computed over per-guest latencies within the wave.
- Per cell: 5 repetitions at concurrency 1, 2, 4 and 8; table shows median, sample
  standard deviation and min-max over the 5 repetitions (latency p50/p95, throughput,
  CPU per guest) and median for RSS and write bytes. Load average is sampled before
  and after every wave; a cell is labeled `BUSY-HOST` when any sample exceeds 8.
- Failure discipline: a backend that cannot run the matched guest after two attempts
  is reported in `backend_errors` and its cells are skipped; all other backends
  continue. The harness kills only the VMM PIDs it spawned.

## Reproduce

From the repository root, one command:

```sh
./benchmarks/vm-backends/run
```

It resolves buildlib's pinned XSH runtime from `bootstrap/xsh-runtime.lock`, executes
`benchmarks/vm-backends/main.xsh` with `XSH_MODULE_PATH=src/buildlib/xsh`, writes
`benchmarks/vm-backends/results.json`, and prints the table below. The full run took
1m55s on this host. Requirements: Linux x86-64 with `/dev/kvm`, QEMU
`qemu-system-x86_64` 11.1.4 with `q35` and `microvm`, `/boot/vmlinuz-lts` matching
the pinned SHA-256 (or set `VM_BENCH_KERNEL` to another kernel), `gcc`, `cpio`,
`gzip`, `curl`, `tar`, `sha256sum`. Flags: `--reps N`, `--backends q35,microvm,firecracker`,
`--states cold,restore`, `--concurrency 1,2,4,8`, `--timeout-ms N`, `--out PATH`,
`--work DIR`. Firecracker is downloaded and verified on first use if absent; its
binary and cached tarball remain under `.work/vm-bench`, while generated images
(initramfs, guest roots, QEMU migration files, Firecracker memory snapshots, wave
directories) are removed when the run finishes.

Host: Alpine Linux 3.25, x86-64, 32 CPUs, 60 GiB RAM, kernel 7.3.9-0-stable,
QEMU 11.1.4, Firecracker v1.19.0. The run's loadavg1 ranged from 5.78 to 8.22; the
cells whose start or end sample exceeded 8 are labeled `BUSY-HOST` in the table, and
the header carries `BUSY-HOST` because some did. Absolute numbers are still shared-
host numbers, not isolated baselines.

## Results

`results.json` holds every repetition, including all per-cell variance fields, load
averages start/end, errors and snapshot metadata. The table from the run:

```text
RESULTS (BUSY-HOST; repetitions=5, vcpus=1, memory_mib=256)
| backend | state | conc | rep | n | validated | throughput/h median ±sd [min-max] | p50 ms median ±sd [min-max] | p95 ms median ±sd [min-max] | CPU s/guest median ±sd [min-max] | peak RSS MiB median | host write B/guest median | loadavg1 min-max | host |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | --- | ---: | ---: | --- | --- |
| q35 | cold | 1 | 5 | 5 | 5/5 | 3897 ±525 [2968-4029] | 883.3 ±159.0 [863.0-1172.6] | 883.3 ±159.0 [863.0-1172.6] | 0.750 ±0.160 [0.730-1.050] | 164.9 | 1824 | 6.48-6.95 | quiet |
| q35 | cold | 2 | 5 | 10 | 10/10 | 7636 ±352 [7065-7927] | 862.3 ±43.6 [830.8-941.6] | 871.1 ±44.3 [836.9-947.6] | 0.710 ±0.054 [0.670-0.815] | 161.4 | 1764 | 6.28-6.48 | quiet |
| q35 | cold | 4 | 5 | 20 | 20/20 | 9469 ±2812 [8070-14176] | 1232.9 ±295.5 [829.8-1471.7] | 1311.7 ±320.2 [859.5-1544.6] | 1.112 ±0.291 [0.700-1.327] | 161.0 | 1698 | 6.28-7.19 | quiet |
| q35 | cold | 8 | 5 | 40 | 40/40 | 17530 ±1267 [16121-19294] | 1214.9 ±145.2 [1109.7-1469.3] | 1259.5 ±130.9 [1184.7-1508.0] | 1.064 ±0.060 [0.980-1.123] | 160.1 | 1661 | 7.19-8.22 | BUSY-HOST |
| q35 | restore | 1 | 5 | 5 | 5/5 | 4512 ±23 [4500-4559] | 767.3 ±8.3 [749.1-769.4] | 767.3 ±8.3 [749.1-769.4] | 0.180 ±0.010 [0.170-0.190] | 142.2 | 8577 | 7.96-8.22 | BUSY-HOST |
| q35 | restore | 2 | 5 | 10 | 10/10 | 8857 ±156 [8644-8994] | 740.2 ±7.0 [731.1-748.3] | 743.0 ±5.0 [739.1-751.3] | 0.135 ±0.042 [0.135-0.230] | 146.8 | 7025 | 7.48-7.96 | quiet |
| q35 | restore | 4 | 5 | 20 | 20/20 | 15624 ±500 [14928-16085] | 751.1 ±10.1 [733.1-758.0] | 752.6 ±23.7 [735.4-797.8] | 0.172 ±0.012 [0.155-0.185] | 148.2 | 7025 | 7.04-7.48 | quiet |
| q35 | restore | 8 | 5 | 40 | 40/40 | 25627 ±427 [25169-26216] | 753.2 ±3.2 [750.9-759.3] | 755.8 ±3.5 [754.5-762.0] | 0.246 ±0.015 [0.226-0.264] | 144.0 | 7023 | 6.56-7.04 | quiet |
| microvm | cold | 1 | 5 | 5 | 5/5 | 2250 ±10 [2238-2262] | 1569.5 ±7.1 [1561.1-1578.4] | 1569.5 ±7.1 [1561.1-1578.4] | 1.440 ±0.007 [1.430-1.450] | 168.5 | 1120 | 5.78-6.56 | quiet |
| microvm | cold | 2 | 5 | 10 | 10/10 | 4024 ±126 [3901-4249] | 1719.4 ±56.2 [1621.6-1773.8] | 1720.4 ±58.1 [1624.2-1783.6] | 1.590 ±0.052 [1.495-1.635] | 166.6 | 1120 | 5.78-6.12 | quiet |
| microvm | cold | 4 | 5 | 20 | 20/20 | 6916 ±332 [6295-7081] | 1899.4 ±79.7 [1849.3-2047.5] | 1916.7 ±98.2 [1880.8-2117.1] | 1.762 ±0.085 [1.713-1.922] | 164.2 | 1120 | 6.12-6.94 | quiet |
| microvm | cold | 8 | 5 | 40 | 40/40 | 11739 ±586 [11382-12586] | 1993.5 ±84.2 [1892.6-2093.3] | 2114.4 ±85.3 [2004.8-2175.5] | 1.879 ±0.075 [1.772-1.955] | 163.7 | 1120 | 6.94-8.11 | BUSY-HOST |
| microvm | restore | 1 | 5 | 5 | 5/5 | 17690 ±476 [17439-18594] | 174.9 ±2.3 [173.0-178.6] | 174.9 ±2.3 [173.0-178.6] | 0.060 ±0.005 [0.050-0.060] | 160.8 | 8521 | 8.11-8.11 | BUSY-HOST |
| microvm | restore | 2 | 5 | 10 | 10/10 | 30348 ±653 [30164-31699] | 180.0 ±2.0 [179.5-183.8] | 181.8 ±3.6 [180.2-187.5] | 0.060 ±0.003 [0.055-0.060] | 160.6 | 6973 | 8.11-8.11 | BUSY-HOST |
| microvm | restore | 4 | 5 | 20 | 20/20 | 41703 ±2282 [40111-45981] | 215.5 ±7.4 [210.0-228.3] | 241.0 ±11.1 [221.9-248.5] | 0.083 ±0.009 [0.077-0.100] | 160.1 | 7363 | 7.78-8.11 | BUSY-HOST |
| microvm | restore | 8 | 5 | 40 | 40/40 | 45088 ±2587 [40666-47119] | 342.7 ±23.8 [329.4-390.6] | 400.9 ±20.6 [386.2-430.1] | 0.185 ±0.019 [0.173-0.223] | 151.6 | 7167 | 7.78-7.78 | quiet |
| firecracker | cold | 1 | 5 | 5 | 5/5 | 9805 ±146 [9561-9868] | 346.0 ±7.0 [335.2-354.9] | 346.0 ±7.0 [335.2-354.9] | 0.230 ±0.007 [0.220-0.240] | 126.9 | 4886 | 7.55-7.78 | quiet |
| firecracker | cold | 2 | 5 | 10 | 10/10 | 17762 ±428 [17290-18428] | 344.6 ±8.5 [337.7-360.4] | 347.6 ±9.6 [339.8-365.0] | 0.230 ±0.009 [0.230-0.250] | 125.9 | 4614 | 7.55-7.55 | quiet |
| firecracker | cold | 4 | 5 | 20 | 20/20 | 30623 ±346 [30425-31312] | 363.4 ±5.6 [355.0-370.0] | 369.0 ±7.4 [357.8-378.0] | 0.247 ±0.005 [0.237-0.253] | 125.9 | 4742 | 7.55-7.67 | quiet |
| firecracker | cold | 8 | 5 | 40 | 40/40 | 38442 ±496 [37392-38608] | 478.7 ±8.0 [468.1-489.7] | 502.7 ±7.6 [490.2-505.6] | 0.354 ±0.009 [0.341-0.365] | 123.1 | 4728 | 7.67-7.67 | quiet |
| firecracker | restore | 1 | 5 | 5 | 5/5 | 18992 ±501 [17894-19125] | 169.1 ±1.5 [167.8-171.6] | 169.1 ±1.5 [167.8-171.6] | 0.060 ±0.004 [0.060-0.070] | 40.1 | 456 | 7.38-7.67 | quiet |
| firecracker | restore | 2 | 5 | 10 | 10/10 | 30923 ±1220 [29668-32605] | 171.8 ±1.2 [169.9-173.3] | 171.9 ±1.2 [170.1-173.4] | 0.065 ±0.004 [0.060-0.070] | 40.0 | 448 | 7.38-7.38 | quiet |
| firecracker | restore | 4 | 5 | 20 | 20/20 | 51985 ±1534 [50140-53791] | 173.7 ±0.9 [173.0-175.3] | 175.2 ±1.2 [173.2-176.5] | 0.065 ±0.002 [0.062-0.068] | 39.8 | 456 | 7.38-7.38 | quiet |
| firecracker | restore | 8 | 5 | 40 | 40/40 | 70342 ±2070 [67541-72871] | 181.0 ±2.0 [178.2-183.8] | 183.3 ±1.7 [182.5-186.2] | 0.068 ±0.002 [0.068-0.073] | 39.8 | 458 | 7.38-7.38 | quiet |
SNAPSHOT STORAGE (one artifact per backend, bytes; logical/allocated)
q35: state=91605983 allocated=91605983 setup_ms=1291.9
microvm: state=94137820 allocated=94137820 setup_ms=2421.5
firecracker: state=268450001 allocated=268450001 setup_ms=514.4
```

### Reading the numbers

- All 450 guests (6 backend-state combinations x 75 guests) validated the fixed
  workload digest; failure count is zero in every cell.
- **Cold boot at concurrency 1**: Firecracker p50 was 346.0 ms (9,805 guests/h),
  q35 p50 883.3 ms (3,897/h), microvm p50 1569.5 ms (2,250/h). At concurrency 8,
  Firecracker delivered 38,442 validated guests/h at p50 478.7 ms, 0.354 CPU
  s/guest, 123.1 MiB RSS and 4,728 B written/guest; q35 delivered 17,530/h at p50
  1214.9 ms, 1.064 CPU s/guest, 160.1 MiB RSS and 1,661 B/guest; microvm delivered
  11,739/h at p50 1993.5 ms, 1.879 CPU s/guest and 163.7 MiB RSS. Firecracker cold
  is ~2.5x lower p50 than q35 at c=1 and ~2.2x higher throughput at c=8; microvm cold
  was consistently slower than q35 (about 1.6-1.8x p50 and 1.8-1.9x CPU per guest).
- **Restore at concurrency 1**: Firecracker p50 was 169.1 ms (18,992/h), q35 p50
  767.3 ms (4,512/h), microvm p50 174.9 ms (17,690/h). At concurrency 8, Firecracker
  delivered 70,342 validated guests/h at p50 181.0 ms, 0.068 CPU s/guest, 39.8 MiB
  peak RSS and 458 B written/guest; q35 delivered 25,627/h at p50 753.2 ms, 0.246 CPU
  s/guest, 144.0 MiB RSS and 7,023 B/guest; microvm delivered 45,088/h at p50 342.7 ms,
  0.185 CPU s/guest and 151.6 MiB RSS. Firecracker restore is ~2.7x q35 throughput,
  ~4.2x lower p50 latency, ~3.6x lower host CPU per guest and ~3.6x lower peak RSS.
  microvm restore is close to Firecracker at c=1 but degrades faster as concurrency
  rises, and it has no RSS advantage over q35 (151.6 vs 144.0 MiB at c=8).
- **Storage amplification**: per-guest host writes are small everywhere (0.4-8.6 KB),
  dominated by serial/VMM logs. QEMU restore writes ~7-8.6 KB/guest because each guest
  has its own incoming migration file and log; Firecracker restore writes ~0.46 KB
  and shares one snapshot read-only. The dominating restore cost is the one-time
  snapshot artifact: 91.6 MB (q35), 94.1 MB (microvm), 268.5 MB (Firecracker = full
  256 MiB memory file + 14.5 KB vmstate). If a fleet snapshots many differing guests,
  Firecracker's artifact is ~2.9x larger per snapshot; if many guests restore from one
  prepared snapshot, that cost is amortized and Firecracker's smaller per-guest
  writes and RSS win.
- **Variance and load**: medians, sample sd and min-max are shown for the metrics
  derived from per-repetition cell values. Host loadavg1 ranged 5.78-8.22; six cells
  crossed 8 at some sample and are labeled `BUSY-HOST`, while the rest stayed below 8.
  The run was sequential q35 -> microvm -> firecracker; load was not constant (q35
  cold c=1 at 6.5-7.0, q35 cold c=8 at 7.2-8.2, microvm cold c=1 at 5.8-6.6,
  Firecracker at 7.4-7.8), so cross-backend differences of a few percent should not be
  read as precise. Within-cell variance is visible too: q35 cold c=4 had one fast
  repetition (throughput 14,176/h, p50 829.8 ms against 8,070/h and 1471.7 ms) giving
  sd 2812/h and 296 ms, while Firecracker restore c=8 had sd 2070/h and p50 sd 2.0 ms.
  None of these are isolated-host baselines.

## Which fleet workload would gain

Named workload: **Laputa's direct-boot guest proofs**, e.g.
`laputa/tests/system/trust_guest.xsh` (repeat boots of a kernel+initramfs guest that
runs a proof and prints a marker). Those tests boot several ephemeral guests per test
and are the shape measured here. They would gain from **Firecracker with snapshot
restore**, not from microvm: for a snapshot taken after guest init, each boot becomes
a restore, where Firecracker measured ~4.2x lower p50 latency at 8 concurrent, ~2.7x
throughput, ~3.6x lower host CPU per guest and ~3.6x lower peak RSS than QEMU q35 on
this host. Cold boot also favors Firecracker (~2.5x lower p50 at c=1 and ~2.2x q35
throughput at c=8), though restore's latency advantage is larger.

Two caveats temper that. First, QEMU microvm restore already reaches most of the
restore win without a second VMM: 175 ms p50 at c=1 against Firecracker's 169 ms
and q35's 767 ms, from a snapshot a third of Firecracker's size. It falls behind at
c=8 (343 ms against 181 ms) and keeps QEMU's RSS (about 150 MiB against 40 MiB).
So the cheaper first step for a consumer that only needs restore is microvm plus
QEMU's migration file, which `vm.xsh` can already drive. Second, the microvm cold
result is probably a configuration artifact rather than a property of microvm: the
QEMU arguments keep microvm's default legacy devices and the QEMU command line does
not pass `pci=off` as the Firecracker one does, so the guest kernel probes hardware
microvm does not have. Do not read "microvm cold boot is slower than q35" as
established until that is retested with matched boot arguments.

Reachability caveats for that workload, which the matched initramfs guest does not
have: `trust_guest.xsh` attaches a virtio-blk store and reaches a host HTTP server
through QEMU user networking (`10.0.2.2`). Firecracker supports virtio-block drives
through its API but has no built-in SLIRP/user network; reaching the host would need
a tap device and host routing configured by the consumer. A snapshot also freezes
per-guest state, so a snapshot must be taken at a reusable point (after boot/init and
before per-test state), and the guest init must hold after its marker or exit cleanly
so the supervisor owns teardown. The usr Alpine installer journey
(`usr/host/alpine/tests/vm.sh:157-176`, ~32 s install and ~12 s boot per the fleet
foundation measurements) would *not* gain meaningfully from any backend switch: the
0.3-1.3 s boot/restore differences are small against ~44 s, and the journey depends
on QEMU devices (display, FAT share, installed disk) that neither Firecracker nor
microvm provides.

## What `vm.xsh` would need

`src/buildlib/xsh/vm.xsh` was not changed by this task; the harness consumed it
where it fit (QEMU `vm.start`, `vm.stop`, `vm.console_argv`, `vm.qmp_run`,
`vm.Guest`) and worked around the gaps in `main.xsh`. To let a named consumer use
Firecracker and snapshot restore through the shared module, `vm.xsh` would need:

1. **A non-QEMU launch path.** `vm.start` requires QEMU's `-run-with
   exit-with-parent=on` and rejects `-daemonize`; Firecracker has neither. The
   supervisor needs a backend launch that starts the Firecracker process (stdout to
   `console_log`, stderr to a VMM log), waits for `--api-sock`, and stops it with
   TERM then KILL after 5 s. `vm.watch`'s log-marker scan can be reused unchanged if
   Firecracker output is redirected to the console log, as `main.xsh` does.
2. **A Firecracker API client (HTTP/1.1 over Unix socket).** The harness needed five
   calls: `PUT /boot-source` (kernel, initrd, boot args), `PUT /machine-config`
   (vCPUs, memory, smt), `PUT /actions` (`InstanceStart`), `PATCH /vm`
   (`{"state":"Paused"}`), `PUT /snapshot/create` and `PUT /snapshot/load`. A small
   `firecracker_*` API in `vm.xsh` (or a sibling module with a named consumer) would
   remove the hand-rolled HTTP framing in `main.xsh`.
3. **First-class snapshot/restore helpers for QEMU too.** QEMU needs `-incoming
   defer` on restore, `stop` + `migrate` to `file:<path>` + `query-migrate` polling on
   save, and `migrate-incoming` + `cont` on restore. `vm.qmp_run` can drive these,
   but callers must hand-roll `query-migrate` polling and `-incoming` argv; shared
   `snapshot_save`/`snapshot_restore` steps would make a consumer's code as small as
   the Firecracker path.
4. **Machine-shape selection.** No `vm.xsh` change is required for microvm itself:
   the consumer picks `-M microvm,accel=kvm` (and omits `-vga none`) in its own argv,
   which matches the foundation's "share supervision, not machine construction"
   boundary. QEMU q35 already works with `vm.start` today.
5. **Guests that hold or exit cleanly.** `vm.stop` already TERM/KILLs a QEMU guest,
   and the same contract works for Firecracker, but a guest init that powers off
   immediately after its marker (the Forge init without `/hold`) gives the harness
   nothing to sample and leaves Firecracker alive waiting to be killed. If fleet
   guests are to be measured or restarted per test, the shared contract should say
   whether the guest powers off or holds until stopped.

No new backend interface is justified yet: the named consumer would be Laputa's
direct-boot guest proof tests, and until their tap-network and per-test-state needs
are designed, adding a Firecracker abstraction to `vm.xsh` would be speculative.

## Files

- `main.xsh` — XSH harness: build/pin/probe, cold and restore waves, `/proc` metric
  sampling, variance summaries, JSON output, summary table, cleanup.
- `run` — one-command shell entry point resolving the pinned XSH runtime.
- `guest/init.c` — guest PID 1 vendored from Forge's memory-tagging guest with
  `/hold` support.
- `guest/workload.c` — fixed validated FNV-1a workload.
- `guest/tests.list` — workload entry consumed by the guest init.
- `results.json` — full output of the run above (per-repetition rows).
- `README.md` — this file.
