##! Matched VM backend comparison for fleet test guests.
##
## Runs one direct-boot Linux kernel + initramfs guest on QEMU q35, QEMU microvm
## and Firecracker. The guest PID 1 reaches an explicit reusable barrier
## (`BENCH_READY`) and blocks reading a workload command from its serial
## console; snapshots are taken at that barrier, and cold boot and restore both
## dispatch the selected workload after the barrier. Backends run in
## counterbalanced, seeded rounds; cache state (warm or cold) is a dimension;
## memory (VmHWM and PSS), host MemAvailable pressure, page-cache residency,
## VMM/helper/supervisor CPU and barrier-to-dispatch time are recorded. Run it
## through `benchmarks/vm-backends/run`, which pins the XSH runtime and points
## XSH_MODULE_PATH at buildlib's vm.xsh.

use vm

const VCPUS = 1
const KERNEL_PATH = "/boot/vmlinuz-lts"
const KERNEL_SHA256 = "9c19c7d0ad43938714032751b48684d8af9346e79f57bc39d08588dbd388f625"
const FIRECRACKER_VERSION = "v1.19.0"
const FIRECRACKER_TGZ_URL = "https://github.com/firecracker-microvm/firecracker/releases/download/v1.19.0/firecracker-v1.19.0-x86_64.tgz"
const FIRECRACKER_TGZ_SHA256 = "400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a"
const FIRECRACKER_BIN_SHA256 = "2f356bb4eeb6b2a2d7985825f68d88025a15d61b3018143c641c692de9da7c7a"
const READY_MARKER = "BENCH_READY"
const DONE_MARKER = "GUEST-DONE tests=1 nonzero=0"
const FAIL_MARKERS = [
  "BENCH_WORK_BAD",
  "Kernel panic",
  "LAPUTA_ASTERINAS_TEST_FAILED",
  "GUEST-DONE tests=1 nonzero=1",
]
## Identical kernel arguments on every backend wherever the device model allows.
## pci=off is valid on q35 (whose PCIe options remain unused), microvm (no PCI)
## and Firecracker (no PCI); all three boot the same guest with these args.
const BOOT_ARGS = "console=ttyS0 loglevel=3 rdinit=/init panic=-1 pci=off"
const POLL_NS = 2000000

type Options = {
  reps: Int,
  backends: List[Str],
  states: List[Str],
  caches: List[Str],
  workloads: List[Str],
  concs: List[Int],
  seed: Int,
  timeout_ms: Int,
  out: Str,
  work: Str,
  admit_load_max: Float,
  admit_mem_pct: Float,
  admit_wait_ms: Int,
}

type Paths = {
  root: Path,
  work: Path,
  kernel: Path,
  kernel_source: Path,
  initramfs: Path,
  guest: Str,
  mem_mib: Int,
  assets_manifest: Str,
  firecracker: Path,
  qemu: Path,
  cachectl: Path,
  runtime_root: Path,
  run_id: Str,
  qemu_version: Str,
  firecracker_version: Str,
  initramfs_sha256: Str,
  kernel_sha256: Str,
  nproc: Int,
  clk_tck: Int,
}

type WorkloadSpec = {
  name: Str,
  dispatch: Str,
  marker: Str,
  guest: Str,
}

type Admission = {
  load_one: Float,
  mem_available_pct: Float,
  waited_ms: Float,
}

type BackendConfig = {
  backend: Str,
  argv: List[Str],
  restore_argv: List[Str],
  restore_argv_extra: List[Str],
  kernel_args: Str,
  api_config: List[Str],
}

type FileCache = {
  path: Str,
  size_bytes: Int,
  resident_bytes: Int,
}

type CacheProbe = {
  kernel: FileCache,
  initramfs: FileCache,
  snapshot: FileCache,
  total_size_bytes: Int,
  total_resident_bytes: Int,
}

type CachePrep = {
  requested: Str,
  effective: Str,
  detail: Str,
  before: CacheProbe,
}

type Budget = {
  ok: Bool,
  reason: Str,
  mem_available_bytes: Int,
  nproc: Int,
  required_mem_bytes: Int,
}

type SkippedCell = {
  backend: Str,
  state: Str,
  cache: Str,
  workload: Str,
  concurrency: Int,
  reason: Str,
  mem_available_bytes: Int,
  nproc: Int,
  required_mem_bytes: Int,
}

type GuestMeta = {
  index: Int,
  backend: Str,
  dir: Path,
  console: Path,
  console_socket: Path,
  input_fd: Int,
  qemu_log: Path,
  vmm_log: Path,
  qmp: Path,
  api: Path,
  handle: ProcessHandle,
  started_ns: Int,
}

type CpuTicks = {
  self_ticks: Int,
  child_ticks: Int,
}

type Stats = {
  vmm_ticks: Int,
  helper_ticks: Int,
  vmhwm_bytes: Int,
  pss_bytes: Int,
  write_bytes: Int,
  write_disk_bytes: Int,
}

type GuestResult = {
  index: Int,
  completed: Bool,
  latency_ms: Float,
  barrier_to_dispatch_ms: Float,
  vmm_cpu_seconds: Float,
  helper_cpu_seconds: Float,
  vmhwm_bytes: Int,
  pss_bytes: Int,
  write_bytes: Int,
  write_disk_bytes: Int,
  error: Str?,
}

type WaveOutcome = {
  started_ns: Int,
  marker_wall_ns: Int,
  stopped_ns: Int,
  results: List[GuestResult],
  errors: List[Str],
  mem_available_before_bytes: Int,
  mem_available_peak_bytes: Int,
  mem_available_after_bytes: Int,
  supervisor_cpu_seconds: Float,
  cache_requested: Str,
  cache_effective: Str,
  cache_detail: Str,
  cache_before: CacheProbe,
  cache_after: CacheProbe,
}

type Snapshot = {
  backend: Str,
  state_path: Path,
  mem_path: Str,
  state_bytes: Int,
  allocated_bytes: Int,
  setup_ms: Float,
}

type RepResult = {
  backend: Str,
  state: Str,
  cache: Str,
  workload: Str,
  concurrency: Int,
  rep: Int,
  order_seed: Int,
  order_position: Int,
  round_order: List[Str],
  loadavg_one: Float,
  loadavg_five: Float,
  loadavg_fifteen: Float,
  loadavg_end_one: Float,
  busy: Bool,
  admit_load_one: Float,
  admit_mem_available_pct: Float,
  admit_wait_ms: Float,
  wall_ms: Float,
  marker_wall_ms: Float,
  teardown_ms: Float,
  barrier_to_dispatch_p50_ms: Float,
  barrier_to_dispatch_max_ms: Float,
  completed: Int,
  failures: Int,
  throughput_per_hour: Float,
  p50_ms: Float,
  p95_ms: Float,
  min_latency_ms: Float,
  max_latency_ms: Float,
  vmm_cpu_seconds_per_guest: Float,
  helper_cpu_seconds_per_guest: Float,
  supervisor_cpu_seconds: Float,
  supervisor_cpu_seconds_per_guest: Float,
  total_cpu_seconds_per_guest: Float,
  vmhwm_bytes_per_guest: Float,
  pss_bytes_per_guest: Float,
  write_bytes_per_guest: Float,
  write_disk_bytes_per_guest: Float,
  mem_available_before_bytes: Int,
  mem_available_peak_bytes: Int,
  mem_available_after_bytes: Int,
  cache_effective: Str,
  cache_detail: Str,
  cache_before: CacheProbe,
  cache_after: CacheProbe,
  errors: List[Str],
}

type MetricSummary = {median: Float, min: Float, max: Float, mean: Float, sd: Float}

type LoadAvg = {fifteen: Float, five: Float, one: Float}

type CellSummary = {
  backend: Str,
  state: Str,
  cache: Str,
  workload: Str,
  concurrency: Int,
  reps: Int,
  busy: Bool,
  loadavg_min_one: Float,
  loadavg_max_one: Float,
  validated_total: Int,
  failure_total: Int,
  throughput_per_hour: MetricSummary,
  p50_ms: MetricSummary,
  p95_ms: MetricSummary,
  pooled_p50_ms: Float,
  pooled_p95_ms: Float,
  barrier_to_dispatch_p50_ms: MetricSummary,
  vmm_cpu_seconds_per_guest: MetricSummary,
  helper_cpu_seconds_per_guest: MetricSummary,
  supervisor_cpu_seconds_per_guest: MetricSummary,
  total_cpu_seconds_per_guest: MetricSummary,
  vmhwm_bytes_per_guest: MetricSummary,
  pss_bytes_per_guest: MetricSummary,
  write_bytes_per_guest: MetricSummary,
  write_disk_bytes_per_guest: MetricSummary,
  mem_available_before_bytes: MetricSummary,
  mem_available_peak_bytes: MetricSummary,
  mem_available_after_bytes: MetricSummary,
  cache_effective: Str,
  cache_detail: Str,
  snapshot_setup_ms: Float?,
  snapshot_state_bytes: Int?,
  snapshot_allocated_bytes: Int?,
  errors: List[Str],
  rep_rows: List[RepResult],
}

type BenchOutput = {
  schema: Int,
  generated_unix_ns: Int,
  host: Str,
  kernel_source_path: Str,
  kernel_path: Str,
  kernel_sha256: Str,
  initramfs_sha256: Str,
  guest: Str,
  assets_manifest: Str,
  guest_workload_hash: Str,
  workloads_included: List[Str],
  admit_load_max: Float,
  admit_mem_pct: Float,
  qemu_version: Str,
  firecracker_version: Str,
  vcpus: Int,
  memory_mib: Int,
  boot_args: Str,
  boot_args_by_backend: List[Str],
  backend_configs: List[BackendConfig],
  order_seed: Int,
  cache_states: List[Str],
  repetitions: Int,
  busy_host: Bool,
  backend_errors: List[Str],
  skipped_cells: List[SkippedCell],
  cells: List[CellSummary],
}

proc parse_int_value(text: Str, fallback: Int) -> Int {
  match text.parse_int() {
    Ok(value) => value
    Err(_) => fallback
  }
}

proc parse_float_value(text: Str, fallback: Float) -> Float {
  match text.parse_float() {
    Ok(value) => value
    Err(_) => fallback
  }
}

proc parse_options(argv: List[Str]) -> Result[Options, Error] {
  var reps = 5
  var backends = ["q35", "microvm", "firecracker"]
  var states = ["cold", "restore"]
  var caches = ["warm", "cold"]
  var workloads = ["fnv", "metadata", "ipc"]
  var concs = [1, 2, 4, 8, 16, 32]
  var seed = 0
  var timeout_ms = 60000
  var out_path = "benchmarks/vm-backends/results.json"
  var work = ".work/vm-bench"
  var admit_load_max = 6.0
  var admit_mem_pct = 25.0
  var admit_wait_ms = 21600000
  var at = 0
  while at < argv.len() {
    let flag = argv[at]
    if flag == "--reps" and at + 1 < argv.len() {
      at += 1
      reps = parse_int_value(argv[at], -1)
      guard reps > 0 else { fail "--reps must be positive" }
    } else if flag == "--backends" and at + 1 < argv.len() {
      at += 1
      backends = argv[at].split(",")
    } else if flag == "--states" and at + 1 < argv.len() {
      at += 1
      states = argv[at].split(",")
    } else if flag == "--cache" and at + 1 < argv.len() {
      at += 1
      caches = argv[at].split(",")
    } else if flag == "--workloads" and at + 1 < argv.len() {
      at += 1
      workloads = argv[at].split(",")
    } else if flag == "--concurrency" and at + 1 < argv.len() {
      at += 1
      concs = [parse_int_value(part, 0) for part in argv[at].split(",")]
      for value in concs {
        guard value > 0 else { fail "--concurrency values must be positive integers" }
      }
    } else if flag == "--seed" and at + 1 < argv.len() {
      at += 1
      seed = parse_int_value(argv[at], -1)
      guard seed > 0 else { fail "--seed must be a positive integer" }
    } else if flag == "--timeout-ms" and at + 1 < argv.len() {
      at += 1
      timeout_ms = parse_int_value(argv[at], -1)
      guard timeout_ms > 0 else { fail "--timeout-ms must be positive" }
    } else if flag == "--out" and at + 1 < argv.len() {
      at += 1
      out_path = argv[at]
    } else if flag == "--work" and at + 1 < argv.len() {
      at += 1
      work = argv[at]
    } else if flag == "--admit-load-max" and at + 1 < argv.len() {
      at += 1
      admit_load_max = parse_float_value(argv[at], -1.0)
      guard admit_load_max > 0.0 else { fail "--admit-load-max must be positive" }
    } else if flag == "--admit-mem-pct" and at + 1 < argv.len() {
      at += 1
      admit_mem_pct = parse_float_value(argv[at], -1.0)
      guard admit_mem_pct >= 0.0 and admit_mem_pct < 100.0 else { fail "--admit-mem-pct must be in [0, 100)" }
    } else if flag == "--admit-wait-ms" and at + 1 < argv.len() {
      at += 1
      admit_wait_ms = parse_int_value(argv[at], -1)
      guard admit_wait_ms >= 0 else { fail "--admit-wait-ms must not be negative" }
    } else {
      fail f"unknown or incomplete option: {flag}"
    }
    at += 1
  }
  for backend in backends {
    guard backend in ["q35", "microvm", "firecracker"] else { fail f"unknown backend: {backend}" }
  }
  for state in states {
    guard state in ["cold", "restore"] else { fail f"unknown state: {state}" }
  }
  for cache in caches {
    guard cache in ["warm", "cold"] else { fail f"unknown cache state: {cache}" }
  }
  for workload in workloads {
    guard workload in ["fnv", "metadata", "ipc", "xsh-shard", "crabc-fixtures", "cargo-build"] else { fail f"unknown workload: {workload}" }
  }
  Ok(Options(reps:, backends:, states:, caches:, workloads:, concs:, seed:, timeout_ms:, out: out_path, work:, admit_load_max:, admit_mem_pct:, admit_wait_ms:))
}

