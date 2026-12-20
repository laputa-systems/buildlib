##! Matched VM backend comparison for fleet test guests.
##
## Runs one direct-boot Linux kernel + initramfs guest on QEMU q35, QEMU microvm
## and Firecracker, measures cold boot and snapshot restore at 1, 2, 4 and 8
## concurrent guests, repeats every cell, and records the host load average with
## every repetition. Run it through `benchmarks/vm-backends/run`, which pins the XSH
## runtime and points XSH_MODULE_PATH at buildlib's vm.xsh.

use vm

const VCPUS = 1
const MEM_MIB = 256
const KERNEL_PATH = "/boot/vmlinuz-lts"
const KERNEL_SHA256 = "9c19c7d0ad43938714032751b48684d8af9346e79f57bc39d08588dbd388f625"
const FIRECRACKER_VERSION = "v1.19.0"
const FIRECRACKER_TGZ_URL = "https://github.com/firecracker-microvm/firecracker/releases/download/v1.19.0/firecracker-v1.19.0-x86_64.tgz"
const FIRECRACKER_TGZ_SHA256 = "400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a"
const FIRECRACKER_BIN_SHA256 = "2f356bb4eeb6b2a2d7985825f68d88025a15d61b3018143c641c692de9da7c7a"
const READY_MARKER = "BENCH_READY"
const DONE_MARKER = "GUEST-DONE tests=1 nonzero=0"
const WORKLOAD_OK = "BENCH_WORK_OK hash=5a7c9dc5"
const FAIL_MARKERS = [
  "BENCH_WORK_BAD",
  "Kernel panic",
  "LAPUTA_ASTERINAS_TEST_FAILED",
  "GUEST-DONE tests=1 nonzero=1",
]
const BOOT_ARGS_QEMU = "console=ttyS0 loglevel=3 rdinit=/init panic=-1"
const BOOT_ARGS_FC = "console=ttyS0 reboot=k panic=1 pci=off rdinit=/init loglevel=3"
const POLL_NS = 2000000

type Options = {
  reps: Int,
  backends: List[Str],
  states: List[Str],
  concs: List[Int],
  timeout_ms: Int,
  out: Str,
  work: Str,
}

type Paths = {
  root: Path,
  work: Path,
  kernel: Path,
  initramfs: Path,
  firecracker: Path,
  qemu: Path,
  run_id: Str,
  qemu_version: Str,
  firecracker_version: Str,
  initramfs_sha256: Str,
  kernel_sha256: Str,
}

type GuestMeta = {
  index: Int,
  backend: Str,
  dir: Path,
  console: Path,
  qemu_log: Path,
  vmm_log: Path,
  qmp: Path,
  api: Path,
  handle: ProcessHandle,
  started_ns: Int,
}

type Stats = {cpu_seconds: Float, peak_rss_bytes: Int, write_bytes: Int, write_disk_bytes: Int}

type GuestResult = {
  index: Int,
  completed: Bool,
  latency_ms: Float,
  cpu_seconds: Float,
  peak_rss_bytes: Int,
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
  concurrency: Int,
  rep: Int,
  loadavg_one: Float,
  loadavg_five: Float,
  loadavg_fifteen: Float,
  loadavg_end_one: Float,
  busy: Bool,
  wall_ms: Float,
  marker_wall_ms: Float,
  teardown_ms: Float,
  completed: Int,
  failures: Int,
  throughput_per_hour: Float,
  p50_ms: Float,
  p95_ms: Float,
  min_latency_ms: Float,
  max_latency_ms: Float,
  cpu_seconds_per_guest: Float,
  peak_rss_bytes_per_guest: Float,
  write_bytes_per_guest: Float,
  write_disk_bytes_per_guest: Float,
  errors: List[Str],
}

type MetricSummary = {median: Float, min: Float, max: Float, mean: Float, sd: Float}

type LoadAvg = {fifteen: Float, five: Float, one: Float}

type QmpFrame = {message: Any, pending: Bytes}

