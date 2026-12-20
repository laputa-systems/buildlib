# VM backend comparison for fleet test guests

Question: should `vm.xsh` gain a backend beyond QEMU q35 for fleet test guests?

The benchmark harness here is **schema 2**, which fixes the methodology issues
in the first version merged in #132: a reusable guest barrier before any
workload, matched lightweight QEMU microvm configuration, counterbalanced
seeded rounds, a warm/cold page-cache dimension, unprivileged page-cache
residency probes, PSS plus VmHWM plus host MemAvailable sampling, split
VMM/helper/supervisor CPU accounting, a concurrency resource budget, and
dispatch-selected validated workloads. The private QMP client was removed in
favor of `vm.qmp_query`.

`results.json` is still the **previous-method (schema 1)** output from #132 and
is kept only for historical reference; its numbers are not comparable with
schema 2 and are marked as previous method below. No new busy-host
`results.json` was committed. A schema 2 smoke run on a busy shared host
validated all backends, states, cache dimensions, workloads and concurrency 1/2
(72 cells, 108 guests, zero failures); it is a harness validation, not a new
performance baseline.

## Matched guest

One guest is used unchanged on every backend, state, cache state, workload and
concurrency: 1 vCPU, 256 MiB RAM, direct kernel boot of the host fleet kernel
with an initramfs.

- Kernel: `/boot/vmlinuz-lts` (Alpine 7.3.10-0-lts), SHA-256
  `9c19c7d0ad43938714032751b48684d8af9346e79f57bc39d08588dbd388f625`. The harness
  stages a byte-identical owned copy under the work directory so the
  unprivileged cold-cache step can evict it.
- Guest init: `guest/init.c` is a minimal PID 1. It mounts proc/sys/dev/tmpfs,
  prints `GUEST-START` and the kernel version/CPU line for diagnostics, then
  prints **`BENCH_READY`** and blocks reading one command line from the serial
  console. No workload runs before that barrier. On `RUN <workload>` it runs
  `/bin/workload <workload>` as a child, prints `RESULT <workload> exit=<n>
  sig=<m>` and `GUEST-DONE tests=1 nonzero=<n>`, and then pauses if `/hold`
  exists (the image includes `/hold`) so the harness can sample `/proc/<pid>`
  before stopping the VMM. There is no shell and no rootfs image build.
- Workloads: `guest/workload.c` contains three workloads selectable at
  dispatch. Each validates its own fixed result and prints
  `BENCH_WORK_OK id=<name> ...` on success or `BENCH_WORK_BAD ...` and exits 1
  on failure:
  - `fnv`: generate a 16 MiB buffer, hash it twice with FNV-1a, expect
    `hash=5a7c9dc5`.
  - `metadata`: create 512 small files on tmpfs, stat/rename/read/hash/unlink
    them, expect `files=512 bytes=8192 hash=541b2645`.
  - `ipc`: run a 4096-message Unix socketpair ping-pong between parent and
    child, expect `messages=4096 checksum=136f6dc5`.
  - `compile` is accepted as a selector but is **not included**: no static
    compiler is cheap enough to put in the initramfs, so every run records it
    in `workloads_not_included` with that reason.
  The harness only counts a guest as validated when its exact expected marker
  and `GUEST-DONE tests=1 nonzero=0` both appear. `BENCH_WORK_BAD`, kernel
  panic, nonzero `GUEST-DONE`, timeout or early VMM exit are failures.
- Initramfs: `main.xsh` compiles `guest/init.c` and `guest/workload.c`
  statically with `gcc -static -O2 -Wall -Wextra`, writes `/hold`, and packs
  them with `cpio -H newc --quiet | gzip -9`; every backend and cell in a run
  uses that exact file. Its SHA-256 is recorded in `results.json` (cpio embeds
  file mtimes, so it can differ between runs).
- Kernel arguments: identical on all three backends:
  `console=ttyS0 loglevel=3 rdinit=/init panic=-1 pci=off`. Each backend's
  exact arguments are recorded in `results.json` under `boot_args_by_backend`
  and `backend_configs`.

### Backend machine shapes and exact argv

- **QEMU q35**: `-M q35,accel=kvm -cpu host -smp 1 -m 256 -kernel <staged>
  -initrd <initramfs> -append <boot args> -nodefaults -no-reboot -nographic
  -qmp unix:<cell>/q.sock,server=on,wait=off -vga none -chardev
  socket,id=vmconsole,path=<cell>/c.sock,server=on,wait=off,logfile=<cell>/console.log,logappend=on
  -serial chardev:vmconsole -run-with exit-with-parent=on`. `vm.start` appends
  `-run-with exit-with-parent=on`; restore adds `-incoming defer` before that
  suffix. Per-wave `<cell>` is a short path under `.work/tmp/vb/<run-id>/`
  so Unix socket paths stay below the platform limit; `backend_configs`
  records the sample path template.