proc workload_specs() -> Result[List[WorkloadSpec], Error] {
  Ok([
    WorkloadSpec(name: "fnv", dispatch: "fnv", marker: "BENCH_WORK_OK id=fnv hash=5a7c9dc5", guest: "core"),
    WorkloadSpec(name: "metadata", dispatch: "metadata", marker: "BENCH_WORK_OK id=metadata files=512 bytes=8192 hash=541b2645", guest: "core"),
    WorkloadSpec(name: "ipc", dispatch: "ipc", marker: "BENCH_WORK_OK id=ipc messages=4096 checksum=136f6dc5", guest: "core"),
    WorkloadSpec(name: "xsh-shard", dispatch: "xsh-shard", marker: "BENCH_WORK_OK id=xsh-shard modules=7 passed=131", guest: "xsh"),
    WorkloadSpec(name: "crabc-fixtures", dispatch: "crabc-fixtures", marker: "BENCH_WORK_OK id=crabc-fixtures tests=125", guest: "crabc"),
    WorkloadSpec(name: "cargo-build", dispatch: "cargo-build", marker: "BENCH_WORK_OK id=cargo-build example=hello output=HELLO-WORLD", guest: "cargo"),
  ])
}

## Guest RAM per image: the core guest is the matched 256 MiB one; the real
## workloads need what their tools hold in memory.
proc guest_mem_mib(guest: Str) -> Int {
  if guest == "xsh" {
    return 512
  }
  if guest == "cargo" {
    return 1536
  }
  256
}

proc workload_guest(name: Str) -> Result[Str, Error] {
  let specs = workload_specs()?
  for spec in specs {
    if spec.name == name {
      return Ok(spec.guest)
    }
  }
  fail f"unknown workload guest: {name}"
}

proc workload_marker(name: Str) -> Result[Str, Error] {
  let specs = workload_specs()?
  for spec in specs {
    if spec.name == name {
      return Ok(spec.marker)
    }
  }
  fail f"unknown workload marker: {name}"
}

proc backend_code(backend: Str) -> Str {
  if backend == "q35" {
    return "q"
  }
  if backend == "microvm" {
    return "m"
  }
  "f"
}

proc state_code(state: Str) -> Str {
  if state == "cold" {
    "c"
  } else {
    "r"
  }
}

proc cache_code(cache: Str) -> Str {
  if cache == "warm" {
    "w"
  } else {
    "c"
  }
}

proc workload_code(workload: Str) -> Str {
  if workload == "fnv" {
    return "f"
  }
  if workload == "metadata" {
    return "m"
  }
  if workload == "ipc" {
    return "i"
  }
  if workload == "crabc-fixtures" {
    return "c"
  }
  if workload == "cargo-build" {
    return "g"
  }
  "x"
}

proc boot_args_for(backend: Str) -> Str {
  BOOT_ARGS
}

proc sha256_text_of_file(image: Path) [fs, error] -> Result[Str, Error] {
  let digest = hash.sha256(image)?
  Ok(digest.hex())
}

proc build_guest(root: Path, image: Path, guest: Str) [fs, process, time, error] -> Result[Str, Error] {
  let sources = fp"{root}/benchmarks/vm-backends/guest"
  let init_source = fp"{sources}/init.c"
  let workload_source = fp"{sources}/workload.c"
  guard init_source.exists() and workload_source.exists() else {
    fail f"guest sources are missing under {sources}; run from the repository root"
  }
  let cc = process.which("gcc")?
  let staging = fp"{image}/guest/root"
  staging.remove()?
  fp"{staging}/bin".mkdir(parents: true)?
  fp"{staging}/dev".mkdir(parents: true)?
  fp"{staging}/proc".mkdir(parents: true)?
  fp"{staging}/sys".mkdir(parents: true)?
  fp"{staging}/tmp".mkdir(parents: true)?
  let init_bin = fp"{staging}/init"
  let workload_bin = fp"{staging}/bin/workload"
  let build_init = run.capture --text --timeout=120s $cc -static -O2 -Wall -Wextra -o $init_bin $init_source
  guard build_init.status.ok else { fail f"guest init build failed: {build_init.stderr.trim()}" }
  let build_workload = run.capture --text --timeout=120s $cc -static -O2 -Wall -Wextra -o $workload_bin $workload_source
  guard build_workload.status.ok else { fail f"workload build failed: {build_workload.stderr.trim()}" }
  fp"{staging}/hold".write("")?
  if guest != "core" {
    let assets = fp"{image}/assets/{guest}/root"
    guard assets.exists() else {
      fail f"guest assets for {guest} are missing; run benchmarks/vm-backends/assets.sh {guest}"
    }
    let copy_script = f"cp -a '{assets.display()}/.' '{staging.display()}/'"
    let overlay = run.capture --text --timeout=600s sh -c $copy_script
    guard overlay.status.ok else { fail f"guest assets copy failed: {overlay.stderr.trim()}" }
  }
  let output = fp"{image}/guest/initramfs.cpio.gz"
  let script = f"cd '{staging.display()}' && find . -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet | gzip -6 > '{output.display()}'"
  let pack = run.capture --text --timeout=120s sh -c $script
  guard pack.status.ok else { fail f"initramfs pack failed: {pack.stderr.trim()}" }
  guard output.exists() and output.metadata()?.size > 0 else { fail "initramfs was not created" }
  sha256_text_of_file(output)
}

proc ensure_firecracker(work: Path) [fs, process, env, net, time, error] -> Result[Path, Error] {
  let bin = fp"{work}/bin/firecracker"
  if bin.exists() {
    match sha256_text_of_file(bin) {
      Ok(digest) => {
        if digest == FIRECRACKER_BIN_SHA256 {
          return Ok(bin)
        }
      }
      Err(_) => {}
    }
    bin.remove()?
  }
  let tgz = fp"{work}/cache/firecracker-{FIRECRACKER_VERSION}-x86_64.tgz"
  fp"{work}/cache".mkdir(parents: true)?
  var have_tgz = false
  if tgz.exists() {
    match sha256_text_of_file(tgz) {
      Ok(digest) => {
        have_tgz = digest == FIRECRACKER_TGZ_SHA256
      }
      Err(_) => {}
    }
  }
  if !have_tgz {
    let curl = process.which("curl")?
    let url = FIRECRACKER_TGZ_URL
    let fetched = run.capture --text --timeout=600s $curl --fail --location --retry 3 --max-time 600 --output $tgz $url
    guard fetched.status.ok else { fail f"Firecracker download failed: {fetched.stderr.trim()}" }
  }
  let tgz_digest = sha256_text_of_file(tgz)?
  guard tgz_digest == FIRECRACKER_TGZ_SHA256 else {
    fail f"Firecracker archive sha256 mismatch: got {tgz_digest}"
  }
  let unpack = fp"{work}/cache/unpack"
  unpack.remove()?
  unpack.mkdir(parents: true)?
  let tar = process.which("tar")?
  let member = f"release-{FIRECRACKER_VERSION}-x86_64/firecracker-{FIRECRACKER_VERSION}-x86_64"
  let extracted = run.capture --text --timeout=120s $tar -xzf $tgz -C $unpack $member
  guard extracted.status.ok else { fail f"Firecracker archive extract failed: {extracted.stderr.trim()}" }
  let source = fp"{unpack}/{member}"
  fp"{work}/bin".mkdir(parents: true)?
  let staged = fp"{work}/bin/firecracker.stage"
  staged.remove()?
  let moved = run.capture --text --timeout=60s cp $source $staged
  guard moved.status.ok else { fail f"Firecracker copy failed: {moved.stderr.trim()}" }
  staged.chmod(0o755)?
  let digest = sha256_text_of_file(staged)?
  guard digest == FIRECRACKER_BIN_SHA256 else {
    fail f"Firecracker binary sha256 mismatch: got {digest}"
  }
  let renamed = run.capture --text --timeout=60s mv $staged $bin
  guard renamed.status.ok else { fail f"Firecracker install failed: {renamed.stderr.trim()}" }
  unpack.remove()?
  Ok(bin)
}

proc prepare_paths(root: Path, work: Path, guest: Str) [fs, process, env, net, time, error] -> Result[Paths, Error] {
  let absolute_root = path.absolute(root)?
  let absolute_work = path.absolute(work)?
  absolute_work.mkdir(parents: true)?
  let kernel_override = (e"VM_BENCH_KERNEL" ?? "").trim()
  let kernel_source = if kernel_override == "" { fp"{KERNEL_PATH}" } else { fp"{kernel_override}" }
  guard kernel_source.exists() else { fail f"kernel is missing: {kernel_source}" }
  let kernel_digest = sha256_text_of_file(kernel_source)?
  if kernel_override == "" {
    guard kernel_digest == KERNEL_SHA256 else {
      fail f"kernel sha256 mismatch for {kernel_source}: got {kernel_digest}, expected {KERNEL_SHA256}"
    }
  }
  ## Stage a byte-identical owned copy so unprivileged page-cache eviction can
  ## drop the kernel's pages in the cold-cache dimension.
  let kernel = fp"{absolute_work}/guest/kernel"
  kernel.parent().mkdir(parents: true)?
  if kernel.exists() {
    kernel.remove()?
  }
  let cp = process.which("cp")?
  let copied = run.capture --text --timeout=120s $cp $kernel_source $kernel
  guard copied.status.ok else { fail f"kernel copy failed: {copied.stderr.trim()}" }
  let staged_digest = sha256_text_of_file(kernel)?
  guard staged_digest == kernel_digest else {
    fail f"staged kernel sha256 mismatch: got {staged_digest}, expected {kernel_digest}"
  }
  let qemu_path = process.which("qemu-system-x86_64")?
  let qemu_version_out = run.capture --text $qemu_path --version
  let qemu_version = if qemu_version_out.status.ok { qemu_version_out.stdout.lines()[0] } else { "unknown" }
  let initramfs = fp"{absolute_work}/guest/initramfs.cpio.gz"
  let initramfs_digest = build_guest(absolute_root, absolute_work, guest)?
  let manifest = fp"{absolute_work}/assets/{guest}/manifest.txt"
  let assets_manifest = if guest != "core" and manifest.exists() { manifest.read_text()?.trim() } else { "" }
  let firecracker = ensure_firecracker(absolute_work)?
  let fc_version_out = run.capture --text $firecracker --version
  let fc_version = if fc_version_out.status.ok { fc_version_out.stdout.lines()[0] } else { "unknown" }
  let cc = process.which("gcc")?
  let cachectl = fp"{absolute_work}/bin/cachectl"
  cachectl.parent().mkdir(parents: true)?
  let cache_source = fp"{absolute_root}/benchmarks/vm-backends/cachectl.c"
  let build_cachectl = run.capture --text --timeout=120s $cc -O2 -Wall -Wextra -o $cachectl $cache_source
  guard build_cachectl.status.ok else { fail f"cachectl build failed: {build_cachectl.stderr.trim()}" }
  let nproc_bin = process.which("nproc")?
  let nproc_out = run.capture --text --timeout=10s $nproc_bin
  let nproc = if nproc_out.status.ok { parse_int_value(nproc_out.stdout.trim(), 1) } else { 1 }
  let units = system.execution_units()?
  let seed = bytes.from_text(f"{time.monotonic()?}")
  let run_id = seed.sha256().hex()[0..8]
  let runtime_root = fp".work/tmp/vb/{run_id}"
  runtime_root.mkdir(parents: true)?
  Ok(Paths(
    root: absolute_root,
    work: absolute_work,
    kernel: path.absolute(kernel)?,
    kernel_source: path.absolute(kernel_source)?,
    initramfs: path.absolute(initramfs)?,
    guest:,
    mem_mib: guest_mem_mib(guest),
    assets_manifest:,
    firecracker: path.absolute(firecracker)?,
    qemu: path.absolute(qemu_path)?,
    cachectl: path.absolute(cachectl)?,
    runtime_root:,
    run_id:,
    qemu_version:,
    firecracker_version: fc_version.trim(),
    initramfs_sha256: initramfs_digest,
    kernel_sha256: kernel_digest,
    nproc: if nproc > 0 { nproc } else { 1 },
    clk_tck: units.clock_ticks_per_second,
  ))
}