type CellSummary = {
  backend: Str,
  state: Str,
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
  cpu_seconds_per_guest: MetricSummary,
  peak_rss_bytes_per_guest: MetricSummary,
  write_bytes_per_guest: MetricSummary,
  write_disk_bytes_per_guest: MetricSummary,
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
  kernel_path: Str,
  kernel_sha256: Str,
  initramfs_sha256: Str,
  guest_workload_hash: Str,
  qemu_version: Str,
  firecracker_version: Str,
  vcpus: Int,
  memory_mib: Int,
  boot_args_qemu: Str,
  boot_args_firecracker: Str,
  repetitions: Int,
  busy_host: Bool,
  backend_errors: List[Str],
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
  var concs = [1, 2, 4, 8]
  var timeout_ms = 30000
  var out_path = "benchmarks/vm-backends/results.json"
  var work = ".work/vm-bench"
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
    } else if flag == "--concurrency" and at + 1 < argv.len() {
      at += 1
      concs = [parse_int_value(part, 0) for part in argv[at].split(",")]
      for value in concs {
        guard value > 0 else { fail "--concurrency values must be positive integers" }
      }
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
  Ok(Options(reps:, backends:, states:, concs:, timeout_ms:, out: out_path, work:))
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

proc sha256_text_of_file(image: Path) [fs, error] -> Result[Str, Error] {
  let digest = hash.sha256(image)?
  Ok(digest.hex())
}

proc build_guest(root: Path, image: Path) [fs, process, time, error] -> Result[Str, Error] {
  let sources = fp"{root}/benchmarks/vm-backends/guest"
  let init_source = fp"{sources}/init.c"
  let workload_source = fp"{sources}/workload.c"
  let tests_source = fp"{sources}/tests.list"
  guard init_source.exists() and workload_source.exists() and tests_source.exists() else {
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
  fp"{staging}/tests.list".write(tests_source.read_text()?)?
  fp"{staging}/hold".write("")?
  let output = fp"{image}/guest/initramfs.cpio.gz"
  let script = f"cd '{staging.display()}' && printf '%s\\n' . init tests.list hold bin bin/workload | cpio -o -H newc --quiet | gzip -9 > '{output.display()}'"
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

proc prepare_paths(root: Path, work: Path) [fs, process, env, net, time, error] -> Result[Paths, Error] {
  let absolute_root = path.absolute(root)?
  let absolute_work = path.absolute(work)?
  absolute_work.mkdir(parents: true)?
  let kernel_override = (e"VM_BENCH_KERNEL" ?? "").trim()
  let kernel = if kernel_override == "" { fp"{KERNEL_PATH}" } else { fp"{kernel_override}" }
  guard kernel.exists() else { fail f"kernel is missing: {kernel}" }
  let kernel_digest = sha256_text_of_file(kernel)?
  if kernel_override == "" {
    guard kernel_digest == KERNEL_SHA256 else {
      fail f"kernel sha256 mismatch for {kernel}: got {kernel_digest}, expected {KERNEL_SHA256}"
    }
  }
  let qemu_path = process.which("qemu-system-x86_64")?
  let qemu_version_out = run.capture --text $qemu_path --version
  let qemu_version = if qemu_version_out.status.ok { qemu_version_out.stdout.lines()[0] } else { "unknown" }
  let initramfs = fp"{absolute_work}/guest/initramfs.cpio.gz"
  let initramfs_digest = build_guest(absolute_root, absolute_work)?
  let firecracker = ensure_firecracker(absolute_work)?
  let fc_version_out = run.capture --text $firecracker --version
  let fc_version = if fc_version_out.status.ok { fc_version_out.stdout.lines()[0] } else { "unknown" }
  let seed = bytes.from_text(f"{time.monotonic()?}")
  let run_id = seed.sha256().hex()[0..4]
  Ok(Paths(
    root: absolute_root,
    work: absolute_work,
    kernel: path.absolute(kernel)?,
    initramfs: path.absolute(initramfs)?,
    firecracker: path.absolute(firecracker)?,
    qemu: path.absolute(qemu_path)?,
    run_id:,
    qemu_version:,
    firecracker_version: fc_version.trim(),
    initramfs_sha256: initramfs_digest,
    kernel_sha256: kernel_digest,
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

proc read_stats(pid: Int) [fs, error] -> Result[Stats, Error] {
  var rss_kb = 0
  var wchar = 0
  var wdisk = 0
  var ticks = 0
  if let status_text = read_optional_text(fp"/proc/{pid}/status") {
    rss_kb = read_key_int(status_text, "VmHWM:")
  }
  if let io_text = read_optional_text(fp"/proc/{pid}/io") {
    wchar = read_key_int(io_text, "wchar:")
    wdisk = read_key_int(io_text, "write_bytes:")
  }
  if let stat_text = read_optional_text(fp"/proc/{pid}/stat") {
    let pieces = stat_text.split(")")
    if pieces.len() >= 2 {
      let fields = pieces[1].words()
      if fields.len() >= 15 {
        ticks = parse_int_value(fields[11], 0) + parse_int_value(fields[12], 0) + parse_int_value(fields[13], 0) + parse_int_value(fields[14], 0)
      }
    }
  }
  Ok(Stats(
    cpu_seconds: ticks.float() / 100.0,
    peak_rss_bytes: rss_kb * 1024,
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

proc qmp_send_bytes(fd: Int, payload: Bytes, deadline: Int) [net, process, time, error] -> Result[Unit, Error] {
  var offset = 0
  while offset < payload.len() {
    let left = deadline - time.monotonic()?
    guard left > 0 else { fail "QMP deadline expired while writing" }
    let ready = unix.poll_fd(fd, ["writable"], timeout_ms: (left + 999999) / 1000000)?
    guard "writable" in ready else { fail "QMP socket not writable" }
    let written = unix.write_fd(fd, payload.slice(offset))?
    guard written > 0 else { fail "QMP socket closed while writing" }
    offset += written
  }
  Ok(())
}

proc qmp_send_line(fd: Int, message: Any, deadline: Int) [net, process, time, error] -> Result[Unit, Error] {
  let line = json.encode(message)? + "\n"
  qmp_send_bytes(fd, bytes.from_text(line), deadline)
}

proc qmp_read_line(fd: Int, pending: Bytes, deadline: Int) [net, process, time, error] -> Result[QmpFrame, Error] {
  var buffer = pending
  loop {
    let endings = regex.find_bytes("\n", buffer)?
    if !endings.is_empty() {
      let end = endings[0].start
      let text = buffer.slice(0, end).utf8()?
      let message = json.decode(text)?
      return Ok(QmpFrame(message:, pending: buffer.slice(end + 1)))
    }
    guard buffer.len() < 1048576 else { fail "QMP frame exceeds 1 MiB" }
    let left = deadline - time.monotonic()?
    guard left > 0 else { fail "QMP deadline expired" }
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: (left + 999999) / 1000000)?
    guard !ready.is_empty() else { fail "QMP read timeout" }
    let part = unix.read_fd(fd, 65536)?
    guard !part.is_empty() else { fail "QMP socket closed" }
    buffer = bytes.concat([buffer, part])
  }
}

proc qmp_call(socket: Path, execute: Str, arguments: Any, timeout_ms: Int) [net, process, time, error] -> Result[Any, Error] {
  let deadline = time.monotonic()? + timeout_ms * 1000000
  let fd = unix.connect_stream(socket, timeout: time.millis(timeout_ms))?
  defer unix.close_fd(fd)
  let greeting = qmp_read_line(fd, b"", deadline)?
  var pending = greeting.pending
  qmp_send_line(fd, {execute: "qmp_capabilities", id: 1}, deadline)?
  loop {
    let frame = qmp_read_line(fd, pending, deadline)?
    pending = frame.pending
    if json.get(frame.message, ["id"], null) == 1 {
      break
    }
  }
  qmp_send_line(fd, {execute: execute, arguments: arguments, id: 2}, deadline)?
  loop {
    let frame = qmp_read_line(fd, pending, deadline)?
    pending = frame.pending
    if json.get(frame.message, ["id"], null) == 2 {
      let failure = json.get(frame.message, ["error"], null)
      guard failure == null else { fail f"QMP {execute} rejected: {json.encode(failure)?}" }
      return Ok(json.get(frame.message, ["return"], null))
    }
  }
}

proc fc_call(api: Path, method: Str, endpoint: Str, body: Str, timeout_ms: Int) [net, process, time, error] -> Result[Str, Error] {
  let deadline = time.monotonic()? + timeout_ms * 1000000
  let fd = unix.connect_stream(api, timeout: time.millis(timeout_ms))?
  defer unix.close_fd(fd)
  let request = f"{method} {endpoint} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  qmp_send_bytes(fd, bytes.from_text(request), deadline)?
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

proc qmp_migration_status(qmp: Path) [net, process, time, error] -> Result[Str, Error] {
  let reply = qmp_call(qmp, "query-migrate", {}, 2000)?
  let status_value = json.get(reply, ["status"], null)
  if status_value is Str {
    return Ok(status_value)
  }
  Ok("unknown")
}

proc launch_qemu(backend: Str, state: Str, dir: Path, index: Int, ctx: Paths) [fs, process, time, error] -> Result[GuestMeta, Error] {
  let console = fp"{dir}/console.log"
  let qemu_log = fp"{dir}/qemu.log"
  let qmp = fp"{dir}/q.sock"
  let serial = vm.console_argv(fp"{dir}/c.sock", console)?
  let machine = if backend == "q35" { "q35,accel=kvm" } else { "microvm,accel=kvm" }
  var argv = [
    ctx.qemu.display(),
    "-M", machine,
    "-cpu", "host",
    "-smp", f"{VCPUS}",
    "-m", f"{MEM_MIB}",
    "-kernel", ctx.kernel.display(),
    "-initrd", ctx.initramfs.display(),
    "-append", BOOT_ARGS_QEMU,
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
  let started = time.monotonic()?
  let guest = vm.start(ctx.qemu, argv, console, qemu_log)?
  Ok(GuestMeta(
    index:,
    backend:,
    dir:,
    console:,
    qemu_log:,
    vmm_log: qemu_log,
    qmp:,
    api: fp"{dir}/a.sock",
    handle: guest.handle,
    started_ns: started,
  ))
}

proc launch_firecracker(dir: Path, index: Int, ctx: Paths) [fs, process, env, time, error] -> Result[GuestMeta, Error] {
  let console = fp"{dir}/console.log"
  let stderr_log = fp"{dir}/qemu.log"
  let vmm_log = fp"{dir}/vmm.log"
  let api = fp"{dir}/a.sock"
  let started = time.monotonic()?
  let handle = spawn process.command_argv(
    ctx.firecracker,
    [ctx.firecracker.display(), "--api-sock", api.display(), "--log-path", vmm_log.display(), "--level", "Warning"],
    stdout: console,
    stderr: stderr_log,
  )?
  Ok(GuestMeta(
    index:,
    backend: "firecracker",
    dir:,
    console:,
    qemu_log: stderr_log,
    vmm_log:,
    qmp: fp"{dir}/q.sock",
    api:,
    handle:,
    started_ns: started,
  ))
}

proc launch_guest(backend: Str, state: Str, dir: Path, index: Int, ctx: Paths) [fs, process, env, time, error] -> Result[GuestMeta, Error] {
  if backend == "firecracker" {
    return launch_firecracker(dir, index, ctx)
  }
  launch_qemu(backend, state, dir, index, ctx)
}

proc stop_guest(backend: Str, meta: GuestMeta) [process, error] -> Result[Unit, Error] {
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

proc activate_cold_firecracker(conc: Int, metas: Map[Int, GuestMeta], ctx: Paths, deadline_ns: Int) [fs, net, process, time, error] -> Result[Unit, Error] {
  for i in range(conc) {
    let meta = metas.get(i)?
    wait_path_exists(meta.api, deadline_ns, "Firecracker API socket")?
  }
  let boot_source = json.encode({
    kernel_image_path: ctx.kernel.display(),
    initrd_path: ctx.initramfs.display(),
    boot_args: BOOT_ARGS_FC,
  })?
  let machine = json.encode({vcpu_count: VCPUS, mem_size_mib: MEM_MIB, smt: false})?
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

proc activate_restore_firecracker(conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot, deadline_ns: Int) [fs, net, process, time, error] -> Result[Unit, Error] {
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
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = fc_call(meta.api, "PUT", "/snapshot/load", load_body, 10000)?
  }
  Ok(())
}

proc firecracker_snapshot_create(backend: Str, dir: Path, index: Int, ctx: Paths, state_path: Path, mem_path: Path) [fs, net, process, env, time, error] -> Result[Snapshot, Error] {
  let started = time.monotonic()?
  let meta = launch_firecracker(dir, index, ctx)?
  let deadline_ns = started + 20000000000
  wait_path_exists(meta.api, deadline_ns, "Firecracker API socket")?
  let boot_source = json.encode({
    kernel_image_path: ctx.kernel.display(),
    initrd_path: ctx.initramfs.display(),
    boot_args: BOOT_ARGS_FC,
  })?
  let machine = json.encode({vcpu_count: VCPUS, mem_size_mib: MEM_MIB, smt: false})?
  let _ = fc_call(meta.api, "PUT", "/boot-source", boot_source, 5000)?
  let _ = fc_call(meta.api, "PUT", "/machine-config", machine, 5000)?
  let _ = fc_call(meta.api, "PUT", "/actions", json.encode({action_type: "InstanceStart"})?, 5000)?
  wait_marker_in_log(meta.console, READY_MARKER, deadline_ns)?
  let _ = fc_call(meta.api, "PATCH", "/vm", json.encode({state: "Paused"})?, 5000)?
  let paused_console = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
  if bytes.from_text(DONE_MARKER) in paused_console {
    let _ = stop_guest(backend, meta)
    fail "guest passed the snapshot point before it was paused"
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
  wait_marker_in_log(meta.console, READY_MARKER, deadline_ns)?
  vm.qmp_run(meta.qmp, [vm.QmpExecute("stop", "{}", vm.QmpMutation)], 5000)?
  let paused_console = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
  if bytes.from_text(DONE_MARKER) in paused_console {
    let _ = stop_guest(backend, meta)
    fail "guest passed the snapshot point before it was paused"
  }
  let migrate_args = json.encode({uri: f"file:{state_path.display()}"})?
  vm.qmp_run(meta.qmp, [vm.QmpExecute("migrate", migrate_args, vm.QmpMutation)], 5000)?
  let migrate_deadline = time.monotonic()? + 30000000000
  var done = false
  loop {
    let status = qmp_migration_status(meta.qmp)?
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
  let dir = fp"{ctx.work}/snap/{backend_code(backend)}/g"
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

proc activate_restore_qemu(conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot, deadline_ns: Int) [fs, net, process, time, error] -> Result[Unit, Error] {
  for i in range(conc) {
    let meta = metas.get(i)?
    wait_path_exists(meta.qmp, deadline_ns, "QMP socket")?
  }
  let incoming_args = json.encode({uri: f"file:{snap.state_path.display()}"})?
  for i in range(conc) {
    let meta = metas.get(i)?
    let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("migrate-incoming", incoming_args, vm.QmpMutation)], 5000)?
  }
  var resumed: Map[Int, Bool] = map.empty()
  let load_deadline = time.monotonic()? + 30000000000
  loop {
    var pending = 0
    for i in range(conc) {
      if !(i in resumed) {
        let meta = metas.get(i)?
        match qmp_migration_status(meta.qmp) {
          Ok(status) => {
            if status == "completed" {
              let _ = vm.qmp_run(meta.qmp, [vm.QmpExecute("cont", "{}", vm.QmpMutation)], 5000)?
              resumed = resumed.set(i, true)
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
  Ok(())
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

proc activate_wave(backend: Str, state: Str, conc: Int, metas: Map[Int, GuestMeta], snap: Snapshot?, ctx: Paths, deadline_ns: Int) [fs, net, process, env, time, error] -> Result[Unit, Error] {
  if backend == "firecracker" and state == "cold" {
    return activate_cold_firecracker(conc, metas, ctx, deadline_ns)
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
  Ok(())
}

proc run_wave(backend: Str, state: Str, conc: Int, cell_tag: Str, snap: Snapshot?, ctx: Paths, timeout_ms: Int) [fs, net, process, env, time, error] -> Result[WaveOutcome, Error] {
  let cell_dir = fp"{ctx.work}/w/{ctx.run_id}/{cell_tag}"
  cell_dir.remove()?
  cell_dir.mkdir(parents: true)?
  let wave_start = time.monotonic()?
  var metas: Map[Int, GuestMeta] = map.empty()
  for i in range(conc) {
    let dir = fp"{cell_dir}/{i}"
    dir.mkdir(parents: true)?
    match launch_guest(backend, state, dir, i, ctx) {
      Ok(meta) => metas = metas.set(i, meta)
      Err(e) => {
        let _ = stop_all(backend, conc, metas)
        let _ = cell_dir.remove()
        fail f"launch failed on guest {i}: {e.message}"
      }
    }
  }
  let deadline_ns = time.monotonic()? + timeout_ms * 1000000
  match activate_wave(backend, state, conc, metas, snap, ctx, deadline_ns) {
    Ok(_) => {}
    Err(e) => {
      let _ = stop_all(backend, conc, metas)
      let _ = cell_dir.remove()
      fail f"activation failed: {e.message}"
    }
  }
  var done: Map[Int, Int] = map.empty()
  var sampled: Map[Int, Stats] = map.empty()
  var failed: Map[Int, Str] = map.empty()
  loop {
    let now = time.monotonic()?
    for i in range(conc) {
      if i in done or i in failed {
        continue
      }
      let meta = metas.get(i)?
      let data = if meta.console.exists()? { meta.console.read_bytes()? } else { b"" }
      if bytes.from_text(DONE_MARKER) in data and bytes.from_text(WORKLOAD_OK) in data {
        match read_stats(meta.handle.pid) {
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
  var results: List[GuestResult] = []
  var errors: List[Str] = []
  for i in range(conc) {
    let meta = metas.get(i)?
    if i in done {
      let stats = sampled.get(i)?
      let completed_at = done.get(i)?
      results += [GuestResult(
        index: i,
        completed: true,
        latency_ms: (completed_at - meta.started_ns).float() / 1000000.0,
        cpu_seconds: stats.cpu_seconds,
        peak_rss_bytes: stats.peak_rss_bytes,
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
        cpu_seconds: 0.0,
        peak_rss_bytes: 0,
        write_bytes: 0,
        write_disk_bytes: 0,
        error: reason,
      )]
    }
  }
  let stop_result = stop_all(backend, conc, metas)
  let stopped = time.monotonic()?
  let _ = cell_dir.remove()
  stop_result?
  Ok(WaveOutcome(
    started_ns: wave_start,
    marker_wall_ns: marker_wall,
    stopped_ns: stopped,
    results:,
    errors:,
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

proc make_rep(backend: Str, state: Str, conc: Int, rep: Int, outcome: WaveOutcome, load_start: LoadAvg, load_end: LoadAvg) [fs, time, error] -> Result[RepResult, Error] {
  var latencies: List[Float] = []
  var cpus: List[Float] = []
  var rss: List[Float] = []
  var writes: List[Float] = []
  var disk_writes: List[Float] = []
  var completed = 0
  var failures = 0
  let errors = outcome.errors
  for result in outcome.results {
    if result.completed {
      completed += 1
      latencies += [result.latency_ms]
      cpus += [result.cpu_seconds]
      rss += [result.peak_rss_bytes.float()]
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
  var p50 = 0.0
  var p95 = 0.0
  var min_latency = 0.0
  var max_latency = 0.0
  var cpu_per = 0.0
  var rss_per = 0.0
  var write_per = 0.0
  var disk_write_per = 0.0
  if completed > 0 {
    p50 = percentile(sorted_latencies, 50.0)?
    p95 = percentile(sorted_latencies, 95.0)?
    min_latency = sorted_latencies[0]
    max_latency = sorted_latencies[completed - 1]
    var cpu_sum = 0.0
    var rss_sum = 0.0
    var write_sum = 0.0
    var disk_write_sum = 0.0
    for value in cpus {
      cpu_sum = cpu_sum + value
    }
    for value in rss {
      rss_sum = rss_sum + value
    }
    for value in writes {
      write_sum = write_sum + value
    }
    for value in disk_writes {
      disk_write_sum = disk_write_sum + value
    }
    cpu_per = cpu_sum / completed.float()
    rss_per = rss_sum / completed.float()
    write_per = write_sum / completed.float()
    disk_write_per = disk_write_sum / completed.float()
  }
  let throughput = if wall_ms > 0.0 { completed.float() * 3600000.0 / wall_ms } else { 0.0 }
  let busy = load_start.one > 8.0 or load_end.one > 8.0
  Ok(RepResult(
    backend:,
    state:,
    concurrency: conc,
    rep:,
    loadavg_one: load_start.one,
    loadavg_five: load_start.five,
    loadavg_fifteen: load_start.fifteen,
    loadavg_end_one: load_end.one,
    busy:,
    wall_ms:,
    marker_wall_ms:,
    teardown_ms:,
    completed:,
    failures:,
    throughput_per_hour: throughput,
    p50_ms: p50,
    p95_ms: p95,
    min_latency_ms: min_latency,
    max_latency_ms: max_latency,
    cpu_seconds_per_guest: cpu_per,
    peak_rss_bytes_per_guest: rss_per,
    write_bytes_per_guest: write_per,
    write_disk_bytes_per_guest: disk_write_per,
    errors:,
  ))
}

proc summarize_cell(backend: Str, state: Str, conc: Int, rows: List[RepResult], snap: Snapshot?) [fs, time, error] -> Result[CellSummary, Error] {
  var throughputs: List[Float] = []
  var p50s: List[Float] = []
  var p95s: List[Float] = []
  var cpus: List[Float] = []
  var rsss: List[Float] = []
  var writes: List[Float] = []
  var disk_writes: List[Float] = []
  var all_errors: List[Str] = []
  var busy = false
  var min_load = 0.0
  var max_load = 0.0
  var validated = 0
  var failures = 0
  for row in rows {
    throughputs += [row.throughput_per_hour]
    if row.completed > 0 {
      p50s += [row.p50_ms]
      p95s += [row.p95_ms]
      cpus += [row.cpu_seconds_per_guest]
      rsss += [row.peak_rss_bytes_per_guest]
      writes += [row.write_bytes_per_guest]
      disk_writes += [row.write_disk_bytes_per_guest]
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
  let p50_summary = if !p50s.is_empty() { summarize(p50s)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
  let p95_summary = if !p95s.is_empty() { summarize(p95s)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
  let cpu_summary = if !cpus.is_empty() { summarize(cpus)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
  let rss_summary = if !rsss.is_empty() { summarize(rsss)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
  let write_summary = if !writes.is_empty() { summarize(writes)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
  let disk_write_summary = if !disk_writes.is_empty() { summarize(disk_writes)? } else { MetricSummary(median: 0.0, min: 0.0, max: 0.0, mean: 0.0, sd: 0.0) }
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
    cpu_seconds_per_guest: cpu_summary,
    peak_rss_bytes_per_guest: rss_summary,
    write_bytes_per_guest: write_summary,
    write_disk_bytes_per_guest: disk_write_summary,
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
    match run_wave(backend, "cold", 1, tag, null, ctx, timeout_ms) {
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
    match run_wave(backend, "restore", 1, tag, snap, ctx, timeout_ms) {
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

proc run_options(options: Options) [fs, net, process, env, time, error] -> Result[BenchOutput, Error] {
  let root = fs.cwd()?
  let ctx = prepare_paths(root, fp"{options.work}")?
  print f"vm-bench: qemu={ctx.qemu_version} firecracker={ctx.firecracker_version}"
  print f"vm-bench: kernel={ctx.kernel} sha256={ctx.kernel_sha256} initramfs_sha256={ctx.initramfs_sha256}"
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
  for backend in usable_backends {
    for state in options.states {
      if state == "restore" and !(backend in snapshots) {
        continue
      }
      var snapshot_value: Snapshot? = null
      if backend in snapshots {
        snapshot_value = snapshots.get(backend)?
      }
      for conc in options.concs {
        var rows: List[RepResult] = []
        var rep = 0
        while rep < options.reps {
          rep += 1
          let tag = f"{backend_code(backend)}{state_code(state)}{conc}{rep}"
          let load_start = load_average_start()?
          print f"vm-bench: {backend} {state} c={conc} rep={rep}/{options.reps} load1={load_start.one.format(precision: 2)}"
          match run_wave(backend, state, conc, tag, snapshot_value, ctx, options.timeout_ms) {
            Ok(outcome) => {
              let load_end = load_average_start()?
              let row = make_rep(backend, state, conc, rep, outcome, load_start, load_end)?
              rows += [row]
              print f"vm-bench:   done={row.completed}/{conc} fail={row.failures} wall_ms={row.wall_ms.format(precision: 1)} tput={row.throughput_per_hour.format(precision: 1)} p50={row.p50_ms.format(precision: 1)} p95={row.p95_ms.format(precision: 1)} cpu_s={row.cpu_seconds_per_guest.format(precision: 3)} rss_mib={(row.peak_rss_bytes_per_guest / 1048576.0).format(precision: 1)} writes_b={row.write_bytes_per_guest.format(precision: 0)} load1_end={load_end.one.format(precision: 2)}"
            }
            Err(e) => {
              let load_end = load_average_start()?
              let failed_results: List[GuestResult] = [
                GuestResult(index: i, completed: false, latency_ms: 0.0, cpu_seconds: 0.0, peak_rss_bytes: 0, write_bytes: 0, write_disk_bytes: 0, error: e.message)
                for i in range(conc)
              ]
              let outcome = WaveOutcome(
                started_ns: time.monotonic()?,
                marker_wall_ns: time.monotonic()?,
                stopped_ns: time.monotonic()?,
                results: failed_results,
                errors: [f"{backend} {state} c={conc} rep={rep}: {e.message}"],
              )
              let row = make_rep(backend, state, conc, rep, outcome, load_start, load_end)?
              rows += [row]
              print f"vm-bench:   FAILED {e.message}"
            }
          }
        }
        let cell = summarize_cell(backend, state, conc, rows, snapshot_value)?
        cells += [cell]
      }
    }
  }
  let busy_cells = cells.to_queue() |> where .busy |> collect()
  let busy_host = busy_cells.len() > 0
  let output = BenchOutput(
    schema: 1,
    generated_unix_ns: time.now(),
    host: f"{system.uname()?.sysname} {system.uname()?.machine}",
    kernel_path: ctx.kernel.display(),
    kernel_sha256: ctx.kernel_sha256,
    initramfs_sha256: ctx.initramfs_sha256,
    guest_workload_hash: "5a7c9dc5",
    qemu_version: ctx.qemu_version,
    firecracker_version: ctx.firecracker_version,
    vcpus: VCPUS,
    memory_mib: MEM_MIB,
    boot_args_qemu: BOOT_ARGS_QEMU,
    boot_args_firecracker: BOOT_ARGS_FC,
    repetitions: options.reps,
    busy_host:,
    backend_errors:,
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
  let _ = fp"{ctx.work}/w".remove()
  let _ = fp"{ctx.work}/guest".remove()
}

proc print_results(output: BenchOutput) [fs, time, error] -> Result[Unit, Error] {
  let tag = if output.busy_host { "BUSY-HOST" } else { "QUIET" }
  print f"RESULTS ({tag}; repetitions={output.repetitions}, vcpus={output.vcpus}, memory_mib={output.memory_mib})"
  print "| backend | state | conc | rep | n | validated | throughput/h median ±sd [min-max] | p50 ms median ±sd [min-max] | p95 ms median ±sd [min-max] | CPU s/guest median ±sd [min-max] | peak RSS MiB median | host write B/guest median | loadavg1 min-max | host |"
  print "| --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | --- | ---: | ---: | --- | --- |"
  if !output.backend_errors.is_empty() {
    print "BACKEND ERRORS"
    for problem in output.backend_errors {
      print f"- {problem}"
    }
  }
  for cell in output.cells {
    let tput = f"{cell.throughput_per_hour.median.format(precision: 0)} ±{cell.throughput_per_hour.sd.format(precision: 0)} [{cell.throughput_per_hour.min.format(precision: 0)}-{cell.throughput_per_hour.max.format(precision: 0)}]"
    let p50 = f"{cell.p50_ms.median.format(precision: 1)} ±{cell.p50_ms.sd.format(precision: 1)} [{cell.p50_ms.min.format(precision: 1)}-{cell.p50_ms.max.format(precision: 1)}]"
    let p95 = f"{cell.p95_ms.median.format(precision: 1)} ±{cell.p95_ms.sd.format(precision: 1)} [{cell.p95_ms.min.format(precision: 1)}-{cell.p95_ms.max.format(precision: 1)}]"
    let cpu = f"{cell.cpu_seconds_per_guest.median.format(precision: 3)} ±{cell.cpu_seconds_per_guest.sd.format(precision: 3)} [{cell.cpu_seconds_per_guest.min.format(precision: 3)}-{cell.cpu_seconds_per_guest.max.format(precision: 3)}]"
    let rss = cell.peak_rss_bytes_per_guest.median / 1048576.0
    let writes = cell.write_bytes_per_guest.median
    let load_low = cell.loadavg_min_one.format(precision: 2)
    let load_high = cell.loadavg_max_one.format(precision: 2)
    let host_tag = if cell.busy { "BUSY-HOST" } else { "quiet" }
    print f"| {cell.backend} | {cell.state} | {cell.concurrency} | {cell.reps} | {cell.validated_total} | {cell.validated_total}/{cell.validated_total + cell.failure_total} | {tput} | {p50} | {p95} | {cpu} | {rss.format(precision: 1)} | {writes.format(precision: 0)} | {load_low}-{load_high} | {host_tag} |"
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
  Ok(())
}

proc entry() [fs, net, process, env, time, error] {
  match parse_options(args) {
    Ok(options) => {
      match run_options(options) {
        Ok(output) => {
          if output.cells.is_empty() {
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