- **QEMU microvm**: same common argv as q35 except no `-vga none` (microvm has
  no VGA) and the machine is
  `-M microvm,accel=kvm,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=on,acpi=off`.
  On QEMU 11.1.4, `x-option-roms=off` alone leaves SeaBIOS unable to find the
  direct-boot kernel (no bootable device); `acpi=off` selects the working
  direct-boot path on this machine while keeping legacy option ROMs/PIT/PIC/RTC
  off. This is recorded in `backend_configs` and is the reason microvm argv
  differs from the minimal suggested flags.
- **Firecracker**: official static v1.19.0 release binary, launched with
  `<firecracker> --api-sock <cell>/a.sock --log-path <cell>/vmm.log --level
  Warning`; stdin is a FIFO used as the serial console input and stdout is
  `<cell>/console.log`. Boot is configured over the API with
  `PUT /boot-source` (kernel, initrd, identical boot args) and
  `PUT /machine-config` (`vcpu_count=1`, `mem_size_mib=256`, `smt=false`),
  then `PUT /actions {"action_type":"InstanceStart"}`. Restore uses
  `PUT /snapshot/load` with `backend_type=File`, `resume_vm=true`.
  Tarball SHA-256
  `400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a` and
  binary SHA-256
  `2f356bb4eeb6b2a2d7985825f68d88025a15d61b3018143c641c692de9da7c7a` are pinned
  in `main.xsh`; the binary is cached under `.work/vm-bench/bin/firecracker`.

## Barrier and snapshot point

1. Every guest prints `BENCH_READY` from PID 1 and blocks reading the serial
   console before any workload starts.
2. Restore snapshots are taken **at that barrier**: the harness waits for
   `BENCH_READY` in the guest console, pauses the guest (QEMU
   `stop`; Firecracker `PATCH /vm {"state":"Paused"}`), verifies `GUEST-DONE`
   has not appeared, and saves it (QEMU `migrate` to `file:<state>` with
   `query-migrate` polled through `vm.qmp_query`; Firecracker
   `PUT /snapshot/create` Full with one vmstate file and one memory file).
3. **Cold** waves launch a fresh VMM, wait for every guest's `BENCH_READY`,
   and then send `RUN <workload>` to each guest's serial console.
4. **Restore** waves launch a fresh VMM (`-incoming defer` for QEMU), load the
   snapshot, resume it (QEMU `migrate-incoming` + `cont`; Firecracker
   `snapshot/load` with `resume_vm=true`), and then dispatch `RUN <workload>`
   only after the barrier is resumed. No workload byte is executed before
   dispatch in either state.
5. `barrier->dispatch` is measured separately per guest: from the barrier time
   (cold: when `BENCH_READY` is observed in the serial log, polled every 2 ms;
   restore: when the resume call returns) to completion of the `RUN` write to
   the serial console. At concurrency > 1 the harness dispatches after all
   guests reach the barrier/resume and writes sequentially, so an early guest's
   barrier->dispatch includes coordination and peer-skew time. Table shows p50
   per wave; JSON keeps per-repetition p50 and max.
6. Guest latency is spawn -> validated completion marker, so cold latency
   covers spawn, kernel boot, barrier, dispatch and workload; restore latency
   covers spawn, snapshot load/resume, dispatch and workload.

## What the harness measures

- **Page-cache dimension (`warm` / `cold`)**: `cachectl.c` is compiled into
  `<work>/bin/cachectl` and provides unprivileged `resident` (mmap + mincore),
  `warm` (full read) and `evict` (fsync + `posix_fadvise(POSIX_FADV_DONTNEED)`)
  operations. Input files are the staged kernel, initramfs, and for restore the
  snapshot state/memory files. `warm` warms them; `cold` evicts those specific
  files and then probes them again (no root, no global drop_caches). If any
  eviction fails or leaves nonzero residency, the wave records
  `cache_effective: "warm-only"` with the reason in `cache_detail`; otherwise
  `cold`. Per-repetition `cache_before` and `cache_after` hold size and
  resident bytes for kernel, initramfs and snapshot. Cold prep happens once per
  wave, so at concurrency > 1 the concurrent guests share one cold input wave.