proc read_optional_text(target: Path) [fs, error] -> Str? {
  if !target.exists()? {
    return null
  }
  match target.read_text() {
    Ok(text) => text
    Err(_) => null
  }
}

proc read_key_int(text: Str, key: Str) -> Int {
  var value = 0
  for line in text.lines() {
    if line.starts_with(key) {
      let parts = line.words()
      if parts.len() >= 2 {
        value = parse_int_value(parts[1], value)
      }
    }
  }
  value
}

## The host keeps a quarter of its memory available during a wave: the bench shares the host with production guests and earlyoom acts below 15%.
proc read_mem_total_bytes() [fs, error] -> Result[Int, Error] {
  let text = fp"/proc/meminfo".read_text()?
  let kb = read_key_int(text, "MemTotal:")
  guard kb > 0 else { fail "MemTotal missing from /proc/meminfo" }
  Ok(kb * 1024)
}

proc read_mem_available_bytes() [fs, error] -> Result[Int, Error] {
  let text = fp"/proc/meminfo".read_text()?
  let kb = read_key_int(text, "MemAvailable:")
  guard kb > 0 else { fail "MemAvailable missing from /proc/meminfo" }
  Ok(kb * 1024)
}

proc current_mem_available() [fs, error] -> Int {
  match read_mem_available_bytes() {
    Ok(value) => value
    Err(_) => 0
  }
}

proc read_cpu_ticks_path(target: Path) [fs, error] -> Result[CpuTicks, Error] {
  let text = target.read_text()?
  let pieces = text.split(")")
  guard pieces.len() >= 2 else { fail f"malformed stat file: {target}" }
  let fields = pieces[1].words()
  guard fields.len() >= 15 else { fail f"truncated stat file: {target}" }
  let self_ticks = parse_int_value(fields[11], 0) + parse_int_value(fields[12], 0)
  let child_ticks = parse_int_value(fields[13], 0) + parse_int_value(fields[14], 0)
  Ok(CpuTicks(self_ticks:, child_ticks:))
}

proc read_self_cpu_ticks() [fs, error] -> Result[Int, Error] {
  let cpu = read_cpu_ticks_path(fp"/proc/self/stat")?
  Ok(cpu.self_ticks)
}

proc descendant_cpu_ticks(root_pid: Int) [fs, process, error] -> Result[Int, Error] {
  let all = process.list()?.collect()
  var frontier: List[Int] = [root_pid]
  var seen: List[Int] = [root_pid]
  var ticks = 0
  var round = 0
  while round < 16 and frontier.len() > 0 {
    round += 1
    var next: List[Int] = []
    for entry in all {
      if entry.parent_pid in frontier and !(entry.pid in seen) {
        seen += [entry.pid]
        next += [entry.pid]
        match read_cpu_ticks_path(fp"/proc/{entry.pid}/stat") {
          Ok(cpu) => {
            ticks += cpu.self_ticks + cpu.child_ticks
          }
          Err(_) => {}
        }
      }
    }
    frontier = next
  }
  Ok(ticks)
}

proc read_guest_stats(pid: Int, clk_tck: Int) [fs, process, error] -> Result[Stats, Error] {
  var vmhwm_kb = 0
  var pss_kb = 0
  var wchar = 0
  var wdisk = 0
  if let status_text = read_optional_text(fp"/proc/{pid}/status") {
    vmhwm_kb = read_key_int(status_text, "VmHWM:")
  }
  if let smaps_text = read_optional_text(fp"/proc/{pid}/smaps_rollup") {
    pss_kb = read_key_int(smaps_text, "Pss:")
  }
  if let io_text = read_optional_text(fp"/proc/{pid}/io") {
    wchar = read_key_int(io_text, "wchar:")
    wdisk = read_key_int(io_text, "write_bytes:")
  }
  let cpu = read_cpu_ticks_path(fp"/proc/{pid}/stat")?
  let helper_descendants = descendant_cpu_ticks(pid)?
  Ok(Stats(
    vmm_ticks: cpu.self_ticks,
    helper_ticks: cpu.child_ticks + helper_descendants,
    vmhwm_bytes: vmhwm_kb * 1024,
    pss_bytes: pss_kb * 1024,
    write_bytes: wchar,
    write_disk_bytes: wdisk,
  ))
}

proc log_tail(meta: GuestMeta) [fs, error] -> Str {
  var out = ""
  for target in [meta.console, meta.qemu_log, meta.vmm_log] {
    if let text = read_optional_text(target) {
      let cleaned = text.replace("\r", with: "").replace("\n", with: " | ")
      let piece = if cleaned.byte_len() > 320 {
        cleaned.byte_slice(cleaned.byte_len() - 320, 320)
      } else {
        cleaned
      }
      if piece != "" {
        out = if out == "" { piece } else { f"{out} || {piece}" }
      }
    }
  }
  out
}

proc wait_path_exists(target: Path, deadline_ns: Int, what: Str) [fs, time, error] -> Result[Unit, Error] {
  loop {
    if target.exists()? {
      return Ok(())
    }
    guard time.monotonic()? < deadline_ns else { fail f"timed out waiting for {what}: {target}" }
    time.sleep(1ms)?
  }
}

proc wait_marker_in_log(target: Path, marker: Str, deadline_ns: Int) [fs, time, error] -> Result[Unit, Error] {
  loop {
    if target.exists()? {
      let data = target.read_bytes()?
      if bytes.from_text(marker) in data {
        return Ok(())
      }
    }
    guard time.monotonic()? < deadline_ns else { fail f"timed out waiting for {marker}" }
    time.sleep(1ms)?
  }
}

proc file_has_marker(target: Path, marker: Str) [fs, error] -> Bool {
  if !target.exists()? {
    return false
  }
  match target.read_bytes() {
    Ok(data) => bytes.from_text(marker) in data
    Err(_) => false
  }
}

proc fd_write_all(fd: Int, payload: Bytes, deadline: Int) [net, process, time, error] -> Result[Unit, Error] {
  var offset = 0
  while offset < payload.len() {
    let left = deadline - time.monotonic()?
    guard left > 0 else { fail "descriptor deadline expired while writing" }
    let ready = unix.poll_fd(fd, ["writable"], timeout_ms: (left + 999999) / 1000000)?
    guard "writable" in ready else { fail "descriptor not writable" }
    let written = unix.write_fd(fd, payload.slice(offset))?
    guard written > 0 else { fail "descriptor closed while writing" }
    offset += written
  }
  Ok(())
}

proc fc_call(api: Path, method: Str, endpoint: Str, body: Str, timeout_ms: Int) [net, process, time, error] -> Result[Str, Error] {
  let deadline = time.monotonic()? + timeout_ms * 1000000
  let fd = unix.connect_stream(api, timeout: time.millis(timeout_ms))?
  defer unix.close_fd(fd)
  let request = f"{method} {endpoint} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  fd_write_all(fd, bytes.from_text(request), deadline)?
  var buffer = b""
  var header_end = -1
  var need = -1
  var content_length = -1
  loop {
    let left = deadline - time.monotonic()?
    guard left > 0 else { fail f"Firecracker API {method} {endpoint} timed out" }
    if header_end >= 0 and content_length >= 0 and buffer.len() >= need {
      break
    }
    if header_end >= 0 and content_length < 0 {
      break
    }
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: (left + 999999) / 1000000)?
    guard !ready.is_empty() else { fail f"Firecracker API {method} {endpoint} read timeout" }
    let part = unix.read_fd(fd, 65536)?
    if part.is_empty() {
      break
    }
    buffer = bytes.concat([buffer, part])
    if header_end < 0 {
      let sep = regex.find_bytes("\r\n\r\n", buffer)?
      if !sep.is_empty() {
        header_end = sep[0].start
        let head = buffer.slice(0, header_end).utf8()?
        for line in head.split("\r\n") {
          if line.lower().starts_with("content-length:") {
            content_length = parse_int_value(line.split(":")[1].trim(), -1)
          }
        }
        if content_length >= 0 {
          need = header_end + 4 + content_length
        }
      }
    }
  }
  guard header_end >= 0 else { fail f"Firecracker API {method} {endpoint} returned no HTTP headers" }
  let head = buffer.slice(0, header_end).utf8()?
  let status_line = head.split("\r\n")[0]
  let status = parse_int_value(status_line.split(" ")[1], 0)
  let body_end = if content_length >= 0 { header_end + 4 + content_length } else { buffer.len() }
  let body_text = if body_end > header_end + 4 { buffer.slice(header_end + 4, body_end).utf8()? } else { "" }
  guard status > 0 else { fail f"Firecracker API {method} {endpoint} returned a malformed response" }
  guard status < 400 else { fail f"Firecracker API {method} {endpoint} HTTP {status}: {body_text}" }
  Ok(body_text)
}

proc qemu_migration_status(qmp: Path) [net, process, time, error] -> Result[Str, Error] {
  let reply = vm.qmp_query(qmp, "query-migrate", {}, 10000)?
  let status_value = json.get(reply, ["status"], null)
  if status_value is Str {
    return Ok(status_value)
  }
  Ok("unknown")
}

proc qemu_argv(backend: Str, state: Str, dir: Path, ctx: Paths) [fs, net, error] -> Result[List[Str], Error] {
  let console = fp"{dir}/console.log"
  let qmp = fp"{dir}/q.sock"
  let serial = vm.console_argv(fp"{dir}/c.sock", console)?
  let machine = if backend == "q35" {
    "q35,accel=kvm"
  } else {
    "microvm,accel=kvm,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=on,acpi=off"
  }
  var argv = [
    ctx.qemu.display(),
    "-M", machine,
    "-cpu", "host",
    "-smp", f"{VCPUS}",
    "-m", f"{ctx.mem_mib}",
    "-kernel", ctx.kernel.display(),
    "-initrd", ctx.initramfs.display(),
    "-append", boot_args_for(backend),
    "-nodefaults",
    "-no-reboot",
    "-nographic",
    "-qmp", f"unix:{qmp.display()},server=on,wait=off",
  ]
  if backend == "q35" {
    argv += ["-vga", "none"]
  }
  argv += serial
  if state == "restore" {
    argv += ["-incoming", "defer"]
  }
  Ok(argv)
}

proc launch_qemu(backend: Str, state: Str, dir: Path, index: Int, ctx: Paths) [fs, process, net, time, error] -> Result[GuestMeta, Error] {
  let console = fp"{dir}/console.log"
  let qemu_log = fp"{dir}/qemu.log"
  let qmp = fp"{dir}/q.sock"
  let argv = qemu_argv(backend, state, dir, ctx)?
  let started = time.monotonic()?
  let guest = vm.start(ctx.qemu, argv, console, qemu_log)?
  Ok(GuestMeta(
    index:,
    backend:,
    dir:,
    console:,
    console_socket: fp"{dir}/c.sock",
    input_fd: -1,
    qemu_log:,
    vmm_log: qemu_log,
    qmp:,
    api: fp"{dir}/a.sock",
    handle: guest.handle,
    started_ns: started,
  ))
}

