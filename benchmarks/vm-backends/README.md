# VM backend comparison for fleet test guests

Question: should `vm.xsh` gain a backend beyond QEMU q35 for fleet test guests?

The harness is **schema 3**. Schema 2 (merged in #135) fixed the methodology of
the first version from #132: a reusable guest barrier before any workload, a
matched lightweight QEMU microvm configuration, counterbalanced seeded rounds,
a warm/cold page-cache dimension with unprivileged residency probes, PSS plus
VmHWM plus host MemAvailable sampling, split VMM/helper/supervisor CPU
accounting, a concurrency resource budget, and dispatch-selected validated
workloads. Schema 3 adds three launch-intensive real workloads (an XSH test
shard, the Crabc fixtures and a cargo build), per-workload guest images and
memory sizes, and host admission before every wave. [Results](#results-schema-3-2026-12-20)
and a [verdict per workload class](#verdict) follow the method.

`results.json` is the **previous-method (schema 1)** output from #132, kept
only for history; its numbers are not comparable with schema 2 or 3. The schema 3
data is under [`results/`](results/).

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
- Workloads: `guest/workload.c` contains six workloads selectable at
  dispatch. Each validates its own fixed result and prints
  `BENCH_WORK_OK id=<name> ...` on success or `BENCH_WORK_BAD ...` and exits 1
  on failure:
  - `fnv`: generate a 16 MiB buffer, hash it twice with FNV-1a, expect
    `hash=5a7c9dc5`.
  - `metadata`: create 512 small files on tmpfs, stat/rename/read/hash/unlink
    them, expect `files=512 bytes=8192 hash=541b2645`.
  - `ipc`: run a 4096-message Unix socketpair ping-pong between parent and
    child, expect `messages=4096 checksum=136f6dc5`.
  - `xsh-shard`, `crabc-fixtures` and `cargo-build` are the launch-intensive
    real workloads in [Real workloads](#real-workloads).
  The harness only counts a guest as validated when its exact expected marker
  and `GUEST-DONE tests=1 nonzero=0` both appear. `BENCH_WORK_BAD`, kernel
  panic, nonzero `GUEST-DONE`, timeout or early VMM exit are failures.
- Initramfs: `main.xsh` compiles `guest/init.c` and `guest/workload.c`
  statically with `gcc -static -O2 -Wall -Wextra`, writes `/hold`, and packs
  them with `cpio -H newc -R 0:0 --quiet | gzip -6`; every backend and cell in a
  run uses that exact file. Its SHA-256 is recorded in the results JSON (cpio
  embeds file mtimes, so it can differ between runs). A guest other than `core`
  also carries the asset tree that `assets.sh` prepared (see below).
- Kernel arguments: identical on all three backends:
  `console=ttyS0 loglevel=3 rdinit=/init panic=-1 pci=off`. Each backend's
  exact arguments are recorded in `results.json` under `boot_args_by_backend`
  and `backend_configs`.

### Real workloads

The synthetic workloads each take milliseconds. Three further workloads run
real tools that start many processes, so they exercise the guest's `fork`/`exec`
path, its page-fault cost on fresh memory and the VMM's exit handling rather
than one tight loop. Each has its own initramfs (a "guest" in `--workloads`
terms, selected by workload; one invocation runs workloads of one guest only)
and its own memory size, identical on all three backends. `assets.sh PROFILE`
builds the tree from pinned inputs and writes `manifest.txt` with the pins;
`main.xsh` copies it on top of `init` and `workload`, and records the manifest
in the results JSON as `assets_manifest`.

| Workload | Guest RAM | Initramfs contents | What runs, one guest, one vCPU | Validation |
| --- | ---: | --- | --- | --- |
| `fnv`, `metadata`, `ipc` | 256 MiB | init, `workload` | see above | fixed digests |
| `xsh-shard` | 512 MiB | pinned `xsh` and `xsht` from `bootstrap/*-runtime.lock` (88bad0d), the sources of seven core test modules, BusyBox 1.38 (static) | `xsht test --jobs 1` over `test-cksum`, `-cut`, `-head`, `-wc`, `-tr`, `-uniq`, `-od` (`guest/xsh-shard.list`); each test starts `xsh` on an applet | `test result: ok. 131 passed; 0 failed; 0 skipped` |
| `crabc-fixtures` | 256 MiB | 125 static executables, the C fixtures of `joshuarli/crabc` `tests/fixtures` (`guest/crabc.list`) linked by the sealed `crabc-cc` of the x86-64 static release at d783a64 | init forks and execs each fixture in turn with a 5 s limit | every fixture exits 0 |
| `cargo-build` | 1536 MiB | rustup `nightly-2026-11-09` musl toolchain, stripped (`rustc`, `cargo`, `librustc_driver`, the std rlibs, `rust-lld`, 540 MB unpacked), the musl loader and libgcc, and `lexopt` at 111127a with its lockfile | `cargo build --offline --locked --release --examples --target x86_64-unknown-linux-musl` (the library and five example binaries), then runs `examples/hello --shout world` | build exits 0 and the example prints `HELLO WORLD` |

`xsh-shard` runs 131 tests, each of which launches `xsh` at least once, so a
wave is a few hundred process launches. The 125 fixtures are the ones that
passed on the host and in a first Firecracker guest out of the 183 that link
statically against the sealed sysroot; the 11 excluded after the guest run need
`/etc/passwd`, a tty or a network interface. Sizes: the `core` image is
small, `xsh` 80 MB, `crabc` 37 MB and `cargo` 540 MB before compression. The
cargo guest needs 1536 MiB: it ran out of memory (rustc reported
`can't find crate for std`) at 1024 MiB.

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
- **Host admission**: before every wave the harness waits until the 1-minute
  load average is below `--admit-load-max` (default 6) and MemAvailable is
  above `--admit-mem-pct` of MemTotal (default 25), polling every 2 s up to
  `--admit-wait-ms` (default 6 h; the run fails when it expires). Each repetition
  row records the admitting `admit_load_one`, `admit_mem_available_pct` and
  `admit_wait_ms`. This sits on top of the memory budget below and of the
  cgroup the invocation runs in; `shootout` puts every invocation through
  `doas smolrunners-launcher --cgroup /sys/fs/cgroup/experimental/bench/LEAF
  --memory-max N`, as the host admission rule in
  [Stuff's VM foundation](https://github.com/laputa-systems/stuff/blob/main/docs/vm-foundation.md#host-resource-admission)
  requires (`vm.start` refuses to start a guest outside it).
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

From the repository root. The full schema 3 run is one command, which prepares
the guest assets, then runs eight budgeted invocations of `run` (several
hours on a quiet host, much longer while others hold the load above 6):

```sh
benchmarks/vm-backends/shootout .work/shootout-run
```

`shootout` runs these through `doas smolrunners-launcher --cgroup
/sys/fs/cgroup/experimental/bench/vmshootout --memory-max <memory>` (override
with `VM_BENCH_LEAF`, `VM_BENCH_REPS`, `VM_BENCH_SEED`), retries exit 75 (budget
busy) every 60 s, writes `NAME.json` and `NAME.log` per invocation into the
output directory and skips an invocation whose JSON already exists:

| Invocation | Workloads | States | Cache | Concurrency | memory-max |
| --- | --- | --- | --- | --- | ---: |
| `core-fnv` | `fnv` | cold, restore | warm, cold | 1, 2, 4, 8, 16, 32 | 10G |
| `core-metadata-ipc` | `metadata`, `ipc` | cold, restore | warm, cold | 1, 8, 32 | 10G |
| `xsh-shard` | `xsh-shard` | cold, restore | warm | 1, 4, 8 | 6G |
| `crabc-fixtures` | `crabc-fixtures` | cold, restore | warm | 1, 4, 8 | 5G |
| `cargo-build` | `cargo-build` | cold, restore | warm | 1, 4 | 9G |
| `xsh-shard-coldcache` | `xsh-shard` | cold, restore | cold | 1 | 2G |
| `crabc-fixtures-coldcache` | `crabc-fixtures` | restore | cold | 1 | 2G |
| `cargo-build-coldcache` | `cargo-build` | restore | cold | 1 | 3G |

Each cell is five repetitions (`--reps 5`, `--seed 20261220`) of all three
backends in a counterbalanced order, so a repetition of a cell runs q35, microvm
and Firecracker back to back (each admitted separately) before the next
repetition starts. One invocation, directly:

```sh
doas smolrunners-launcher --cgroup /sys/fs/cgroup/experimental/bench/vmshootout \
  --memory-max 9G -- env HOME="$HOME" PATH="$PATH" TMPDIR="$PWD/.work/tmp" \
  benchmarks/vm-backends/run --workloads cargo-build --states cold,restore \
  --cache warm --concurrency 1,4 --reps 5 --seed 20261220 --timeout-ms 600000 \
  --out .work/shootout-run/cargo-build.json
```

`run` resolves buildlib's pinned XSH runtime from `bootstrap/xsh-runtime.lock`,
exports `XSH_MODULE_PATH=src/buildlib/xsh`, and runs `main.xsh` from the
repository root so the relative defaults (`.work/vm-bench`, runtime sockets under
`.work/tmp/vb`) resolve against the checkout. Requirements: Linux x86-64 with
`/dev/kvm`, QEMU `qemu-system-x86_64` 11.1.4 with `q35` and `microvm`,
`/boot/vmlinuz-lts` matching the pinned SHA-256 (or set `VM_BENCH_KERNEL`),
`gcc`, `cpio`, `gzip`, `tar`, `curl`, `sh`, and for the real workloads
`assets.sh`'s inputs: a checkout of `laputa-systems/xsh` (`XSH_SRC`, containing
the pinned runtime commit), of `joshuarli/crabc` (`CRABC_SRC`) and of
`laputa-systems/lexopt` (`LEXOPT_SRC`), `python3` and `clang` for `crabc-cc`, the
rustup toolchain `nightly-2026-11-09-x86_64-unknown-linux-musl`, and
`/bin/busybox.static`. Flags of `run`: `--reps N`, `--backends`, `--states`,
`--cache`, `--workloads` (one guest per invocation), `--concurrency`, `--seed N`,
`--timeout-ms N`, `--out PATH`, `--work DIR`, `--admit-load-max`,
`--admit-mem-pct`, `--admit-wait-ms`. `assets.sh xsh|crabc|cargo` rebuilds one asset
tree.

A smoke run of one repetition at concurrency 1 and 2 over every workload,
backend, state and cache dimension validated all guests before the full run; the
`--concurrency 64` budget-skip check from schema 2 still records
`skipped_cells[0].reason="nproc 32 < concurrency 64"`.

## Results (schema 3, 2026-12-20)

Run on the Threadripper host (nproc 32, KVM) on 2026-12-21 UTC (the wave data
are dated by the 2026-12-20 steering), seed 20261220, 5 repetitions per cell,
every wave admitted by the harness at 1-minute load below 6 and MemAvailable
above 25 percent, every invocation inside a `smolrunners-launcher` bench leaf.
Zero guests failed or mis-validated across all waves (conditions table below).
Raw JSON, logs and checksums are in `results/`.

How to read the tables:

- Every number is the median over the 5 repetitions of a cell; brackets are
  [min-max] over those repetitions. Latency is the per-guest p50 inside a wave.
- **Only ratios within one cell are comparable across backends.** The three
  backends of a cell are interleaved with seeded counterbalanced order, so they
  share host conditions. Absolute times are not portable between cells: the
  host was shared with other builds and its CPU power state moved the same
  q35 cold `fnv` guest between about 300 and 550 ms across the campaign. The
  warm-versus-cold page-cache table therefore compares cells that ran at
  different times and is directional only.
- Guests per hour = completed validated guests x 3600 / wave wall time.
- `Firecracker / q35` columns are throughput ratios in the scaling tables and
  p50 latency ratios (lower is better) in the latency tables.

### Cold boot, concurrency 1, warm page cache (p50 ms)

| workload | q35 p50 ms | microvm p50 ms | Firecracker p50 ms | microvm / q35 | Firecracker / q35 |
| --- | --- | --- | --- | ---: | ---: |
| fnv | 552 [519-586] | 1664 [1639-1780] | 382 [377-398] | 3.01 | 0.69 |
| metadata | 264 [257-264] | 1391 [1384-1399] | 191 [190-192] | 5.27 | 0.72 |
| ipc | 272 [271-274] | 1394 [1393-1412] | 200 [198-208] | 5.12 | 0.74 |
| xsh-shard | 5746 [5604-5829] | 6796 [6694-6927] | 5566 [5493-5596] | 1.18 | 0.97 |
| crabc-fixtures | 2288 [2014-2561] | 3588 [3190-3979] | 2077 [1945-2174] | 1.57 | 0.91 |
| cargo-build | 3490 [3273-4219] | 5010 [4301-7236] | 3073 [2932-3404] | 1.44 | 0.88 |

### Snapshot restore, concurrency 1, warm page cache (p50 ms)

| workload | q35 p50 ms | microvm p50 ms | Firecracker p50 ms | microvm / q35 | Firecracker / q35 |
| --- | --- | --- | --- | ---: | ---: |
| fnv | 83 [82-85] | 73 [73-76] | 74 [73-75] | 0.89 | 0.90 |
| metadata | 55 [54-59] | 46 [44-47] | 23 [23-24] | 0.84 | 0.42 |
| ipc | 63 [61-65] | 53 [52-56] | 24 [24-25] | 0.84 | 0.39 |
| xsh-shard | 5683 [5180-5866] | 5605 [5396-6740] | 5289 [5177-5355] | 0.99 | 0.93 |
| crabc-fixtures | 1928 [1801-2219] | 1814 [1695-1910] | 1647 [1608-1763] | 0.94 | 0.85 |
| cargo-build | 1494 [1190-1750] | 1327 [1160-1766] | 1507 [1445-1798] | 0.89 | 1.01 |

### Throughput and latency under concurrency

Cold boot:

| workload | conc | q35 guests/h | microvm guests/h | Firecracker guests/h | Firecracker / q35 | q35 p50 ms | microvm p50 ms | Firecracker p50 ms |
| --- | ---: | --- | --- | --- | ---: | --- | --- | --- |
| fnv | 1 | 6109 [5774-6354] | 2117 [1980-2147] | 8620 [8262-8746] | 1.41 | 552 | 1664 | 382 |
| fnv | 2 | 10361 [9926-10664] | 4003 [3979-4010] | 15488 [14556-15586] | 1.49 | 607 | 1721 | 393 |
| fnv | 4 | 16714 [15226-17156] | 7242 [6760-7372] | 25580 [24708-26666] | 1.53 | 713 | 1829 | 418 |
| fnv | 8 | 23142 [22677-24605] | 12113 [11880-12506] | 38296 [37294-40293] | 1.65 | 881 | 2046 | 480 |
| fnv | 16 | 29199 [28788-34367] | 19639 [19491-21195] | 51818 [48507-55515] | 1.77 | 1185 | 2277 | 537 |
| fnv | 32 | 37916 [36960-38637] | 27605 [26487-29347] | 60523 [57284-69029] | 1.60 | 1624 | 2900 | 796 |
| metadata | 1 | 11971 [11830-12395] | 2534 [2519-2549] | 16460 [15755-16664] | 1.37 | 264 | 1391 | 191 |
| metadata | 8 | 43513 [42461-45048] | 16196 [15969-16598] | 54789 [52737-56234] | 1.26 | 353 | 1490 | 251 |
| metadata | 32 | 46818 [45990-47466] | 31163 [30495-32175] | 69685 [67349-71126] | 1.49 | 1090 | 2447 | 569 |
| ipc | 1 | 12016 [11577-12101] | 2535 [2503-2536] | 15675 [15284-16072] | 1.30 | 272 | 1394 | 200 |
| ipc | 8 | 44479 [38791-46777] | 16316 [15910-16613] | 59230 [53080-60111] | 1.33 | 368 | 1499 | 262 |
| ipc | 32 | 46863 [45731-48059] | 31909 [31220-33688] | 70530 [68827-79755] | 1.51 | 1106 | 2431 | 572 |
| xsh-shard | 1 | 620 [614-637] | 528 [518-535] | 642 [640-651] | 1.04 | 5746 | 6796 | 5566 |
| xsh-shard | 4 | 2112 [1998-2237] | 1800 [1737-1827] | 2234 [2116-2288] | 1.06 | 6611 | 7798 | 6248 |
| xsh-shard | 8 | 3522 [3352-3585] | 3206 [2898-3306] | 3742 [3578-4146] | 1.06 | 7552 | 8600 | 7040 |
| crabc-fixtures | 1 | 1540 [1384-1755] | 993 [894-1115] | 1694 [1627-1816] | 1.10 | 2288 | 3588 | 2077 |
| crabc-fixtures | 4 | 5123 [4626-5304] | 3465 [3410-3756] | 5765 [5421-6049] | 1.13 | 2645 | 3876 | 2330 |
| crabc-fixtures | 8 | 7502 [6055-9414] | 5677 [5090-6269] | 9356 [8507-9782] | 1.25 | 3395 | 4328 | 2628 |
| cargo-build | 1 | 1014 [841-1083] | 711 [494-827] | 1154 [1043-1212] | 1.14 | 3490 | 5010 | 3073 |
| cargo-build | 4 | 2996 [2148-3092] | 2525 [1736-3034] | 3658 [3028-3715] | 1.22 | 4606 | 5499 | 3752 |

Snapshot restore:

| workload | conc | q35 guests/h | microvm guests/h | Firecracker guests/h | Firecracker / q35 | q35 p50 ms | microvm p50 ms | Firecracker p50 ms |
| --- | ---: | --- | --- | --- | ---: | --- | --- | --- |
| fnv | 1 | 30157 [29478-33006] | 32968 [32599-36239] | 32509 [32241-32965] | 1.08 | 83 | 73 | 74 |
| fnv | 2 | 44008 [41041-44280] | 48778 [45003-49424] | 49028 [48747-60825] | 1.11 | 88 | 81 | 75 |
| fnv | 4 | 54780 [50789-56987] | 58588 [55863-66705] | 68011 [65618-74547] | 1.24 | 109 | 101 | 79 |
| fnv | 8 | 61709 [60244-70437] | 66950 [66442-70126] | 79474 [75086-89661] | 1.29 | 161 | 148 | 85 |
| fnv | 16 | 65306 [62660-68414] | 70773 [67699-74742] | 99019 [88651-110776] | 1.52 | 251 | 240 | 99 |
| fnv | 32 | 57606 [55740-58361] | 63663 [61453-65686] | 93791 [90132-103314] | 1.63 | 627 | 581 | 133 |
| metadata | 1 | 39717 [38517-41874] | 49099 [43144-50699] | 60411 [51310-61060] | 1.52 | 55 | 46 | 23 |
| metadata | 8 | 70312 [62916-76582] | 74597 [70176-80404] | 98294 [88982-108989] | 1.40 | 122 | 115 | 30 |
| metadata | 32 | 64110 [63939-66760] | 71267 [70627-76550] | 104624 [95861-114566] | 1.63 | 493 | 445 | 66 |
| ipc | 1 | 39474 [36126-40292] | 44196 [38874-45663] | 69262 [59967-70792] | 1.75 | 63 | 53 | 24 |
| ipc | 8 | 63382 [60665-66530] | 74913 [72521-81016] | 101030 [91370-118959] | 1.59 | 128 | 123 | 30 |
| ipc | 32 | 64268 [63693-64682] | 71341 [70049-73159] | 100780 [99053-113067] | 1.57 | 492 | 464 | 67 |
| xsh-shard | 1 | 626 [609-689] | 635 [530-661] | 676 [668-690] | 1.08 | 5683 | 5605 | 5289 |
| xsh-shard | 4 | 2345 [2187-2371] | 2369 [2331-2385] | 2563 [2554-2576] | 1.09 | 5909 | 5903 | 5465 |
| xsh-shard | 8 | 4026 [3067-4807] | 4063 [3744-4511] | 4556 [4514-4987] | 1.13 | 6638 | 6513 | 5869 |
| crabc-fixtures | 1 | 1830 [1595-1956] | 1943 [1853-2075] | 2148 [2000-2186] | 1.17 | 1928 | 1814 | 1647 |
| crabc-fixtures | 4 | 6445 [6370-6990] | 6543 [6102-6876] | 7220 [6631-7452] | 1.12 | 2049 | 2046 | 1808 |
| crabc-fixtures | 8 | 9777 [8265-10705] | 9855 [8867-11166] | 12725 [12434-13667] | 1.30 | 2373 | 2580 | 1924 |
| cargo-build | 1 | 2351 [2008-2936] | 2638 [1992-3009] | 2329 [1949-2445] | 0.99 | 1494 | 1327 | 1507 |
| cargo-build | 4 | 7432 [6844-7887] | 7144 [6890-7594] | 8369 [8199-8885] | 1.13 | 1756 | 1850 | 1552 |

Synthetic workloads were run to 32 guests; the real workloads stop at 8
(xsh-shard, crabc-fixtures) and 4 (cargo-build, 1.5 GiB guests) because the
bench class shares one 24 GiB tree cap with other users and a larger wave could
not be admitted.

### Memory and CPU per guest, concurrency 1

PSS is the VMM process proportional set size at the completion marker. VMM,
supervisor (the harness-side process work) and total CPU are seconds per guest.

Cold boot:

| workload | backend | PSS MiB | VmHWM MiB | VMM CPU s | supervisor CPU s | total CPU s | host write B |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| fnv | q35 | 154.8 | 161.2 | 0.530 | 0.020 | 0.550 | 1984 |
| fnv | microvm | 150.8 | 157.2 | 1.640 | 0.020 | 1.670 | 1180 |
| fnv | firecracker | 117.6 | 117.6 | 0.370 | 0.010 | 0.390 | 4992 |
| metadata | q35 | 161.6 | 163.7 | 0.240 | 0.010 | 0.250 | 2241 |
| metadata | microvm | 157.7 | 159.8 | 1.360 | 0.020 | 1.380 | 1461 |
| metadata | firecracker | 120.9 | 120.9 | 0.180 | 0.020 | 0.190 | 5041 |
| ipc | q35 | 163.2 | 165.3 | 0.250 | 0.010 | 0.260 | 1986 |
| ipc | microvm | 157.7 | 159.8 | 1.370 | 0.020 | 1.400 | 1198 |
| ipc | firecracker | 122.8 | 122.9 | 0.190 | 0.010 | 0.200 | 4986 |
| xsh-shard | q35 | 305.1 | 307.9 | 3.610 | 0.150 | 3.750 | 2183 |
| xsh-shard | microvm | 291.3 | 294.1 | 4.530 | 0.150 | 4.680 | 1499 |
| xsh-shard | firecracker | 232.6 | 232.6 | 3.400 | 0.130 | 3.530 | 4703 |
| crabc-fixtures | q35 | 209.9 | 213.1 | 2.230 | 0.050 | 2.280 | 2424 |
| crabc-fixtures | microvm | 197.6 | 200.7 | 3.540 | 0.070 | 3.600 | 1748 |
| crabc-fixtures | firecracker | 157.2 | 157.2 | 2.050 | 0.050 | 2.110 | 5112 |
| cargo-build | q35 | 1087.2 | 1089.9 | 3.460 | 0.080 | 3.550 | 2299 |
| cargo-build | microvm | 1079.8 | 1082.5 | 4.960 | 0.110 | 5.070 | 1615 |
| cargo-build | firecracker | 862.3 | 862.3 | 3.010 | 0.060 | 3.080 | 5147 |

Snapshot restore:

| workload | backend | PSS MiB | VmHWM MiB | VMM CPU s | supervisor CPU s | total CPU s | host write B |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| fnv | q35 | 156.9 | 159.0 | 0.060 | 0.010 | 0.070 | 9245 |
| fnv | microvm | 153.7 | 155.9 | 0.050 | 0.010 | 0.060 | 9237 |
| fnv | firecracker | 41.3 | 41.3 | 0.060 | 0.010 | 0.070 | 646 |
| metadata | q35 | 153.0 | 155.3 | 0.030 | 0.010 | 0.040 | 9494 |
| metadata | microvm | 149.7 | 151.8 | 0.020 | 0.010 | 0.030 | 9518 |
| metadata | firecracker | 29.1 | 29.2 | 0.020 | 0.000 | 0.020 | 695 |
| ipc | q35 | 154.6 | 156.9 | 0.030 | 0.000 | 0.040 | 9271 |
| ipc | microvm | 149.5 | 151.6 | 0.030 | 0.010 | 0.040 | 9255 |
| ipc | firecracker | 27.5 | 27.5 | 0.010 | 0.020 | 0.030 | 672 |
| xsh-shard | q35 | 248.6 | 251.4 | 3.690 | 0.120 | 3.810 | 11372 |
| xsh-shard | microvm | 238.8 | 241.6 | 3.530 | 0.130 | 3.660 | 11428 |
| xsh-shard | firecracker | 119.8 | 119.8 | 3.200 | 0.130 | 3.340 | 701 |
| crabc-fixtures | q35 | 184.3 | 188.1 | 1.890 | 0.050 | 1.960 | 9741 |
| crabc-fixtures | microvm | 169.9 | 173.1 | 1.780 | 0.060 | 1.820 | 9805 |
| crabc-fixtures | firecracker | 75.7 | 75.7 | 1.620 | 0.050 | 1.670 | 726 |
| cargo-build | q35 | 894.2 | 897.6 | 1.470 | 0.070 | 1.520 | 20840 |
| cargo-build | microvm | 890.8 | 893.5 | 1.300 | 0.050 | 1.350 | 20912 |
| cargo-build | firecracker | 378.7 | 378.8 | 1.490 | 0.040 | 1.530 | 713 |

### Snapshot storage

| guest | backend | snapshot state file MiB | allocated MiB | setup s |
| --- | --- | ---: | ---: | ---: |
| core | q35 | 87.7 | 87.7 | 2.6 |
| core | microvm | 89.9 | 89.9 | 2.9 |
| core | firecracker | 256.0 | 256.0 | 1.2 |
| xsh-shard | q35 | 203.3 | 203.3 | 8.9 |
| xsh-shard | microvm | 193.9 | 193.9 | 13.7 |
| xsh-shard | firecracker | 512.0 | 512.0 | 5.1 |
| crabc-fixtures | q35 | 132.2 | 132.2 | 2.1 |
| crabc-fixtures | microvm | 122.9 | 122.9 | 3.3 |
| crabc-fixtures | firecracker | 256.0 | 256.0 | 0.8 |
| cargo-build | q35 | 833.6 | 833.6 | 12.8 |
| cargo-build | microvm | 829.6 | 829.6 | 13.8 |
| cargo-build | firecracker | 1536.0 | 1536.0 | 10.6 |

Firecracker's full-memory snapshot is always the whole guest RAM size; the QEMU
migration stream stores only used pages. Setup is the one-time build and
snapshot cost per backend and guest profile.

### Warm versus cold page cache (directional)

Cold-cache cells evict the kernel, initramfs and snapshot files from the host
page cache before each wave. They were scheduled separately and ran at
different host load than the warm cells, so the ratios mix the cache effect
with host drift (the cold-cache cold-boot `fnv` cells ran faster than warm for
that reason). Restore always reads the snapshot, so its direction is reliable. The cold-cache
cells ran at c=1 only, and for crabc-fixtures and cargo-build only after restore
(`n/a` rows). The 1.8-2.0x restore slowdown of the 1.5 GiB cargo guest is
the one large real-workload cache effect, and it is the same on all three
backends; for the xsh and crabc guests the seconds of guest work hide it.

| workload | state | q35 warm / cold-cache p50 ms | microvm warm / cold-cache | Firecracker warm / cold-cache | effective cache |
| --- | --- | --- | --- | --- | --- |
| fnv | cold | 552 / 307 (0.56x) | 1664 / 1434 (0.86x) | 382 / 238 (0.62x) | cold |
| fnv | restore | 83 / 197 (2.38x) | 73 / 188 (2.56x) | 74 / 156 (2.10x) | cold |
| metadata | cold | 264 / 301 (1.14x) | 1391 / 1460 (1.05x) | 191 / 230 (1.20x) | cold |
| metadata | restore | 55 / 97 (1.76x) | 46 / 87 (1.88x) | 23 / 56 (2.40x) | cold |
| ipc | cold | 272 / 284 (1.04x) | 1394 / 1406 (1.01x) | 200 / 219 (1.09x) | cold |
| ipc | restore | 63 / 106 (1.68x) | 53 / 96 (1.81x) | 24 / 52 (2.14x) | cold |
| xsh-shard | cold | 5746 / 5493 (0.96x) | 6796 / 6585 (0.97x) | 5566 / 5367 (0.96x) | cold |
| xsh-shard | restore | 5683 / 5332 (0.94x) | 5605 / 5053 (0.90x) | 5289 / 5214 (0.99x) | cold |
| crabc-fixtures | cold | n/a | n/a | n/a |  |
| crabc-fixtures | restore | 1928 / 1689 (0.88x) | 1814 / 1642 (0.91x) | 1647 / 1815 (1.10x) | cold |
| cargo-build | cold | n/a | n/a | n/a |  |
| cargo-build | restore | 1494 / 2657 (1.78x) | 1327 / 2684 (2.02x) | 1507 / 2829 (1.88x) | cold |

### Run conditions

| invocation | samples | failed guests | admitted load1 min / median / max | MemAvailable min % | longest admission wait s | samples with load1 > 8 at wave start or end |
| --- | ---: | ---: | --- | ---: | ---: | ---: |
| core-fnv | 360 | 0 / 3780 | 1.67 / 4.72 / 5.97 | 72 | 24 | 2 |
| core-metadata-ipc | 360 | 0 / 4920 | 2.58 / 4.74 / 5.96 | 78 | 18 | 0 |
| xsh-shard | 90 | 0 / 390 | 5.04 / 5.85 / 6.00 | 65 | 5273 | 1 |
| xsh-shard-coldcache | 30 | 0 / 30 | 2.44 / 3.31 / 4.72 | 76 | 0 | 0 |
| crabc-fixtures | 90 | 0 / 390 | 4.63 / 5.82 / 5.99 | 67 | 334 | 0 |
| crabc-fixtures-coldcache | 15 | 0 / 15 | 2.33 / 2.47 / 4.83 | 70 | 0 | 0 |
| cargo-build | 60 | 0 / 150 | 5.27 / 5.73 / 6.00 | 68 | 3851 | 1 |
| cargo-build-coldcache | 15 | 0 / 15 | 4.76 / 5.16 / 5.81 | 76 | 2522 | 0 |

The few samples above load 8 started a wave just under the threshold and ended
above it. `xsh-shard` and `cargo-build` waited as long as 88 and 64 minutes for
admission while other work held the host above load 6.

### Deviations from the plan

- The real-workload waves stop at 8 guests (4 for cargo) instead of 16 or 32:
  other users held the rest of the 24 GiB bench tree cap while these ran, so
  each invocation asks the launcher only for the memory it needs (table in
  Reproduce). The two synthetic invocations ran earlier with 10G.
- A first `xsh-shard` attempt was stopped by hand after its host-load
  admission wait outlasted the session; its data were discarded and the
  invocation was rerun from scratch. No other wave was dropped or retried.
- Cold-cache cells for crabc-fixtures and cargo-build cover restore only.
- Verify the committed data with `cd results && sha256sum -c SHA256SUMS`.

## Verdict

Firecracker wins where the guest does little work and the cost is launching it;
the margin shrinks to single digits where the guest runs for seconds. QEMU q35
stays the default for anything that is not launch-bound or needs QEMU devices.
microvm never wins in a way that survives its spread.

Latency and throughput are Firecracker against q35 from the tables above
(latency lower is better, throughput higher is better; ranges are
[min-max] of the 5 repetitions).

| workload class | cold boot p50 (c=1) | restore p50 (c=1) | throughput at the highest concurrency run | PSS per guest after restore | winner |
| --- | --- | --- | --- | --- | --- |
| launch-bound synthetic (`fnv`, `metadata`, `ipc`; under 50 ms of guest work) | 0.69-0.74x of q35 (382 vs 552 ms `fnv`) | 0.39-0.42x on `metadata`/`ipc` (23-24 vs 55-63 ms); 0.90x on `fnv` (74 vs 83 ms), where microvm ties at 73 ms | cold 1.49-1.60x at c=32; restore 1.57-1.63x at c=32 | 41 MiB vs 157 (q35) | Firecracker, clearly |
| xsh test shard (7 modules, 131 tests, many short processes, about 5.5 s) | 0.97x (5566 vs 5746 ms) | 0.93x (5289 vs 5683 ms) | cold 1.06x, restore 1.13x at c=8 | 120 MiB vs 249 | Firecracker by a few percent; q35 is acceptable |
| crabc fixtures (125 compiled-C tests, short processes, about 2 s) | 0.91x (2077 vs 2288 ms) | 0.85x (1647 vs 1928 ms) | cold 1.25x, restore 1.30x at c=8 | 76 MiB vs 184 | Firecracker, moderate |
| cargo build of lexopt in the guest (1.5 GiB guest, about 1.5 s of work after restore) | 0.88x (3073 vs 3490 ms) | 1.01x (tie; ranges overlap, microvm 0.89x) | cold 1.22x, restore 1.13x at c=4 | 379 MiB vs 894 | Firecracker on cold boot and concurrency; tie at c=1 restore |

Per backend:

- **Firecracker**: the fastest cold boot in every class (0.69-0.97x of q35), the
  only backend whose restore latency does not grow with concurrency on the
  synthetic classes (`fnv` p50 74 ms at c=1 and 133 ms at c=32, against q35
  83 and 627 ms), and the lowest memory per guest (cold PSS 75-79 percent of
  q35, restore 26-48 percent). Its costs: the snapshot is
  the whole guest RAM (256 MiB core, 512 MiB xsh, 1.5 GiB cargo against 88, 203
  and 834 MiB for q35), and it has no user-mode network, display or FAT share,
  so Laputa's `trust_guest.xsh` would need a tap device before it could use it.
- **q35**: the safe default and the only backend with the device set the
  fleet's existing guests use. It trails Firecracker by 3-15 percent latency
  on guests that run for seconds and by 2.4-2.6x on restore of tiny guests, but
  its snapshots are the smallest relative to RAM.
- **microvm** (matched, lightweight configuration): cold boot is 1.2-5.3x
  slower than q35 (1.4-1.7 s on synthetic guests, VMM CPU 1.4-1.6 s per guest
  against 0.2-0.5), so it loses every cold comparison. Restore is 6-16 percent
  faster than q35 at c=1 on every class except the xsh shard (a tie), but never
  beats Firecracker beyond noise. The earlier schema 1 microvm cold-boot result
  was not a configuration artefact: schema 3 matches boot arguments and the
  microvm device set and the penalty remains.

What this means for adoption. The gain is concentrated in many short launches:
a restore-driven fleet of tiny guests would run 1.5-1.6x more guests per hour at c=32
with up to 2.6x lower p50 and a quarter to a half of the memory. For guests that run
a test shard or a build the whole-guest difference is 3-15 percent latency and
up to 1.3x throughput, which does not by itself justify a second backend
interface in `vm.xsh`. No consumer has a launch-bound workload and tap-free
networking today, so the recommendation stays: keep q35 as the supervised
backend, and add a Firecracker path only for a named consumer whose guests are
launch-bound and need no QEMU devices.

Caveats that bound these numbers: one host, shared with other users' builds, so
absolute times drift (use ratios within a cell); concurrency for the real
workloads stops at 8 (4 for cargo) because of the shared bench cap; 3 xsh test
modules (`cat`, `paste`, `test`) and 11 crabc fixtures (filesystem, network,
terminal and process tests) were dropped from the lists because they fail in
this minimal guest; cold-page-cache cells are not interleaved with warm ones.

## Previous method (schema 1, historical)

The #132 run (`results.json`, kept for history) used sequential per-backend
blocks, a snapshot taken after `BENCH_READY` plus a 100 ms sleep instead of a
dispatch barrier, unmatched boot arguments, default legacy microvm devices,
concurrency up to 8, no cache dimension, VmHWM only and one combined CPU
figure. Its headline claims (Firecracker restore about 4x lower p50 than q35,
microvm cold boot slowest) are superseded by the schema 3 results above:
the restore advantage at concurrency 1 shrinks to a tie on the cheapest
workload and the microvm cold-boot penalty persists with a matched
configuration. Do not use the schema 1 numbers as baselines.

## Consumer reachability caveats

The named consumer is Laputa's direct-boot guest proofs, for example
`laputa/tests/system/trust_guest.xsh`. It attaches a virtio-blk store and
reaches a host HTTP server through QEMU user networking (`10.0.2.2`).
Firecracker supports virtio-block drives through its API but has no built-in
SLIRP/user network; reaching the host needs a tap device and host routing
configured by the consumer. A snapshot freezes per-guest state, so a reusable
snapshot must be taken after boot/init and before per-test state, and the
guest init must hold after its marker or exit cleanly so the supervisor owns
teardown. The usr Alpine installer journey
(`usr/host/alpine/tests/vm.sh:157-176`, about 32 s install and 12 s boot) would
not gain from any backend switch: the 0.3-1.3 s boot/restore differences are
small against about 44 s, and it depends on QEMU devices (display, FAT share,
installed disk) that Firecracker and microvm do not provide.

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

- `main.xsh` - XSH harness: guest build/pins, admission, barrier/snapshot/
  dispatch waves, seeded counterbalanced rounds, cache dimension, `/proc`
  memory/CPU/page-cache sampling, budget skips, JSON output, summary table,
  cleanup.
- `run` - one-command shell entry point resolving the pinned XSH runtime.
- `shootout` - resumable driver that runs the full campaign through
  `smolrunners-launcher`.
- `assets.sh` - builds the pinned xsh, crabc and cargo guest trees under
  `<work>/assets/`.
- `guest/init.c` - minimal PID 1: `BENCH_READY` barrier, serial `RUN`
  dispatch, validated workload execution, `RESULT`/`GUEST-DONE`, `/hold`.
- `guest/workload.c` - validated `fnv`, `metadata`, `ipc`, `xsh-shard`,
  `crabc-fixtures` and `cargo-build` workloads.
- `guest/xsh-shard.list`, `guest/crabc.list` - the test modules and fixtures
  the real workloads run.
- `cachectl.c` - unprivileged page-cache `resident`/`warm`/`evict` helper
  compiled into `<work>/bin/cachectl`.
- `results/` - gzipped schema 3 JSON and logs of the reported run, with
  `SHA256SUMS`.
- `results.json` - schema 1 output from #132, retained for history.
- `README.md` - this file.