- **Memory**: per VMM process at the completion marker, `PSS` from
  `/proc/<pid>/smaps_rollup`, `VmHWM` from `/proc/<pid>/status`, and host write
  counters (`wchar`, `write_bytes`) from `/proc/<pid>/io`. Per wave, host
  `MemAvailable` is sampled before launch, after activation, after barriers,
  every 10 ms while waiting for completion, and after teardown; the reported
  peak is the lowest sampled `MemAvailable` (peak pressure). Both raw
  `write_bytes_per_guest` (from `wchar`) and `write_disk_bytes_per_guest`
  (from `write_bytes`) stay in JSON.
- **CPU**: sampled from the VMM process `/proc/<pid>/stat` (leader aggregates
  threads) while the VMM is alive:
  - `vmm_cpu_seconds`: VMM self user+system ticks (`VMM CPU s/guest`),
    reported separately from all helpers and harness work;
  - `helper_cpu_seconds`: VMM child ticks plus live descendants' self+child
    ticks (QEMU/Firecracker normally start no helper processes, so this was
    `0.000` in smoke);
  - `supervisor_cpu_seconds`: the XSH harness process self ticks sampled from
    before launch through VMM teardown (not cache prep/probe subprocesses);
  - `total_cpu_seconds_per_guest`: sum of the three divided by completed
    guests. Table shows the three components and total separately; medians over
    repetitions.
- **Wave/cell aggregation**: throughput = completed guests x 3600 / wave wall
  time (launch through teardown); p50/p95 are over guest latencies within a
  wave; table shows median, sample standard deviation and min-max across
  repetitions for throughput/latency/CPU/memory, and medians for memory
  available and cache residency. Load average is sampled before and after
  every wave; a cell is labeled `BUSY-HOST` when any sample exceeds 8.0.
- **Order**: each cell (state x cache x workload x concurrency) shuffles the
  participating backend list with a recorded `order_seed` plus cell index
  (Fisher-Yates), then rotates the base order by repetition so every backend
  occupies every position across repetitions (counterbalanced, seeded rounds;
  no sequential backend blocks). Every row records `order_seed`,
  `round_order`, and `order_position`.
- **Concurrency budget**: default concurrency flags are `1,2,4,8,16,32`.
  Before each cell the harness checks `MemAvailable >= 1.5 * concurrency *
  256 MiB` and `nproc >= concurrency`. If the budget fails, that cell is
  skipped for all participating backends and recorded in `skipped_cells` (and
  printed as `SKIPPED ...`) with the reason, measured MemAvailable, nproc and
  required bytes; other cells continue.
- **QMP**: the private QMP framing client from #132
  (`qmp_send_bytes/qmp_send_line/qmp_read_line/qmp_call`, `QmpFrame`) is
  deleted. `query-migrate` polling uses `vm.qmp_query`; mutations use public
  `vm.qmp_run` (`stop`, `migrate`, `migrate-incoming`, `cont`).
- **Failure discipline**: a backend that cannot run the matched guest after
  two attempts is reported in `backend_errors` and its cells are skipped; all
  other backends continue. Harness-created runtime, guest, snapshot and image
  artifacts are deleted on success; the Firecracker binary/tarball cache and
  the compiled `cachectl` helper remain under the work directory. The harness
  kills only VMM PIDs it spawned.

## Reproduce

From the repository root:

```sh
./benchmarks/vm-backends/run
```

It resolves buildlib's pinned XSH runtime from `bootstrap/xsh-runtime.lock`,
exports `XSH_MODULE_PATH=src/buildlib/xsh`, and runs `benchmarks/vm-backends/main.xsh`
from the repository root so relative defaults (`benchmarks/vm-backends/results.json`,
`.work/vm-bench`, runtime sockets under `.work/tmp/vb`) resolve against the
checkout. Requirements: Linux x86-64 with `/dev/kvm`, QEMU
`qemu-system-x86_64` 11.1.4 with `q35` and `microvm`, `/boot/vmlinuz-lts`
matching the pinned SHA-256 (or set `VM_BENCH_KERNEL` to another kernel),
`gcc`, `cpio`, `gzip`, `tar`, `curl`, `sh`. Flags: `--reps N`,
`--backends q35,microvm,firecracker`, `--states cold,restore`,
`--cache warm,cold`, `--workloads fnv,metadata,ipc,compile`,
`--concurrency 1,2,...`, `--seed N`, `--timeout-ms N`, `--out PATH`,
`--work DIR`. Default flags run 5 repetitions at concurrency 1,2,4,8,16,32 over
all backends/states/cache dimensions and the three runnable workloads (compile
is always recorded as not included); use narrower flags for smoke runs. The
default full run is much larger than #132's schema 1 run because the cache
dimension, 16/32 concurrency and workload dimension were added.