proc launch_firecracker(dir: Path, index: Int, ctx: Paths) [fs, process, env, net, time, error] -> Result[GuestMeta, Error] {
  let console = fp"{dir}/console.log"
  let stderr_log = fp"{dir}/qemu.log"
  let vmm_log = fp"{dir}/vmm.log"
  let api = fp"{dir}/a.sock"
  let fifo = fp"{dir}/stdin"
  if fifo.exists()? {
    fifo.remove()?
  }
  fs.mkfifo(fifo, 0o600)?
  let started = time.monotonic()?
  ## Open the FIFO read end inside the child shell so spawn itself cannot block
  ## before the writer end exists.
  let shell = process.which("sh")?
  let shell_argv = [
    "sh", "-c", "fifo=$1; shift; exec \"$@\" < \"$fifo\"", "sh", fifo.display(),
    ctx.firecracker.display(), "--api-sock", api.display(), "--log-path", vmm_log.display(), "--level", "Warning",
  ]
  let handle = spawn process.command_argv(
    shell,
    shell_argv,
    stdout: console,
    stderr: stderr_log,
  )?
  var fd = -1
  let open_deadline = started + 5000000000
  loop {
    match unix.open_fd(fifo, write: true, nonblock: true) {
      Ok(opened) => {
        fd = opened
        break
      }
      Err(e) => {
        let left = open_deadline - time.monotonic()?
        guard left > 0 else {
          let _ = handle.cancel(signal: "TERM", kill_after: 5s)
          fail f"Firecracker did not open stdin FIFO {fifo}: {e.message}"
        }
        time.sleep(1ms)?
      }
    }
  }
  Ok(GuestMeta(
    index:,
    backend: "firecracker",
    dir:,
    console:,
    console_socket: fifo,
    input_fd: fd,
    qemu_log: stderr_log,
    vmm_log:,
    qmp: fp"{dir}/q.sock",
    api:,
    handle:,
    started_ns: started,
  ))
}

proc launch_guest(backend: Str, state: Str, dir: Path, index: Int, ctx: Paths) [fs, process, env, net, time, error] -> Result[GuestMeta, Error] {
  if backend == "firecracker" {
    return launch_firecracker(dir, index, ctx)
  }
  launch_qemu(backend, state, dir, index, ctx)
}

proc stop_guest(backend: Str, meta: GuestMeta) [process, error] -> Result[Unit, Error] {
  if meta.input_fd >= 0 {
    unix.close_fd(meta.input_fd)
  }
  if backend == "firecracker" {
    let _ = meta.handle.cancel(signal: "TERM", kill_after: 5s)?
    Ok(())
  } else {
    let qemu_guest = vm.Guest(handle: meta.handle, console_log: meta.console, qemu_log: meta.qemu_log)
    vm.stop(qemu_guest)
  }
}

proc stop_all(backend: Str, conc: Int, metas: Map[Int, GuestMeta]) [process, error] -> Result[Unit, Error] {
  var first_error: Str? = null
  for i in range(conc) {
    if i in metas {
      match stop_guest(backend, metas.get(i)?) {
        Ok(_) => {}
        Err(e) => {
          if first_error == null {
            first_error = e.message
          }
        }
      }
    }
  }
  if let problem = first_error {
    fail f"stopping guests failed: {problem}"
  }
  Ok(())
}

proc close_input_fds(fds: List[Int]) {
  for fd in fds {
    unix.close_fd(fd)
  }
}

proc cleanup_wave(backend: Str, conc: Int, metas: Map[Int, GuestMeta], qemu_fds: List[Int], cell_dir: Path) {
  close_input_fds(qemu_fds)
  let _ = stop_all(backend, conc, metas)
  let _ = cell_dir.remove()
}

proc firecracker_boot_source(ctx: Paths) -> Result[Str, Error] {
  json.encode({
    kernel_image_path: ctx.kernel.display(),
    initrd_path: ctx.initramfs.display(),
    boot_args: boot_args_for("firecracker"),
  })
}

proc firecracker_machine_config(ctx: Paths) -> Result[Str, Error] {
  json.encode({vcpu_count: VCPUS, mem_size_mib: ctx.mem_mib, smt: false})
}

proc activate_cold_firecracker(conc: Int, metas: Map[Int, GuestMeta], ctx: Paths, deadline_ns: Int) [fs, net, process, time, error] -> Result[Unit, Error] {
  for i in range(conc) {
    let meta = metas.get(i)?
    wait_path_exists(meta.api, deadline_ns, "Firecracker API socket")?
  }
  let boot_source = firecracker_boot_source(ctx)?
  let machine = firecracker_machine_config(ctx)?
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = fc_call(meta.api, "PUT", "/boot-source", boot_source, 5000)?
    let _ = fc_call(meta.api, "PUT", "/machine-config", machine, 5000)?
  }
  let start_body = json.encode({action_type: "InstanceStart"})?
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = fc_call(meta.api, "PUT", "/actions", start_body, 5000)?
  }
  Ok(())
}

proc activate_restore_firecracker(conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot, deadline_ns: Int) [fs, net, process, time, error] -> Result[Map[Int, Int], Error] {
  for i in range(conc) {
    let meta = metas.get(i)?
    wait_path_exists(meta.api, deadline_ns, "Firecracker API socket")?
  }
  let load_body = json.encode({
    snapshot_path: snap.state_path.display(),
    mem_backend: {backend_path: snap.mem_path, backend_type: "File"},
    enable_diff_snapshots: false,
    resume_vm: true,
  })?
  var resumed: Map[Int, Int] = map.empty()
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = fc_call(meta.api, "PUT", "/snapshot/load", load_body, 10000)?
    resumed = resumed.set(i, time.monotonic()?)
  }
  Ok(resumed)
}

proc firecracker_snapshot_create(backend: Str, dir: Path, index: Int, ctx: Paths, state_path: Path, mem_path: Path) [fs, net, process, env, time, error] -> Result[Snapshot, Error] {
  let started = time.monotonic()?
  let meta = launch_firecracker(dir, index, ctx)?
  let deadline_ns = started + 20000000000
  match wait_path_exists(meta.api, deadline_ns, "Firecracker API socket") {
    Ok(_) => {}
    Err(e) => {
      let _ = stop_guest(backend, meta)
      fail e.message
    }
  }
  let boot_source = firecracker_boot_source(ctx)?
  let machine = firecracker_machine_config(ctx)?
  let _ = fc_call(meta.api, "PUT", "/boot-source", boot_source, 5000)?
  let _ = fc_call(meta.api, "PUT", "/machine-config", machine, 5000)?
  let _ = fc_call(meta.api, "PUT", "/actions", json.encode({action_type: "InstanceStart"})?, 5000)?
  match wait_marker_in_log(meta.console, READY_MARKER, deadline_ns) {
    Ok(_) => {}
    Err(e) => {
      let _ = stop_guest(backend, meta)
      fail e.message
    }
  }
  let _ = fc_call(meta.api, "PATCH", "/vm", json.encode({state: "Paused"})?, 5000)?
  let paused_console = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
  if bytes.from_text(DONE_MARKER) in paused_console {
    let _ = stop_guest(backend, meta)
    fail "guest passed the snapshot barrier before it was paused"
  }
  let create_body = json.encode({
    snapshot_type: "Full",
    snapshot_path: state_path.display(),
    mem_file_path: mem_path.display(),
  })?
  let _ = fc_call(meta.api, "PUT", "/snapshot/create", create_body, 30000)?
  stop_guest(backend, meta)?
  guard state_path.exists()? and state_path.metadata()?.size > 0 else { fail "Firecracker vmstate file missing" }
  guard mem_path.exists()? and mem_path.metadata()?.size > 0 else { fail "Firecracker memory snapshot missing" }
  let state_bytes = state_path.metadata()?.size
  let mem_bytes = mem_path.metadata()?.size
  let mem_alloc = mem_path.du()?
  Ok(Snapshot(
    backend: "firecracker",
    state_path:,
    mem_path: mem_path.display(),
    state_bytes: state_bytes + mem_bytes,
    allocated_bytes: state_bytes + mem_alloc,
    setup_ms: (time.monotonic()? - started).float() / 1000000.0,
  ))
}

proc qemu_snapshot_create(backend: Str, dir: Path, index: Int, ctx: Paths, state_path: Path) [fs, net, process, time, error] -> Result[Snapshot, Error] {
  let started = time.monotonic()?
  let meta = launch_qemu(backend, "cold", dir, index, ctx)?
  let deadline_ns = started + 20000000000
  match wait_marker_in_log(meta.console, READY_MARKER, deadline_ns) {
    Ok(_) => {}
    Err(e) => {
      let _ = stop_guest(backend, meta)
      fail e.message
    }
  }
  let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("stop", "{}", vm.QmpMutation)], 30000)?
  let paused_console = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
  if bytes.from_text(DONE_MARKER) in paused_console {
    let _ = stop_guest(backend, meta)
    fail "guest passed the snapshot barrier before it was paused"
  }
  let migrate_args = json.encode({uri: f"file:{state_path.display()}"})?
  let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("migrate", migrate_args, vm.QmpMutation)], 30000)?
  let migrate_deadline = time.monotonic()? + 120000000000
  var done = false
  loop {
    let status = qemu_migration_status(meta.qmp)?
    if status == "completed" {
      done = true
      break
    }
    guard status != "failed" else { fail "QEMU migration failed" }
    guard time.monotonic()? < migrate_deadline else { fail "QEMU migration timed out" }
    time.sleep(2ms)?
  }
  guard done else { fail "QEMU migration did not complete" }
  stop_guest(backend, meta)?
  guard state_path.exists()? and state_path.metadata()?.size > 0 else { fail "QEMU migration state file missing" }
  let state_bytes = state_path.metadata()?.size
  let alloc = state_path.du()?
  Ok(Snapshot(
    backend:,
    state_path:,
    mem_path: "",
    state_bytes:,
    allocated_bytes: alloc,
    setup_ms: (time.monotonic()? - started).float() / 1000000.0,
  ))
}

proc create_snapshot_attempt(backend: Str, ctx: Paths, state_path: Path, mem_path: Path) [fs, net, process, env, time, error] -> Result[Snapshot, Error] {
  ## Keep the snapshot guest's sockets under the short runtime path so Unix
  ## socket addresses stay below the platform limit.
  let dir = fp"{ctx.runtime_root}/snap-{backend_code(backend)}/g"
  dir.remove()?
  dir.mkdir(parents: true)?
  if backend == "firecracker" {
    return firecracker_snapshot_create(backend, dir, 0, ctx, state_path, mem_path)
  }
  qemu_snapshot_create(backend, dir, 0, ctx, state_path)
}

proc create_snapshot(backend: Str, ctx: Paths) [fs, net, process, env, time, error] -> Result[Snapshot, Error] {
  let dir = fp"{ctx.work}/snap/{backend_code(backend)}"
  dir.remove()?
  dir.mkdir(parents: true)?
  let state_path = if backend == "firecracker" { fp"{dir}/vm.snap" } else { fp"{dir}/state.mig" }
  let mem_path = fp"{dir}/vm.mem"
  var last_error = ""
  var attempt = 0
  while attempt < 2 {
    attempt += 1
    match create_snapshot_attempt(backend, ctx, state_path, mem_path) {
      Ok(snap) => return Ok(snap)
      Err(e) => {
        last_error = e.message
        time.sleep(10ms)?
      }
    }
  }
  fail f"{backend} snapshot setup failed after 2 attempts: {last_error}"
}

proc activate_restore_qemu(conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot, deadline_ns: Int) [fs, net, process, time, error] -> Result[Map[Int, Int], Error] {
  for i in range(conc) {
    let meta = metas.get(i)?
    wait_path_exists(meta.qmp, deadline_ns, "QMP socket")?
  }
  let incoming_args = json.encode({uri: f"file:{snap.state_path.display()}"})?
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("migrate-incoming", incoming_args, vm.QmpMutation)], 5000)?
  }
  var resumed: Map[Int, Int] = map.empty()
  let load_deadline = time.monotonic()? + 30000000000
  loop {
    var pending = 0
    for i in range(conc) {
      if !(i in resumed) {
        let meta = metas.get(i)?
        match qemu_migration_status(meta.qmp) {
          Ok(status) => {
            if status == "completed" {
              let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("cont", "{}", vm.QmpMutation)], 5000)?
              resumed = resumed.set(i, time.monotonic()?)
            } else if status == "failed" {
              fail f"QEMU incoming migration failed on guest {i}"
            } else {
              pending += 1
            }
          }
          Err(_) => {
            pending += 1
          }
        }
      }
    }
    if pending == 0 {
      break
    }
    guard time.monotonic()? < load_deadline else { fail "QEMU incoming migration timed out" }
    time.sleep(2ms)?
  }
  Ok(resumed)
}

proc placeholder_snapshot() -> Snapshot {
  Snapshot(
    backend: "",
    state_path: fp"/nonexistent",
    mem_path: "",
    state_bytes: 0,
    allocated_bytes: 0,
    setup_ms: 0.0,
  )
}

proc activate_wave(backend: Str, state: Str, conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot?, ctx: Paths, deadline_ns: Int) [fs, net, process, env, time, error] -> Result[Map[Int, Int], Error] {
  if backend == "firecracker" and state == "cold" {
    activate_cold_firecracker(conc, metas, ctx, deadline_ns)?
    var none: Map[Int, Int] = map.empty()
    return Ok(none)
  }
  if backend == "firecracker" and state == "restore" {
    guard snap != null else { fail "missing Firecracker snapshot" }
    let chosen = snap ?? placeholder_snapshot()
    return activate_restore_firecracker(conc, metas, chosen, deadline_ns)
  }
  if state == "restore" {
    guard snap != null else { fail "missing QEMU snapshot" }
    let chosen = snap ?? placeholder_snapshot()
    return activate_restore_qemu(conc, metas, chosen, deadline_ns)
  }
  var none: Map[Int, Int] = map.empty()
  Ok(none)
}

proc empty_file_cache() -> FileCache {
  FileCache(path: "", size_bytes: 0, resident_bytes: 0)
}

proc empty_cache_probe() -> CacheProbe {
  CacheProbe(
    kernel: empty_file_cache(),
    initramfs: empty_file_cache(),
    snapshot: empty_file_cache(),
    total_size_bytes: 0,
    total_resident_bytes: 0,
  )
}

proc cache_paths(state: Str, snap: Snapshot?, ctx: Paths) -> List[Path] {
  var paths: List[Path] = [ctx.kernel, ctx.initramfs]
  if state == "restore" and snap != null {
    let chosen = snap ?? placeholder_snapshot()
    paths += [chosen.state_path]
    if chosen.mem_path != "" {
      paths += [fp"{chosen.mem_path}"]
    }
  }
  paths
}

proc probe_file_cache(target: Path, ctx: Paths) [fs, process, time, error] -> Result[FileCache, Error] {
  if !target.exists()? {
    return Ok(FileCache(path: target.display(), size_bytes: 0, resident_bytes: 0))
  }
  let size = target.metadata()?.size
  let helper = ctx.cachectl
  let read = run.capture --text --timeout=120s $helper resident $target
  guard read.status.ok else { fail f"cachectl resident {target} failed: {read.stderr.trim()}" }
  let resident = parse_int_value(read.stdout.trim(), -1)
  guard resident >= 0 else { fail f"cachectl resident {target} returned: {read.stdout.trim()}" }
  Ok(FileCache(path: target.display(), size_bytes: size, resident_bytes: resident))
}

proc probe_cache(state: Str, snap: Snapshot?, ctx: Paths) [fs, process, time, error] -> Result[CacheProbe, Error] {
  let kernel = probe_file_cache(ctx.kernel, ctx)?
  let initramfs = probe_file_cache(ctx.initramfs, ctx)?
  var snapshot_cache = empty_file_cache()
  if state == "restore" and snap != null {
    let chosen = snap ?? placeholder_snapshot()
    let state_probe = probe_file_cache(chosen.state_path, ctx)?
    var combined_path = state_probe.path
    var combined_size = state_probe.size_bytes
    var combined_resident = state_probe.resident_bytes
    if chosen.mem_path != "" {
      let mem_probe = probe_file_cache(fp"{chosen.mem_path}", ctx)?
      combined_path = f"{combined_path},{mem_probe.path}"
      combined_size += mem_probe.size_bytes
      combined_resident += mem_probe.resident_bytes
    }
    snapshot_cache = FileCache(path: combined_path, size_bytes: combined_size, resident_bytes: combined_resident)
  }
  Ok(CacheProbe(
    kernel:,
    initramfs:,
    snapshot: snapshot_cache,
    total_size_bytes: kernel.size_bytes + initramfs.size_bytes + snapshot_cache.size_bytes,
    total_resident_bytes: kernel.resident_bytes + initramfs.resident_bytes + snapshot_cache.resident_bytes,
  ))
}

proc prepare_cache(state: Str, cache: Str, snap: Snapshot?, ctx: Paths) [fs, process, time, error] -> Result[CachePrep, Error] {
  let helper = ctx.cachectl
  if cache == "warm" {
    let initial = probe_cache(state, snap, ctx)?
    if initial.total_resident_bytes < initial.total_size_bytes {
      for target in cache_paths(state, snap, ctx) {
        if target.exists()? {
          let read = run.capture --text --timeout=120s $helper warm $target
          if !read.status.ok {
            fail f"cachectl warm {target} failed: {read.stderr.trim()}"
          }
        }
      }
    }
    let before = probe_cache(state, snap, ctx)?
    return Ok(CachePrep(requested: "warm", effective: "warm", detail: "input files warmed in page cache", before:))
  }
  var problems: List[Str] = []
  for target in cache_paths(state, snap, ctx) {
    if target.exists()? {
      let evicted = run.capture --text --timeout=120s $helper evict $target
      if !evicted.status.ok {
        problems += [f"evict {target}: {evicted.stderr.trim()}"]
      }
    }
  }
  let before = probe_cache(state, snap, ctx)?
  if !problems.is_empty() {
    return Ok(CachePrep(requested: "cold", effective: "warm-only", detail: problems.join("; "), before:))
  }
  if before.total_resident_bytes > 0 {
    return Ok(CachePrep(
      requested: "cold",
      effective: "warm-only",
      detail: f"eviction left {before.total_resident_bytes} of {before.total_size_bytes} input bytes resident",
      before:,
    ))
  }
  Ok(CachePrep(requested: "cold", effective: "cold", detail: "evicted kernel, initramfs and snapshot inputs", before:))
}

proc sample_mem_available(fallback: Int) [fs, error] -> Int {
  match read_mem_available_bytes() {
    Ok(value) => if value > 0 and value < fallback { value } else { fallback }
    Err(_) => fallback
  }
}

proc wait_for_barriers(conc: Int, metas: Map[Int, GuestMeta], deadline_ns: Int) [fs, process, time, error] -> Result[Map[Int, Int], Error] {
  var ready: Map[Int, Int] = map.empty()
  loop {
    let now = time.monotonic()?
    for i in range(conc) {
      if i in ready {
        continue
      }
      let meta = metas.get(i)?
      let data = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
      if bytes.from_text(READY_MARKER) in data {
        ready = ready.set(i, now)
        continue
      }
      var reason = ""
      for marker in FAIL_MARKERS {
        if bytes.from_text(marker) in data {
          reason = marker
        }
      }
      if reason == "" and !fp"/proc/{meta.handle.pid}".exists()? {
        reason = "process exited before barrier"
      }
      if reason != "" {
        let tail = log_tail(meta)
        fail f"guest {i} failed before barrier: {reason}: {tail}"
      }
    }
    if ready.len() >= conc {
      break
    }
    guard now < deadline_ns else { fail "timed out waiting for guest barriers" }
    time.sleep(2ms)?
  }
  Ok(ready)
}

proc run_wave(
  backend: Str,
  state: Str,
  workload: Str,
  cache: Str,
  conc: Int,
  cell_tag: Str,
  snap: Snapshot?,
  ctx: Paths,
  timeout_ms: Int,
) [fs, net, process, env, time, error] -> Result[WaveOutcome, Error] {
  let expected_marker = workload_marker(workload)?
  let prep = prepare_cache(state, cache, snap, ctx)?
  let cell_dir = fp"{ctx.runtime_root}/{cell_tag}"
  cell_dir.remove()?
  cell_dir.mkdir(parents: true)?
  let mem_before = read_mem_available_bytes()?
  var mem_peak = mem_before
  let self_before = read_self_cpu_ticks()?
  let wave_start = time.monotonic()?
  let deadline_ns = wave_start + timeout_ms * 1000000
  var metas: Map[Int, GuestMeta] = map.empty()
  var qemu_fds: List[Int] = []
  for i in range(conc) {
    let dir = fp"{cell_dir}/{i}"
    dir.mkdir(parents: true)?
    match launch_guest(backend, state, dir, i, ctx) {
      Ok(meta) => metas = metas.set(i, meta)
      Err(e) => {
        cleanup_wave(backend, conc, metas, qemu_fds, cell_dir)
        fail f"launch failed on guest {i}: {e.message}"
      }
    }
  }
  var resumed: Map[Int, Int] = map.empty()
  match activate_wave(backend, state, conc, metas, snap, ctx, deadline_ns) {
    Ok(times) => resumed = times
    Err(e) => {
      cleanup_wave(backend, conc, metas, qemu_fds, cell_dir)
      fail f"activation failed: {e.message}"
    }
  }
  mem_peak = sample_mem_available(mem_peak)
  var barrier_times: Map[Int, Int] = map.empty()
  if state == "cold" {
    match wait_for_barriers(conc, metas, deadline_ns) {
      Ok(times) => barrier_times = times
      Err(e) => {
        cleanup_wave(backend, conc, metas, qemu_fds, cell_dir)
        fail f"barrier failed: {e.message}"
      }
    }
  } else {
    barrier_times = resumed
  }
  mem_peak = sample_mem_available(mem_peak)
  var dispatch_times: Map[Int, Int] = map.empty()
  var dispatch_ok = true
  var dispatch_error = ""
  for i in range(conc) {
    if !dispatch_ok {
      break
    }
    let meta = metas.get(i)?
    let payload = bytes.from_text(f"RUN {workload}\n")
    if backend == "firecracker" {
      match fd_write_all(meta.input_fd, payload, deadline_ns) {
        Ok(_) => {}
        Err(e) => {
          dispatch_ok = false
          dispatch_error = e.message
        }
      }
    } else {
      match wait_path_exists(meta.console_socket, deadline_ns, "QEMU console socket") {
        Ok(_) => {
          match unix.connect_stream(meta.console_socket, timeout: time.millis(2000)) {
            Ok(fd) => {
              qemu_fds += [fd]
              match fd_write_all(fd, payload, deadline_ns) {
                Ok(_) => {}
                Err(e) => {
                  dispatch_ok = false
                  dispatch_error = e.message
                }
              }
            }
            Err(e) => {
              dispatch_ok = false
              dispatch_error = e.message
            }
          }
        }
        Err(e) => {
          dispatch_ok = false
          dispatch_error = e.message
        }
      }
    }
    if dispatch_ok {
      dispatch_times = dispatch_times.set(i, time.monotonic()?)
    }
  }
  if !dispatch_ok {
    cleanup_wave(backend, conc, metas, qemu_fds, cell_dir)
    fail f"dispatch failed: {dispatch_error}"
  }
  var done: Map[Int, Int] = map.empty()
  var sampled: Map[Int, Stats] = map.empty()
  var failed: Map[Int, Str] = map.empty()
  var next_mem_probe = time.monotonic()?
  loop {
    let now = time.monotonic()?
    if now >= next_mem_probe {
      mem_peak = sample_mem_available(mem_peak)
      next_mem_probe = now + 10000000
    }
    for i in range(conc) {
      if i in done or i in failed {
        continue
      }
      let meta = metas.get(i)?
      let data = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
      if bytes.from_text(expected_marker) in data and bytes.from_text(DONE_MARKER) in data {
        match read_guest_stats(meta.handle.pid, ctx.clk_tck) {
          Ok(stats) => {
            sampled = sampled.set(i, stats)
            done = done.set(i, now)
          }
          Err(e) => {
            failed = failed.set(i, f"stats read failed: {e.message}")
          }
        }
        continue
      }
      var reason = ""
      for marker in FAIL_MARKERS {
        if bytes.from_text(marker) in data {
          reason = marker
        }
      }
      if reason == "" and !fp"/proc/{meta.handle.pid}".exists()? {
        reason = "process exited before the completion marker"
      }
      if reason != "" {
        let tail = log_tail(meta)
        failed = failed.set(i, f"{reason}: {tail}")
      }
    }
    if done.len() + failed.len() >= conc {
      break
    }
    if now >= deadline_ns {
      for i in range(conc) {
        if !(i in done) and !(i in failed) {
          let meta = metas.get(i)?
          failed = failed.set(i, f"timeout after {timeout_ms} ms: {log_tail(meta)}")
        }
      }
      break
    }
    time.sleep(2ms)?
  }
  let marker_wall = time.monotonic()?
  mem_peak = sample_mem_available(mem_peak)
  close_input_fds(qemu_fds)
  let stop_result = stop_all(backend, conc, metas)
  let stopped = time.monotonic()?
  let mem_after = read_mem_available_bytes()?
  let self_after = read_self_cpu_ticks()?
  let cache_after = probe_cache(state, snap, ctx)?
  var results: List[GuestResult] = []
  var errors: List[Str] = []
  for i in range(conc) {
    let meta = metas.get(i)?
    let barrier_at = barrier_times.get(i) ?? meta.started_ns
    let dispatch_at = dispatch_times.get(i) ?? meta.started_ns
    if i in done {
      let stats = sampled.get(i)?
      let completed_at = done.get(i)?
      results += [GuestResult(
        index: i,
        completed: true,
        latency_ms: (completed_at - meta.started_ns).float() / 1000000.0,
        barrier_to_dispatch_ms: (dispatch_at - barrier_at).float() / 1000000.0,
        vmm_cpu_seconds: stats.vmm_ticks.float() / ctx.clk_tck.float(),
        helper_cpu_seconds: stats.helper_ticks.float() / ctx.clk_tck.float(),
        vmhwm_bytes: stats.vmhwm_bytes,
        pss_bytes: stats.pss_bytes,
        write_bytes: stats.write_bytes,
        write_disk_bytes: stats.write_disk_bytes,
        error: null,
      )]
    } else {
      let reason = failed.get(i) ?? "unknown failure"
      errors += [f"guest {i}: {reason}"]
      results += [GuestResult(
        index: i,
        completed: false,
        latency_ms: 0.0,
        barrier_to_dispatch_ms: 0.0,
        vmm_cpu_seconds: 0.0,
        helper_cpu_seconds: 0.0,
        vmhwm_bytes: 0,
        pss_bytes: 0,
        write_bytes: 0,
        write_disk_bytes: 0,
        error: reason,
      )]
    }
  }
  let _ = cell_dir.remove()
  stop_result?
  Ok(WaveOutcome(
    started_ns: wave_start,
    marker_wall_ns: marker_wall,
    stopped_ns: stopped,
    results:,
    errors:,
    mem_available_before_bytes: mem_before,
    mem_available_peak_bytes: mem_peak,
    mem_available_after_bytes: mem_after,
    supervisor_cpu_seconds: (self_after - self_before).float() / ctx.clk_tck.float(),
    cache_requested: prep.requested,
    cache_effective: prep.effective,
    cache_detail: prep.detail,
    cache_before: prep.before,
    cache_after:,
  ))
}