Smoke validation used (on a busy shared host; not committed as results):

```sh
./benchmarks/vm-backends/run --reps 1 \
  --backends q35,microvm,firecracker --states cold,restore \
  --cache warm,cold --workloads fnv,metadata,ipc,compile \
  --concurrency 1,2 --seed 20261220 \
  --out .work/tmp/smoke-full.json --work .work/tmp/vm-bench
```

It produced 72 cells, 108 validated guests, 0 failures, `backend_errors: []`,
`cache_effective: cold` for every cold-cache cell, `cache_effective: warm` for
every warm-cache cell, and `compile` recorded in `workloads_not_included`.
The run's loadavg1 was ~6.8-9.0 (`BUSY-HOST` on some cells); it validates the
harness/markers, not comparative performance. A budget-skip check with
`--concurrency 64` (above host nproc 32) recorded
`skipped_cells[0].reason="nproc 32 < concurrency 64"` and wrote no cells.

## Previous method results (schema 1, historical)

> **Previous method (schema 1, #132), not comparable with schema 2.** These
> numbers came from the original harness: backends ran in sequential blocks
> (`q35 -> microvm -> firecracker`), the snapshot was taken after workload
> `BENCH_READY` plus a 100 ms sleep rather than at a dispatch barrier, boot
> arguments differed between backends, microvm used default legacy devices,
> concurrency stopped at 8, there was no warm/cold cache dimension or
> page-cache residency probe, memory was only VmHWM, and CPU was one combined
> VMM figure. The old numbers are retained below only to mark what the previous
> method claimed; do not use them as current baselines.

`results.json` currently holds every repetition of the previous run, including
its per-cell variance fields, load averages, errors and snapshot metadata. The
table from that previous-method run:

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

### Historical reading of the previous numbers

- All 450 guests (6 backend-state combinations x 75 guests) validated the old
  fixed workload digest; failure count was zero in every cell.
- **Cold boot at concurrency 1**: Firecracker p50 was 346.0 ms, q35 883.3 ms,
  microvm 1569.5 ms. At concurrency 8, Firecracker delivered 38,442
  validated guests/h; q35 17,530/h; microvm 11,739/h.
- **Restore at concurrency 1**: Firecracker p50 was 169.1 ms, q35 767.3 ms,
  microvm 174.9 ms. At concurrency 8, Firecracker delivered 70,342/h, q35
  25,627/h, microvm 45,088/h. Firecracker restore looked ~4.2x lower p50,
  ~2.7x throughput and ~3.6x lower RSS than q35 under the old method.
- **Storage amplification**: old snapshot sizes were 91.6 MB q35, 94.1 MB
  microvm and 268.5 MB Firecracker; per-guest host writes were 0.4-8.6 KB.
- **Variance and load**: host loadavg1 ranged 5.78-8.22 and the run was
  sequential, so few-percent differences were not precise. The old text also
  noted that microvm cold boot was probably a configuration artifact because
  the old command line kept microvm default legacy devices and did not pass
  `pci=off`; schema 2 now matches boot args and adds the lightweight microvm
  flags, so those old microvm cold conclusions must not be carried forward.

## Which fleet workload would gain (previous-method analysis)

The named workload considered was **Laputa's direct-boot guest proofs**, e.g.
`laputa/tests/system/trust_guest.xsh` (repeat boots of a kernel+initramfs guest
that runs a proof and prints a marker). Under the previous method the
suggested gain was **Firecracker with snapshot restore**, not microvm, for
restore-heavy boot workloads. That conclusion is historical: schema 2 smoke on
a busy host did not re-run a quiet-host comparative baseline, so no current
performance ranking is claimed here.

Two caveats also remain from the old analysis:

- QEMU microvm restore was close to Firecracker at c=1 in the old numbers from
  a snapshot about a third of Firecracker's size, but degraded faster with
  concurrency and kept QEMU's RSS. Its cold-boot result needs a fresh quiet
  schema 2 run before drawing conclusions; the old explanation (unmatched
  legacy devices/boot args) is fixed in schema 2 but the smoke host was busy.
- Reachability caveats for `trust_guest.xsh`: it attaches a virtio-blk store
  and reaches a host HTTP server through QEMU user networking (`10.0.2.2`).
  Firecracker supports virtio-block drives through its API but has no built-in
  SLIRP/user network; reaching the host would need a tap device and host
  routing configured by the consumer. A snapshot freezes per-guest state, so a
  reusable snapshot must be taken after boot/init and before per-test state,
  and the guest init must hold after its marker or exit cleanly so the
  supervisor owns teardown. The usr Alpine installer journey
  (`usr/host/alpine/tests/vm.sh:157-176`, ~32 s install and ~12 s boot per the
  fleet foundation measurements) would not gain meaningfully from any backend
  switch: the 0.3-1.3 s boot/restore differences are small against ~44 s, and
  the journey depends on QEMU devices (display, FAT share, installed disk) that
  neither Firecracker nor microvm provides.

## What `vm.xsh` would need

`src/buildlib/xsh/vm.xsh` was not changed by this task; the harness consumes it
where it fits (QEMU `vm.start`, `vm.stop`, `vm.console_argv`, `vm.qmp_run`,
`vm.qmp_query`, `vm.Guest`, including `query-migrate` through `vm.qmp_query`)
and works around the gaps in `main.xsh`. To let a named consumer use
Firecracker and snapshot restore through the shared module, `vm.xsh` would
still need:

1. **A non-QEMU launch path.** `vm.start` requires QEMU's `-run-with
   exit-with-parent=on` and rejects `-daemonize`; Firecracker has neither. The
   supervisor needs a backend launch that starts the Firecracker process
   (stdout to `console_log`, stderr to a VMM log), waits for `--api-sock`, and
   stops it with TERM then KILL after 5 s. `vm.watch`'s log-marker scan can be
   reused unchanged if Firecracker output is redirected to the console log, as
   `main.xsh` does.
2. **A Firecracker API client (HTTP/1.1 over Unix socket).** `main.xsh` keeps
   a small `fc_call` client for `PUT /boot-source`, `PUT /machine-config`,
   `PUT /actions`, `PATCH /vm`, `PUT /snapshot/create` and
   `PUT /snapshot/load`; a `firecracker_*` API in `vm.xsh` (or a sibling module
   with a named consumer) would remove that remaining hand-rolled HTTP framing.
3. **First-class snapshot/restore helpers for QEMU too.** QEMU needs
   `-incoming defer` on restore, `stop` + `migrate` to `file:<path>` +
   `query-migrate` polling on save, and `migrate-incoming` + `cont` on restore.
   `vm.qmp_run` and `vm.qmp_query` can drive these, but callers must hand-roll
   snapshot orchestration and `-incoming` argv; shared
   `snapshot_save`/`snapshot_restore` steps would make a consumer's code as
   small as the Firecracker path.
4. **Machine-shape selection.** No `vm.xsh` change is required for microvm
   itself: the consumer picks `-M microvm,accel=kvm,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=on,acpi=off`
   (and omits `-vga none`) in its own argv, which matches the foundation's
   "share supervision, not machine construction" boundary. QEMU q35 already
   works with `vm.start` today.
5. **Guests that hold or exit cleanly.** `vm.stop` already TERM/KILLs a QEMU
   guest, and the same contract works for Firecracker, but a guest init that
   powers off immediately after its marker gives the harness nothing to sample
   and leaves Firecracker alive waiting to be killed. If fleet guests are to be
   measured or restarted per test, the shared contract should say whether the
   guest powers off or holds until stopped.

No new backend interface is justified yet: the named consumer would be Laputa's
direct-boot guest proof tests, and until their tap-network and per-test-state
needs are designed, adding a Firecracker abstraction to `vm.xsh` would be
speculative.

## Files

- `main.xsh` — XSH harness: guest build/pins, barrier/snapshot/dispatch waves,
  seeded counterbalanced rounds, cache dimension, `/proc` memory/CPU/page-cache
  sampling, budget skips, JSON output, summary table, cleanup.
- `run` — one-command shell entry point resolving the pinned XSH runtime.
- `guest/init.c` — minimal PID 1: `BENCH_READY` barrier, serial `RUN`
  dispatch, validated workload execution, `RESULT`/`GUEST-DONE`, `/hold`.
- `guest/workload.c` — validated `fnv`, `metadata` and `ipc` workloads.
- `cachectl.c` — unprivileged page-cache `resident`/`warm`/`evict` helper
  compiled into `<work>/bin/cachectl`.
- `results.json` — previous-method (schema 1) output from #132, retained for
  historical reference; not a schema 2 result.
- `README.md` — this file.