proc percentile(sorted: List[Float], p: Float) -> Result[Float, Error] {
  let n = sorted.len()
  guard n > 0 else { fail "percentile of an empty list" }
  if n == 1 {
    return Ok(sorted[0])
  }
  let position = (n - 1).float() * p / 100.0
  let low = position.floor()?
  let high = if low + 1 < n { low + 1 } else { n - 1 }
  let fraction = position - low.float()
  Ok(sorted[low] + (sorted[high] - sorted[low]) * fraction)
}

proc summarize(values: List[Float]) -> Result[MetricSummary, Error] {
  guard !values.is_empty() else { fail "cannot summarize no values" }
  let sorted = values.to_queue() |> sort |> collect()
  let n = sorted.len()
  var total = 0.0
  for value in values {
    total = total + value
  }
  let mean = total / n.float()
  var squares = 0.0
  for value in values {
    let diff = value - mean
    squares = squares + diff * diff
  }
  let sd = if n > 1 { (squares / (n.float() - 1.0)).sqrt() } else { 0.0 }
  let median = percentile(sorted, 50.0)?
  Ok(MetricSummary(median:, min: sorted[0], max: sorted[n - 1], mean:, sd:))
}

proc zero_summary() -> MetricSummary {
  MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0)
}

proc make_rep(
  backend: Str,
  state: Str,
  cache: Str,
  workload: Str,
  conc: Int,
  rep: Int,
  order_seed: Int,
  order_position: Int,
  round_order: List[Str],
  outcome: WaveOutcome,
  load_start: LoadAvg,
  load_end: LoadAvg,
  admission: Admission,
) [fs, time, error] -> Result[RepResult, Error] {
  var latencies: List[Float] = []
  var barrier_to_dispatches: List[Float] = []
  var vmm_cpus: List[Float] = []
  var helper_cpus: List[Float] = []
  var vmhwms: List[Float] = []
  var psss: List[Float] = []
  var writes: List[Float] = []
  var disk_writes: List[Float] = []
  var completed = 0
  var failures = 0
  let errors = outcome.errors
  for result in outcome.results {
    if result.completed {
      completed += 1
      latencies += [result.latency_ms]
      barrier_to_dispatches += [result.barrier_to_dispatch_ms]
      vmm_cpus += [result.vmm_cpu_seconds]
      helper_cpus += [result.helper_cpu_seconds]
      vmhwms += [result.vmhwm_bytes.float()]
      psss += [result.pss_bytes.float()]
      writes += [result.write_bytes.float()]
      disk_writes += [result.write_disk_bytes.float()]
    } else {
      failures += 1
    }
  }
  let wall_ms = (outcome.stopped_ns - outcome.started_ns).float() / 1000000.0
  let marker_wall_ms = (outcome.marker_wall_ns - outcome.started_ns).float() / 1000000.0
  let teardown_ms = (outcome.stopped_ns - outcome.marker_wall_ns).float() / 1000000.0
  let sorted_latencies = latencies.to_queue() |> sort |> collect()
  let sorted_barrier = barrier_to_dispatches.to_queue() |> sort |> collect()
  var p50 = 0.0
  var p95 = 0.0
  var min_latency = 0.0
  var max_latency = 0.0
  var barrier_p50 = 0.0
  var barrier_max = 0.0
  var vmm_cpu_per = 0.0
  var helper_cpu_per = 0.0
  var supervisor_cpu_per = 0.0
  var total_cpu_per = 0.0
  var vmhwm_per = 0.0
  var pss_per = 0.0
  var write_per = 0.0
  var disk_write_per = 0.0
  if completed > 0 {
    p50 = percentile(sorted_latencies, 50.0)?
    p95 = percentile(sorted_latencies, 95.0)?
    min_latency = sorted_latencies[0]
    max_latency = sorted_latencies[completed - 1]
    barrier_p50 = percentile(sorted_barrier, 50.0)?
    barrier_max = sorted_barrier[completed - 1]
    var vmm_sum = 0.0
    var helper_sum = 0.0
    var vmhwm_sum = 0.0
    var pss_sum = 0.0
    var write_sum = 0.0
    var disk_write_sum = 0.0
    for value in vmm_cpus {
      vmm_sum = vmm_sum + value
    }
    for value in helper_cpus {
      helper_sum = helper_sum + value
    }
    for value in vmhwms {
      vmhwm_sum = vmhwm_sum + value
    }
    for value in psss {
      pss_sum = pss_sum + value
    }
    for value in writes {
      write_sum = write_sum + value
    }
    for value in disk_writes {
      disk_write_sum = disk_write_sum + value
    }
    vmm_cpu_per = vmm_sum / completed.float()
    helper_cpu_per = helper_sum / completed.float()
    supervisor_cpu_per = outcome.supervisor_cpu_seconds / completed.float()
    total_cpu_per = (vmm_sum + helper_sum + outcome.supervisor_cpu_seconds) / completed.float()
    vmhwm_per = vmhwm_sum / completed.float()
    pss_per = pss_sum / completed.float()
    write_per = write_sum / completed.float()
    disk_write_per = disk_write_sum / completed.float()
  }
  let throughput = if wall_ms > 0.0 { completed.float() * 3600000.0 / wall_ms } else { 0.0 }
  let busy = load_start.one > 8.0 or load_end.one > 8.0
  Ok(RepResult(
    backend:,
    state:,
    cache:,
    workload:,
    concurrency: conc,
    rep:,
    order_seed:,
    order_position:,
    round_order:,
    loadavg_one: load_start.one,
    loadavg_five: load_start.five,
    loadavg_fifteen: load_start.fifteen,
    loadavg_end_one: load_end.one,
    busy:,
    admit_load_one: admission.load_one,
    admit_mem_available_pct: admission.mem_available_pct,
    admit_wait_ms: admission.waited_ms,
    wall_ms:,
    marker_wall_ms:,
    teardown_ms:,
    barrier_to_dispatch_p50_ms: barrier_p50,
    barrier_to_dispatch_max_ms: barrier_max,
    completed:,
    failures:,
    throughput_per_hour: throughput,
    p50_ms: p50,
    p95_ms: p95,
    min_latency_ms: min_latency,
    max_latency_ms: max_latency,
    vmm_cpu_seconds_per_guest: vmm_cpu_per,
    helper_cpu_seconds_per_guest: helper_cpu_per,
    supervisor_cpu_seconds: outcome.supervisor_cpu_seconds,
    supervisor_cpu_seconds_per_guest: supervisor_cpu_per,
    total_cpu_seconds_per_guest: total_cpu_per,
    vmhwm_bytes_per_guest: vmhwm_per,
    pss_bytes_per_guest: pss_per,
    write_bytes_per_guest: write_per,
    write_disk_bytes_per_guest: disk_write_per,
    mem_available_before_bytes: outcome.mem_available_before_bytes,
    mem_available_peak_bytes: outcome.mem_available_peak_bytes,
    mem_available_after_bytes: outcome.mem_available_after_bytes,
    cache_effective: outcome.cache_effective,
    cache_detail: outcome.cache_detail,
    cache_before: outcome.cache_before,
    cache_after: outcome.cache_after,
    errors:,
  ))
}

proc summarize_cell(
  backend: Str,
  state: Str,
  cache: Str,
  workload: Str,
  conc: Int,
  rows: List[RepResult],
  snap: Snapshot?,
) [fs, time, error] -> Result[CellSummary, Error] {
  var throughputs: List[Float] = []
  var p50s: List[Float] = []
  var p95s: List[Float] = []
  var barriers: List[Float] = []
  var vmm_cpus: List[Float] = []
  var helper_cpus: List[Float] = []
  var supervisor_cpus: List[Float] = []
  var total_cpus: List[Float] = []
  var vmhwms: List[Float] = []
  var psss: List[Float] = []
  var writes: List[Float] = []
  var disk_writes: List[Float] = []
  var mem_befores: List[Float] = []
  var mem_peaks: List[Float] = []
  var mem_afters: List[Float] = []
  var all_errors: List[Str] = []
  var busy = false
  var min_load = 0.0
  var max_load = 0.0
  var validated = 0
  var failures = 0
  var effective = cache
  var detail = ""
  for row in rows {
    throughputs += [row.throughput_per_hour]
    if row.completed > 0 {
      p50s += [row.p50_ms]
      p95s += [row.p95_ms]
      barriers += [row.barrier_to_dispatch_p50_ms]
      vmm_cpus += [row.vmm_cpu_seconds_per_guest]
      helper_cpus += [row.helper_cpu_seconds_per_guest]
      supervisor_cpus += [row.supervisor_cpu_seconds_per_guest]
      total_cpus += [row.total_cpu_seconds_per_guest]
      vmhwms += [row.vmhwm_bytes_per_guest]
      psss += [row.pss_bytes_per_guest]
      writes += [row.write_bytes_per_guest]
      disk_writes += [row.write_disk_bytes_per_guest]
    }
    mem_befores += [row.mem_available_before_bytes.float()]
    mem_peaks += [row.mem_available_peak_bytes.float()]
    mem_afters += [row.mem_available_after_bytes.float()]
    if row.cache_effective == "warm-only" {
      effective = "warm-only"
      detail = row.cache_detail
    } else if detail == "" {
      detail = row.cache_detail
    }
    for guest_error in row.errors {
      all_errors += [guest_error]
    }
    busy = busy or row.busy
    let low = if row.loadavg_one < row.loadavg_end_one { row.loadavg_one } else { row.loadavg_end_one }
    let high = if row.loadavg_one > row.loadavg_end_one { row.loadavg_one } else { row.loadavg_end_one }
    if min_load == 0.0 or low < min_load {
      min_load = low
    }
    if high > max_load {
      max_load = high
    }
    validated += row.completed
    failures += row.failures
  }
  let throughput_summary = summarize(throughputs)?
  let p50_summary = if !p50s.is_empty() { summarize(p50s)? } else { zero_summary() }
  let p95_summary = if !p95s.is_empty() { summarize(p95s)? } else { zero_summary() }
  let barrier_summary = if !barriers.is_empty() { summarize(barriers)? } else { zero_summary() }
  let vmm_summary = if !vmm_cpus.is_empty() { summarize(vmm_cpus)? } else { zero_summary() }
  let helper_summary = if !helper_cpus.is_empty() { summarize(helper_cpus)? } else { zero_summary() }
  let supervisor_summary = if !supervisor_cpus.is_empty() { summarize(supervisor_cpus)? } else { zero_summary() }
  let total_summary = if !total_cpus.is_empty() { summarize(total_cpus)? } else { zero_summary() }
  let vmhwm_summary = if !vmhwms.is_empty() { summarize(vmhwms)? } else { zero_summary() }
  let pss_summary = if !psss.is_empty() { summarize(psss)? } else { zero_summary() }
  let write_summary = if !writes.is_empty() { summarize(writes)? } else { zero_summary() }
  let disk_write_summary = if !disk_writes.is_empty() { summarize(disk_writes)? } else { zero_summary() }
  let mem_before_summary = summarize(mem_befores)?
  let mem_peak_summary = summarize(mem_peaks)?
  let mem_after_summary = summarize(mem_afters)?
  var snapshot_setup_ms: Float? = null
  var snapshot_state_bytes: Int? = null
  var snapshot_allocated_bytes: Int? = null
  if let chosen = snap {
    snapshot_setup_ms = chosen.setup_ms
    snapshot_state_bytes = chosen.state_bytes
    snapshot_allocated_bytes = chosen.allocated_bytes
  }
  Ok(CellSummary(
    backend:,
    state:,
    cache:,
    workload:,
    concurrency: conc,
    reps: rows.len(),
    busy:,
    loadavg_min_one: min_load,
    loadavg_max_one: max_load,
    validated_total: validated,
    failure_total: failures,
    throughput_per_hour: throughput_summary,
    p50_ms: p50_summary,
    p95_ms: p95_summary,
    pooled_p50_ms: p50_summary.median,
    pooled_p95_ms: p95_summary.median,
    barrier_to_dispatch_p50_ms: barrier_summary,
    vmm_cpu_seconds_per_guest: vmm_summary,
    helper_cpu_seconds_per_guest: helper_summary,
    supervisor_cpu_seconds_per_guest: supervisor_summary,
    total_cpu_seconds_per_guest: total_summary,
    vmhwm_bytes_per_guest: vmhwm_summary,
    pss_bytes_per_guest: pss_summary,
    write_bytes_per_guest: write_summary,
    write_disk_bytes_per_guest: disk_write_summary,
    mem_available_before_bytes: mem_before_summary,
    mem_available_peak_bytes: mem_peak_summary,
    mem_available_after_bytes: mem_after_summary,
    cache_effective: effective,
    cache_detail: detail,
    snapshot_setup_ms:,
    snapshot_state_bytes:,
    snapshot_allocated_bytes:,
    errors: all_errors,
    rep_rows: rows,
  ))
}

proc probe_backend(backend: Str, ctx: Paths, timeout_ms: Int) [fs, net, process, env, time, error] -> Result[Unit, Error] {
  var last = ""
  var attempt = 0
  while attempt < 2 {
    attempt += 1
    let tag = f"pr{backend_code(backend)}{attempt}"
    match run_wave(backend, "cold", "fnv", "warm", 1, tag, null, ctx, timeout_ms) {
      Ok(outcome) => {
        var ok = false
        for result in outcome.results {
          if result.completed {
            ok = true
          }
        }
        if ok {
          return Ok(())
        }
        last = if outcome.errors.is_empty() { "guest did not complete" } else { outcome.errors[0] }
      }
      Err(e) => {
        last = e.message
      }
    }
    time.sleep(20ms)?
  }
  fail f"{backend} could not run the matched guest after 2 attempts: {last}"
}

proc probe_restore(backend: Str, snap: Snapshot, ctx: Paths, timeout_ms: Int) [fs, net, process, env, time, error] -> Result[Unit, Error] {
  var last = ""
  var attempt = 0
  while attempt < 2 {
    attempt += 1
    let tag = f"ps{backend_code(backend)}{attempt}"
    match run_wave(backend, "restore", "fnv", "warm", 1, tag, snap, ctx, timeout_ms) {
      Ok(outcome) => {
        var ok = false
        for result in outcome.results {
          if result.completed {
            ok = true
          }
        }
        if ok {
          return Ok(())
        }
        last = if outcome.errors.is_empty() { "restored guest did not complete" } else { outcome.errors[0] }
      }
      Err(e) => {
        last = e.message
      }
    }
    time.sleep(20ms)?
  }
  fail f"{backend} snapshot restore failed after 2 attempts: {last}"
}

proc load_average_start() [process, error] -> Result[LoadAvg, Error] {
  unix.load_average()
}

## Hold a wave until the 1-minute load is below the limit and MemAvailable is above the floor, and return the values that admitted it.
proc admit_wave(options: Options) [fs, process, time, error] -> Result[Admission, Error] {
  let started = time.monotonic()?
  let total = read_mem_total_bytes()?
  loop {
    let load = load_average_start()?
    let available = read_mem_available_bytes()?
    let pct = available.float() * 100.0 / total.float()
    let waited_ms = (time.monotonic()? - started).float() / 1000000.0
    if load.one < options.admit_load_max and pct > options.admit_mem_pct {
      return Ok(Admission(load_one: load.one, mem_available_pct: pct, waited_ms:))
    }
    guard waited_ms < options.admit_wait_ms.float() else {
      fail f"host not admitted after {waited_ms.format(precision: 0)} ms: load1={load.one.format(precision: 2)} (limit {options.admit_load_max.format(precision: 1)}), MemAvailable={pct.format(precision: 1)}% (floor {options.admit_mem_pct.format(precision: 1)}%)"
    }
    time.sleep(2000ms)?
  }
}

proc next_rand(state: Int) -> Int {
  (state * 1103515245 + 12345) % 2147483648
}

proc randomized_order(backends: List[Str], seed: Int, cell_index: Int) -> Result[List[Str], Error] {
  var order = backends
  var rng = (seed % 2147483647 + cell_index * 7919) % 2147483647
  if rng <= 0 {
    rng = 1
  }
  var i = order.len() - 1
  while i > 0 {
    rng = next_rand(rng)
    let j = rng % (i + 1)
    let tmp = order[i]
    order[i] = order[j]
    order[j] = tmp
    i -= 1
  }
  Ok(order)
}

proc rotate_order(order: List[Str], shift: Int) -> List[Str] {
  let n = order.len()
  if n == 0 {
    return []
  }
  let offset = shift % n
  var rotated: List[Str] = []
  for k in range(n) {
    rotated += [order[(k + offset) % n]]
  }
  rotated
}

proc check_budget(conc: Int, ctx: Paths) [fs, error] -> Result[Budget, Error] {
  let mem = read_mem_available_bytes()?
  let required = conc * ctx.mem_mib * 1024 * 1024 * 3 / 2 + read_mem_total_bytes()? / 4
  var reasons: List[Str] = []
  if mem < required {
    reasons += [f"MemAvailable {mem} B < required {required} B"]
  }
  if ctx.nproc < conc {
    reasons += [f"nproc {ctx.nproc} < concurrency {conc}"]
  }
  let ok = reasons.is_empty()
  let reason = if ok { "" } else { reasons.join("; ") }
  Ok(Budget(ok:, reason:, mem_available_bytes: mem, nproc: ctx.nproc, required_mem_bytes: required))
}

proc backend_configs(ctx: Paths) [fs, net, error] -> Result[List[BackendConfig], Error] {
  let sample_dir = fp"{ctx.runtime_root}/sample"
  let supervision_tail = ["-run-with", "exit-with-parent=on"]
  let q35_argv = qemu_argv("q35", "cold", sample_dir, ctx)? + supervision_tail
  let q35_restore_argv = qemu_argv("q35", "restore", sample_dir, ctx)? + supervision_tail
  let microvm_argv = qemu_argv("microvm", "cold", sample_dir, ctx)? + supervision_tail
  let microvm_restore_argv = qemu_argv("microvm", "restore", sample_dir, ctx)? + supervision_tail
  let fc_argv = [
    ctx.firecracker.display(),
    "--api-sock", fp"{sample_dir}/a.sock".display(),
    "--log-path", fp"{sample_dir}/vmm.log".display(),
    "--level", "Warning",
  ]
  let fc_boot = firecracker_boot_source(ctx)?
  let fc_machine = firecracker_machine_config(ctx)?
  Ok([
    BackendConfig(
      backend: "q35",
      argv: q35_argv,
      restore_argv: q35_restore_argv,
      restore_argv_extra: ["-incoming", "defer"],
      kernel_args: boot_args_for("q35"),
      api_config: [],
    ),
    BackendConfig(
      backend: "microvm",
      argv: microvm_argv,
      restore_argv: microvm_restore_argv,
      restore_argv_extra: ["-incoming", "defer"],
      kernel_args: boot_args_for("microvm"),
      api_config: [],
    ),
    BackendConfig(
      backend: "firecracker",
      argv: fc_argv,
      restore_argv: fc_argv,
      restore_argv_extra: [],
      kernel_args: boot_args_for("firecracker"),
      api_config: [
        f"PUT /boot-source {fc_boot}",
        f"PUT /machine-config {fc_machine}",
        "PUT /actions {\"action_type\":\"InstanceStart\"}",
        "restore: PUT /snapshot/load {\"snapshot_path\":\"<state>\",\"mem_backend\":{\"backend_path\":\"<mem>\",\"backend_type\":\"File\"},\"resume_vm\":true}",
      ],
    ),
  ])
}

proc describe_bytes(value: Int) -> Str {
  if value >= 1073741824 {
    f"{(value.float() / 1073741824.0).format(precision: 2)} GiB"
  } else if value >= 1048576 {
    f"{(value.float() / 1048576.0).format(precision: 1)} MiB"
  } else if value >= 1024 {
    f"{(value.float() / 1024.0).format(precision: 1)} KiB"
  } else {
    f"{value} B"
  }
}

proc run_options(options: Options) [fs, net, process, env, time, error] -> Result[BenchOutput, Error] {
  let root = fs.cwd()?
  guard !options.workloads.is_empty() else { fail "--workloads names no workload" }
  let guest = workload_guest(options.workloads[0])?
  for requested in options.workloads {
    let requested_guest = workload_guest(requested)?
    guard requested_guest == guest else {
      fail f"workloads {options.workloads[0]} and {requested} need different guest images ({guest}, {requested_guest}); run them in separate invocations"
    }
  }
  let ctx = prepare_paths(root, fp"{options.work}", guest)?
  let order_seed = if options.seed > 0 { options.seed } else { time.monotonic()? / 1000 % 2147483647 + 1 }
  print f"vm-bench: qemu={ctx.qemu_version} firecracker={ctx.firecracker_version}"
  print f"vm-bench: kernel={ctx.kernel_source} staged={ctx.kernel} sha256={ctx.kernel_sha256} initramfs_sha256={ctx.initramfs_sha256}"
  print f"vm-bench: guest={ctx.guest} memory_mib={ctx.mem_mib} nproc={ctx.nproc} clk_tck={ctx.clk_tck} order_seed={order_seed}"
  let specs = workload_specs()?
  var runnable_workloads: List[Str] = []
  for requested in options.workloads {
    var known = false
    for spec in specs {
      if spec.name == requested {
        known = true
      }
    }
    guard known else { fail f"unknown workload: {requested}" }
    if !(requested in runnable_workloads) {
      runnable_workloads += [requested]
    }
  }
  let configs = backend_configs(ctx)?
  var backend_errors: List[Str] = []
  var snapshots: Map[Str, Snapshot] = map.empty()
  var usable_backends: List[Str] = []
  for backend in options.backends {
    match probe_backend(backend, ctx, options.timeout_ms) {
      Ok(_) => {
        usable_backends += [backend]
        if "restore" in options.states {
          match create_snapshot(backend, ctx) {
            Ok(snap) => {
              match probe_restore(backend, snap, ctx, options.timeout_ms) {
                Ok(_) => {
                  snapshots = snapshots.set(backend, snap)
                }
                Err(e) => {
                  backend_errors += [f"{backend} restore: {e.message}"]
                }
              }
            }
            Err(e) => {
              backend_errors += [f"{backend} snapshot: {e.message}"]
            }
          }
        }
      }
      Err(e) => {
        backend_errors += [f"{backend} cold: {e.message}"]
      }
    }
  }
  var cells: List[CellSummary] = []
  var skipped_cells: List[SkippedCell] = []
  var cell_index = 0
  for state in options.states {
    for cache in options.caches {
      for workload in runnable_workloads {
        for conc in options.concs {
          var participating: List[Str] = []
          for backend in usable_backends {
            if state != "restore" or backend in snapshots {
              participating += [backend]
            }
          }
          if participating.is_empty() {
            continue
          }
          cell_index += 1
          let budget = check_budget(conc, ctx)?
          if !budget.ok {
            print f"vm-bench: SKIP {state} cache={cache} workload={workload} c={conc}: {budget.reason}"
            for backend in participating {
              skipped_cells += [SkippedCell(
                backend:,
                state:,
                cache:,
                workload:,
                concurrency: conc,
                reason: budget.reason,
                mem_available_bytes: budget.mem_available_bytes,
                nproc: budget.nproc,
                required_mem_bytes: budget.required_mem_bytes,
              )]
            }
            continue
          }
          let base_order = randomized_order(participating, order_seed, cell_index)?
          var rows_by_backend: Map[Str, List[RepResult]] = map.empty()
          for backend in participating {
            rows_by_backend = rows_by_backend.set(backend, [])
          }
          var rep = 0
          while rep < options.reps {
            rep += 1
            let order = rotate_order(base_order, rep - 1)
            var position = 0
            for backend in order {
              let tag = f"{backend_code(backend)}{state_code(state)}{cache_code(cache)}{workload_code(workload)}{conc}r{rep}"
              var snapshot_value: Snapshot? = null
              if backend in snapshots {
                snapshot_value = snapshots.get(backend)?
              }
              let admission = admit_wave(options)?
              let load_start = load_average_start()?
              print f"vm-bench: {state} cache={cache} workload={workload} c={conc} rep={rep}/{options.reps} order={position + 1}/{order.len()} {backend} load1={load_start.one.format(precision: 2)}"
              match run_wave(backend, state, workload, cache, conc, tag, snapshot_value, ctx, options.timeout_ms) {
                Ok(outcome) => {
                  let load_end = load_average_start()?
                  let row = make_rep(backend, state, cache, workload, conc, rep, order_seed, position, order, outcome, load_start, load_end, admission)?
                  rows_by_backend = rows_by_backend.set(backend, rows_by_backend.get(backend)? + [row])
                  print f"vm-bench:   done={row.completed}/{conc} fail={row.failures} cache={row.cache_effective} wall_ms={row.wall_ms.format(precision: 1)} p50={row.p50_ms.format(precision: 1)} barrier_p50={row.barrier_to_dispatch_p50_ms.format(precision: 1)} vmm_cpu_s={row.vmm_cpu_seconds_per_guest.format(precision: 3)} sup_cpu_s={row.supervisor_cpu_seconds_per_guest.format(precision: 3)} pss_mib={(row.pss_bytes_per_guest / 1048576.0).format(precision: 1)} vmhwm_mib={(row.vmhwm_bytes_per_guest / 1048576.0).format(precision: 1)} load1_end={load_end.one.format(precision: 2)}"
                }
                Err(e) => {
                  let load_end = load_average_start()?
                  let now = time.monotonic()?
                  let mem_now = if let available = read_optional_text(fp"/proc/meminfo") {
                    read_key_int(available, "MemAvailable:") * 1024
                  } else {
                    0
                  }
                  let failed_results: List[GuestResult] = [
                    GuestResult(
                      index: i,
                      completed: false,
                      latency_ms: 0.0,
                      barrier_to_dispatch_ms: 0.0,
                      vmm_cpu_seconds: 0.0,
                      helper_cpu_seconds: 0.0,
                      vmhwm_bytes: 0,
                      pss_bytes: 0,
                      write_bytes: 0,
                      write_disk_bytes: 0,
                      error: e.message,
                    )
                    for i in range(conc)
                  ]
                  let outcome = WaveOutcome(
                    started_ns: now,
                    marker_wall_ns: now,
                    stopped_ns: now,
                    results: failed_results,
                    errors: [f"{backend} {state} cache={cache} workload={workload} c={conc} rep={rep}: {e.message}"],
                    mem_available_before_bytes: mem_now,
                    mem_available_peak_bytes: mem_now,
                    mem_available_after_bytes: mem_now,
                    supervisor_cpu_seconds: 0.0,
                    cache_requested: cache,
                    cache_effective: "unknown",
                    cache_detail: e.message,
                    cache_before: empty_cache_probe(),
                    cache_after: empty_cache_probe(),
                  )
                  let row = make_rep(backend, state, cache, workload, conc, rep, order_seed, position, order, outcome, load_start, load_end, admission)?
                  rows_by_backend = rows_by_backend.set(backend, rows_by_backend.get(backend)? + [row])
                  print f"vm-bench:   FAILED {e.message}"
                }
              }
              position += 1
            }
          }
          for backend in participating {
            let rows = rows_by_backend.get(backend)?
            var snapshot_value: Snapshot? = null
            if backend in snapshots {
              snapshot_value = snapshots.get(backend)?
            }
            let cell = summarize_cell(backend, state, cache, workload, conc, rows, snapshot_value)?
            cells += [cell]
          }
        }
      }
    }
  }
  let busy_cells = cells.to_queue() |> where .busy |> collect()
  let busy_host = busy_cells.len() > 0
  let q35_args = boot_args_for("q35")
  let microvm_args = boot_args_for("microvm")
  let fc_args = boot_args_for("firecracker")
  let boot_args_by_backend = [
    f"q35: {q35_args}",
    f"microvm: {microvm_args}",
    f"firecracker: {fc_args}",
  ]
  let output = BenchOutput(
    schema: 3,
    generated_unix_ns: time.now(),
    host: f"{system.uname()?.sysname} {system.uname()?.machine}",
    kernel_source_path: ctx.kernel_source.display(),
    kernel_path: ctx.kernel.display(),
    kernel_sha256: ctx.kernel_sha256,
    initramfs_sha256: ctx.initramfs_sha256,
    guest: ctx.guest,
    assets_manifest: ctx.assets_manifest,
    guest_workload_hash: "fnv:5a7c9dc5 metadata:541b2645 ipc:136f6dc5",
    workloads_included: runnable_workloads,
    admit_load_max: options.admit_load_max,
    admit_mem_pct: options.admit_mem_pct,
    qemu_version: ctx.qemu_version,
    firecracker_version: ctx.firecracker_version,
    vcpus: VCPUS,
    memory_mib: ctx.mem_mib,
    boot_args: BOOT_ARGS,
    boot_args_by_backend:,
    backend_configs: configs,
    order_seed:,
    cache_states: options.caches,
    repetitions: options.reps,
    busy_host:,
    backend_errors:,
    skipped_cells:,
    cells:,
  )
  let out_path = path.absolute(fp"{options.out}")?
  out_path.parent().mkdir(parents: true)?
  out_path.write(json.encode(output, pretty: true)? + "\n")?
  print f"vm-bench: wrote {out_path}"
  cleanup_images(ctx)
  print_results(output)?
  Ok(output)
}

proc cleanup_images(ctx: Paths) [fs, error] {
  let _ = fp"{ctx.work}/snap".remove()
  let _ = ctx.runtime_root.remove()
  let _ = fp"{ctx.work}/guest".remove()
}

proc print_results(output: BenchOutput) [fs, time, error] -> Result[Unit, Error] {
  let tag = if output.busy_host { "BUSY-HOST" } else { "QUIET" }
  print f"RESULTS ({tag}; schema={output.schema}, repetitions={output.repetitions}, vcpus={output.vcpus}, memory_mib={output.memory_mib}, order_seed={output.order_seed})"
  print "| backend | state | cache | workload | conc | rep | n | validated | throughput/h median ±sd [min-max] | p50 ms median ±sd [min-max] | p95 ms median ±sd [min-max] | barrier->dispatch p50 ms | VMM CPU s/guest | helper CPU s/guest | supervisor CPU s/guest | total CPU s/guest | VmHWM MiB | PSS MiB | host write B/guest | MemAvailable before/peak/after MiB | effective cache | loadavg1 min-max | host |"
  print "| --- | --- | --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | --- | --- |"
  if !output.backend_errors.is_empty() {
    print "BACKEND ERRORS"
    for problem in output.backend_errors {
      print f"- {problem}"
    }
  }
  for skipped in output.skipped_cells {
    print f"SKIPPED {skipped.backend} {skipped.state} cache={skipped.cache} workload={skipped.workload} c={skipped.concurrency}: {skipped.reason}"
  }
  for cell in output.cells {
    let tput = f"{cell.throughput_per_hour.median.format(precision: 0)} ±{cell.throughput_per_hour.sd.format(precision: 0)} [{cell.throughput_per_hour.min.format(precision: 0)}-{cell.throughput_per_hour.max.format(precision: 0)}]"
    let p50 = f"{cell.p50_ms.median.format(precision: 1)} ±{cell.p50_ms.sd.format(precision: 1)} [{cell.p50_ms.min.format(precision: 1)}-{cell.p50_ms.max.format(precision: 1)}]"
    let p95 = f"{cell.p95_ms.median.format(precision: 1)} ±{cell.p95_ms.sd.format(precision: 1)} [{cell.p95_ms.min.format(precision: 1)}-{cell.p95_ms.max.format(precision: 1)}]"
    let barrier = cell.barrier_to_dispatch_p50_ms.median
    let vmm = cell.vmm_cpu_seconds_per_guest.median
    let helper = cell.helper_cpu_seconds_per_guest.median
    let supervisor = cell.supervisor_cpu_seconds_per_guest.median
    let total = cell.total_cpu_seconds_per_guest.median
    let vmhwm = cell.vmhwm_bytes_per_guest.median / 1048576.0
    let pss = cell.pss_bytes_per_guest.median / 1048576.0
    let writes = cell.write_bytes_per_guest.median
    let mem_before = cell.mem_available_before_bytes.median / 1048576.0
    let mem_peak = cell.mem_available_peak_bytes.median / 1048576.0
    let mem_after = cell.mem_available_after_bytes.median / 1048576.0
    let load_low = cell.loadavg_min_one.format(precision: 2)
    let load_high = cell.loadavg_max_one.format(precision: 2)
    let host_tag = if cell.busy { "BUSY-HOST" } else { "quiet" }
    print f"| {cell.backend} | {cell.state} | {cell.cache} | {cell.workload} | {cell.concurrency} | {cell.reps} | {cell.validated_total} | {cell.validated_total}/{cell.validated_total + cell.failure_total} | {tput} | {p50} | {p95} | {barrier.format(precision: 1)} | {vmm.format(precision: 3)} | {helper.format(precision: 3)} | {supervisor.format(precision: 3)} | {total.format(precision: 3)} | {vmhwm.format(precision: 1)} | {pss.format(precision: 1)} | {writes.format(precision: 0)} | {mem_before.format(precision: 0)}/{mem_peak.format(precision: 0)}/{mem_after.format(precision: 0)} | {cell.cache_effective} | {load_low}-{load_high} | {host_tag} |"
  }
  print "SNAPSHOT STORAGE (one artifact per backend, bytes; logical/allocated)"
  var seen: List[Str] = []
  for cell in output.cells {
    if cell.state == "restore" and !(cell.backend in seen) {
      seen += [cell.backend]
      let setup = cell.snapshot_setup_ms ?? 0.0
      let state_bytes = cell.snapshot_state_bytes ?? 0
      let allocated = cell.snapshot_allocated_bytes ?? 0
      print f"{cell.backend}: state={state_bytes} allocated={allocated} setup_ms={setup.format(precision: 1)}"
    }
  }
  print "BACKEND CONFIGS"
  for config in output.backend_configs {
    let argv_text = config.argv.join(" ")
    print f"{config.backend}: argv={argv_text}"
    let restore_text = config.restore_argv.join(" ")
    print f"{config.backend}: restore argv={restore_text}"
    if !config.restore_argv_extra.is_empty() {
      let extra_text = config.restore_argv_extra.join(" ")
      print f"{config.backend}: restore extra argv={extra_text}"
    }
    if !config.api_config.is_empty() {
      for call in config.api_config {
        print f"{config.backend}: api {call}"
      }
    }
  }
  Ok(())
}

proc entry() [fs, net, process, env, time, error] {
  match parse_options(args) {
    Ok(options) => {
      match run_options(options) {
        Ok(output) => {
          if output.cells.is_empty() and output.skipped_cells.is_empty() {
            exit 1
          }
        }
        Err(e) => {
          eprint f"vm-bench: {e.message}"
          exit 1
        }
      }
    }
    Err(e) => {
      eprint f"vm-bench: {e.message}"
      exit 1
    }
  }
}

entry()
