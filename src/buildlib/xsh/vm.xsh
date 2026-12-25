##! Supervision of QEMU guests: start one with its own argv, watch its logs for markers, run commands over its serial console, drive QMP (`qmp_run` for steps, `qmp_query` for one command's parsed reply), and end it. A guest has no record beyond its process handle, and `start` binds QEMU's life to the supervisor, so the process that calls `start` must outlive the guest.

## Why a guest could not be started, found, trusted or heard from. `Exited` carries QEMU's status, which can be collected only once. A nonzero guest command status is a `Reply`, not a failure.
export error VmError =
  HostUnsupported(what: Str) |
  GuestFailed(marker: Str) |
  Exited(phase: Str, status: Status) |
  Deadline(phase: Str) |
  Indeterminate(operation: Str)

## The host half of a QEMU invocation, which the consumer does not choose: the executable name, the machine with its hardware accelerator and board options, the CPU model, the serial device name, and the root disk transport.
export type QemuTarget = {
  arch: Str,
  qemu_name: Str,
  machine: Str,
  machine_args: List[Str],
  cpu: Str,
  console: Str,
  block_device: Str,
}

## The host executable and target used by a QEMU invocation.
export type QemuConfig = {qemu: Path, target: QemuTarget}

## The UEFI firmware QEMU installs beside its binary: the read-only code flash and the variable-store template.
export type Firmware = {code: Path, vars: Path}

## A started QEMU process and the two logs its output goes to. The process handle is the only record of whether the guest is running or has exited.
export type Guest = {handle: ProcessHandle, console_log: Path, qemu_log: Path}

## What `watch` saw: the milliseconds until the marker, and QEMU's status when it had already exited by then. A status here is the only copy, so `wait_exit` applies only when it is null.
export type Ready = {elapsed_ms: Int, exited: Status?}

## The exit status and the output of one guest console command.
export type Reply = {status: Int, text: Str}

const poll_ms = 20
const send_timeout_ms = 5000
const send_settle_ms = 100
const reply_limit = 8388608
const scan_chunk = 1048576
const stop_grace = 5s
const socket_path_limit = 104

## Whether a lost response may hide a completed mutation.
export enum QmpRequestKind { QmpReadOnly, QmpMutation }

## A command or a pause in milliseconds between commands in one QMP session.
export enum QmpStep { QmpExecute(Str, Str, QmpRequestKind), QmpDelay(Int) }

## Protocol failures, command rejections carrying QEMU's error class and desc, and uncertain mutation outcomes.
export error QmpError = Protocol(message: Str) | Rejected(class: Str, message: Str) | Indeterminate(operation: Str)

proc qmp_wait(fd: Int, event: Str, deadline: Int) {
  let remaining = deadline - time.monotonic()?
  return Err(QmpError.Protocol("QMP deadline expired")) when remaining <= 0
  let ready = unix.poll_fd(fd, [event], timeout_ms: (remaining + 999999) / 1000000)?
  if ! (event in ready) { return Err(QmpError.Protocol("QMP socket unavailable or timed out")) }
}

type QmpFrame = {message: Any, pending: Bytes}

type QmpReply = {value: Any, pending: Bytes}

proc qmp_frame(fd: Int, pending: Bytes, deadline: Int) -> Result[QmpFrame, Error] {
  var buffer = pending
  var scanned = 0
  loop {
    return Err(QmpError.Protocol("QMP deadline expired")) when time.monotonic()? >= deadline
    let endings = regex.find_bytes("\n", buffer.slice(scanned))?
    if ! endings.is_empty() {
      let end = scanned + endings[0].start
      return Err(QmpError.Protocol("QMP frame exceeds 1 MiB")) when end > 1048576
      let message = json.decode(buffer.slice(0, end) as Str)?
      return Err(QmpError.Protocol("QMP deadline expired")) when time.monotonic()? >= deadline
      return {message, pending: buffer.slice(end + 1)}
    }

    return Err(QmpError.Protocol("QMP frame exceeds 1 MiB")) when buffer.len() > 1048576
    scanned = buffer.len()
    qmp_wait(fd, "readable", deadline)
    let part = unix.read_fd(fd, 4096)?
    return Err(QmpError.Protocol("QMP socket closed")) when part.is_empty()
    buffer = bytes.concat([buffer, part])
  }
}

proc qmp_send(fd: Int, payload: Bytes, deadline: Int) {
  var offset = 0
  while offset < payload.len() {
    qmp_wait(fd, "writable", deadline)
    let written = unix.write_fd(fd, payload.slice(offset))?
    return Err(QmpError.Protocol("QMP socket closed while writing")) when written == 0
    offset += written
  }
}

proc qmp_response(fd: Int, pending: Bytes, id: Int, deadline: Int) -> Result[QmpReply, Error] {
  var buffer = pending
  loop {
    let frame = qmp_frame(fd, buffer, deadline)?
    buffer = frame.pending
    let message = frame.message
    continue when json.get(message, ["event"], null) != null
    if json.get(message, ["id"], null) != id { return Err(QmpError.Protocol("unexpected QMP response id")) }
    let failure = json.get(message, ["error"], null)
    if failure != null {
      let kind = match json.get(failure, ["class"], "").require(Str) {
        Ok(text) => text
        Err(_) => ""
      }
      let detail = match json.get(failure, ["desc"], "").require(Str) {
        Ok(text) => text
        Err(_) => ""
      }
      return Err(QmpError.Rejected(class: kind, message: detail))
    }

    return {value: json.get(message, ["return"])?, pending: buffer}
  }
}

proc qmp_command(
  fd: Int,
  pending: Bytes,
  execute: Str,
  arguments: Any,
  id: Int,
  deadline: Int,
) -> Result[QmpReply, Error] {
  let request = json.encode({execute, arguments, id})? + "\n"
  qmp_send(fd, bytes.from_text(request), deadline)
  qmp_response(fd, pending, id, deadline)?
}

## Execute ordered steps on one Unix connection with a session deadline.
export proc qmp_run(
  socket: Path,
  steps: List[QmpStep],
  timeout_ms: Int,
) [net, process, time, error] -> Result[Unit, Error] {
  return Err(QmpError.Protocol("QMP timeout must be positive")) when timeout_ms <= 0
  qmp_run_until(socket, steps, time.monotonic()? + timeout_ms * 1000000)
}

## Execute ordered steps before an absolute process-local monotonic deadline in nanoseconds.
export proc qmp_run_until(
  socket: Path,
  steps: List[QmpStep],
  deadline: Int,
) [net, process, time, error] -> Result[Unit, Error] {
  let remaining = deadline - time.monotonic()?
  return Err(QmpError.Protocol("QMP deadline expired")) when remaining <= 0
  let fd = unix.connect_stream(socket, timeout: time.millis((remaining + 999999) / 1000000))?
  defer unix.close_fd(fd)
  let greeting = qmp_frame(fd, b"", deadline)?
  let _ = json.get(greeting.message, ["QMP"])?.require(Record)?
  let capabilities = qmp_command(fd, greeting.pending, "qmp_capabilities", {}, 1, deadline)?
  var pending = capabilities.pending
  var id = 2
  for step in steps {
    match step {
      QmpDelay(milliseconds) => {
        if milliseconds < 0 or milliseconds * 1000000 > deadline - time.monotonic()? {
          return Err(QmpError.Protocol("QMP delay exceeds deadline"))
        }

        time.sleep(time.millis(milliseconds))
      }
      QmpExecute(execute, arguments, kind) => {
        let decoded = json.decode(arguments)?
        let result = qmp_command(fd, pending, execute, decoded, id, deadline)
        match result {
          Ok(reply) => {
            pending = reply.pending
            id += 1
          }
          Err(QmpError.Rejected {class, message}) => return Err(QmpError.Rejected(class:, message:))
          Err(failure) => {
            return Err(QmpError.Indeterminate(execute)) when kind == QmpMutation
            return Err(failure)
          }
        }
      }
    }
  }

  Ok()
}

## Run one QMP command on a fresh Unix connection and return its parsed `return` value. Capability negotiation shares the same deadline, which covers connecting, greeting, capabilities, any interleaved async events and the reply; frames keep the 1 MiB limit. A QMP error reply is `QmpError.Rejected` with QEMU's error `class`, and its `desc` as the `message` an uncaught failure prints.
export proc qmp_query(
  socket: Path,
  execute: Str,
  arguments: Any,
  timeout_ms: Int,
) [net, process, time, error] -> Result[Any, Error] {
  return Err(QmpError.Protocol("QMP timeout must be positive")) when timeout_ms <= 0
  let deadline = time.monotonic()? + timeout_ms * 1000000
  let remaining = deadline - time.monotonic()?
  return Err(QmpError.Protocol("QMP deadline expired")) when remaining <= 0
  let fd = unix.connect_stream(socket, timeout: time.millis((remaining + 999999) / 1000000))?
  defer unix.close_fd(fd)
  let greeting = qmp_frame(fd, b"", deadline)?
  let _ = json.get(greeting.message, ["QMP"])?.require(Record)?
  let capabilities = qmp_command(fd, greeting.pending, "qmp_capabilities", {}, 1, deadline)?
  let reply = qmp_command(fd, capabilities.pending, execute, arguments, 2, deadline)?
  Ok(reply.value)
}

## The QEMU target for a host: the guest is the host's architecture, so the image runs under HVF on macOS and KVM on Linux.
export pure qemu_target(os: Str, arch: Str) -> Result[QemuTarget, Error] {
  let arm_console = "ttyAMA0"

  if os == "Darwin" and arch == "aarch64" {
    return {
      arch,
      qemu_name: "qemu-system-aarch64",
      machine: "virt,accel=hvf,highmem=on",
      machine_args: [],
      cpu: "host",
      console: arm_console,
      block_device: "virtio-blk-device",
    }
  }

  if os == "Linux" and arch == "aarch64" {
    return {
      arch,
      qemu_name: "qemu-system-aarch64",
      machine: "virt,accel=kvm",
      machine_args: [],
      cpu: "host",
      console: arm_console,
      block_device: "virtio-blk-device",
    }
  }

  if os == "Linux" and arch == "x86_64" {
    return {
      arch,
      qemu_name: "qemu-system-x86_64",
      machine: "q35,accel=kvm",
      machine_args: ["-vga", "none"],
      cpu: "host",
      console: "ttyS0",
      block_device: "virtio-blk-pci",
    }
  }

  Err(
    VmError.HostUnsupported(
      f"no QEMU target for {os} {arch}; guests run natively on macOS aarch64 or Linux aarch64/x86_64",
    ),
  )
}

## The running host's QEMU target.
export proc host_target() [env, error] -> Result[QemuTarget, Error] {
  let os = system.uname()?
  let arch = match os.machine {
    "arm64" | "aarch64" => "aarch64",
    "amd64" | "x86_64" => "x86_64",
    other => other,
  }

  qemu_target(os.sysname, arch)?
}

## Resolve only the documented host-side QEMU configuration surface: QEMU_SYSTEM_<ARCH> or the target's QEMU on PATH.
export proc qemu_config(target: QemuTarget) [process, env, error] -> Result[QemuConfig, Error] {
  let raw_qemu = (env.get(f"QEMU_SYSTEM_{target.arch.upper()}") ?? "").trim()
  let qemu = if raw_qemu == "" { process.which(target.qemu_name)? } else { fp"{raw_qemu}" }
  {qemu, target}
}

## Resolve the firmware QEMU ships under share/qemu beside the bin directory that holds the QEMU binary. QEMU names both variable stores after the 32-bit architecture.
export proc firmware(config: QemuConfig) [fs, error] -> Result[Firmware, Error] {
  let share = fp"{config.qemu.parent.parent}/share/qemu"
  let found = match config.target.arch {
    "x86_64" => Firmware(code: fp"{share}/edk2-x86_64-code.fd", vars: fp"{share}/edk2-i386-vars.fd"),
    "aarch64" => Firmware(code: fp"{share}/edk2-aarch64-code.fd", vars: fp"{share}/edk2-arm-vars.fd"),
    other => { return Err(VmError.HostUnsupported(f"firmware boot is not supported on {other}")) },
  }

  for image in [found.code, found.vars] {
    guard image.exists() and image.is_file() else {
      return Err(VmError.HostUnsupported(f"QEMU UEFI firmware is missing: {image}"))
    }
  }

  found
}

## QEMU option values escape a literal comma by doubling it.
export pure qemu_option_value(text: Str) -> Str {
  text.replace(",", with: ",,")
}

## Create DEST as a QCOW2 overlay of BASE. The base is only the backing file: nothing opens it for writing.
export proc overlay(base: Path, dest: Path) [fs, process, error] -> Result[Unit, Error] {
  let backing = path.absolute(base)?
  guard backing.is_file() else { fail f"overlay base is not a file: {base}" }
  guard backing != path.absolute(dest)? else { fail "overlay destination is its base" }
  let image = process.which("qemu-img")?
  let made = run.capture --text --timeout=60s $image create -f qcow2 -b $backing -F qcow2 $dest
  guard made.status.ok else { fail f"qemu-img create failed: {made.stderr.trim()}" }
}

const experimental_tree = "experimental"

## Whether a `/proc/PID/cgroup` listing puts its process in the experimental cgroup tree, judged by the unified-hierarchy line `0::PATH`.
export pure inside_experimental(listing: Str) -> Bool {
  for line in listing.lines() {
    let fields = line.split("::")
    if fields.len() >= 2 and fields[0] == "0" {
      return fields[1] == f"/{experimental_tree}" or fields[1].starts_with(f"/{experimental_tree}/")
    }
  }

  false
}

# A host with `ROOT/experimental` runs experimental workloads under enforced budgets, so a guest started from outside that tree is refused; a host without it, such as a hosted runner or a Mac, is unconstrained.
proc within_budget(root: Path, self_cgroup: Path) [fs, error] -> Result[Unit, Error] {
  let tree = fp"{root}/{experimental_tree}"
  return Ok() unless tree.exists()
  guard self_cgroup.exists() else {
    return Err(VmError.HostUnsupported(f"{tree} exists but {self_cgroup} cannot be read to place this process in it"))
  }

  let own = self_cgroup.read_text()?
  return Ok() when inside_experimental(own)
  Err(
    VmError.HostUnsupported(
      f"{tree} exists, so a guest must start inside it, but this process is not: run it through doas smolrunners-launcher --cgroup {tree}/CLASS/JOB --memory-max SIZE -- COMMAND",
    ),
  )
}

## Start QEMU from the consumer's whole ARGV (argv[0] first) with its output in the two logs, and return the guest. `-run-with exit-with-parent=on` is appended, so QEMU dies with the process that calls this, even when that process is killed; HostUnsupported when QEMU lacks the option, ARGV daemonizes, or the host has the experimental cgroup tree at `CGROUP_ROOT/experimental` and the calling process (placed by `SELF_CGROUP`) is outside it. The returned guest is the caller's to `stop`.
export proc start(
  qemu: Path,
  argv: List[Str],
  console_log: Path,
  qemu_log: Path,
  cgroup_root: Path = p"/sys/fs/cgroup",
  self_cgroup: Path = p"/proc/self/cgroup",
) [fs, process, error] -> Result[Guest, Error] {
  return Err(VmError.HostUnsupported("-daemonize detaches QEMU from its supervisor")) when "-daemonize" in argv
  within_budget(cgroup_root, self_cgroup)?
  let help = run.capture --text $qemu -run-with help
  guard "  exit-with-parent=" in help.stdout else {
    return Err(VmError.HostUnsupported(f"{qemu} has no -run-with exit-with-parent"))
  }

  console_log.remove()
  qemu_log.remove()
  let handle = spawn process.command_argv(
    qemu,
    [@argv, "-run-with", "exit-with-parent=on"],
    stdout: console_log,
    stderr: qemu_log,
    stdout_append: true,
    stderr_append: true,
  )?
  Guest(handle:, console_log:, qemu_log:)
}

pure printable(data: Bytes) -> Str {
  data.utf8() ?? (bytes.from_ints([byte for byte in data if byte < 128]) ?? b"").utf8() ?? ""
}

## The console log and the QEMU log as one text: fatal QEMU diagnostics can be emitted on stderr rather than serial. A read can land inside a character, so text that is not UTF-8 is reduced to its ASCII bytes, not refused.
export proc qemu_log_text(console_log: Path, qemu_log: Path) [fs, error] -> Result[Str, Error] {
  let console = if console_log.exists() { printable(console_log.read_bytes()?) } else { "" }
  let qemu = if qemu_log.exists() { printable(qemu_log.read_bytes()?) } else { "" }
  f"""{console}
{qemu}"""
}

type Scan = {seen: Int, offset: Int}

pure longest(markers: List[Str]) -> Int {
  var length = 0
  for marker in markers {
    length = marker.byte_len() when marker.byte_len() > length
  }

  length
}

# How often MARKER occurs in DATA, leaving out each occurrence that ends within the first KNOWN bytes.
pure count_past(data: Bytes, marker: Bytes, known: Int) -> Int {
  var count = 0
  var at = if known >= marker.len() { known - marker.len() + 1 } else { 0 }
  while at < data.len() {
    let found = data.find(marker, start: at)
    guard found != null else { break }
    count += 1
    at = found + 1
  }

  count
}

# Look for the markers in what LOG holds past OFFSET. Each read starts OVERLAP bytes early, so a marker that straddles two reads is still seen whole.
proc scan_log(
  log: Path,
  offset: Int,
  overlap: Int,
  ready: Str,
  failures: List[Str],
) [fs, error] -> Result[Scan, Error] {
  return {seen: 0, offset} unless log.exists()
  let end = log.metadata()?.size
  let marker_bytes = bytes.from_text(ready)
  var seen = 0
  var at = offset
  while at < end {
    let start = if at > overlap { at - overlap } else { 0 }
    let length = if end - start < scan_chunk { end - start } else { scan_chunk }
    let data = bytes.read_at(log, start, length)?
    for marker in failures {
      return Err(VmError.GuestFailed(marker)) when bytes.from_text(marker) in data
    }

    seen += count_past(data, marker_bytes, at - start)
    at = start + length
  }

  {seen, offset: at}
}

## Wait until READY has appeared OCCURRENCES times in the guest's logs, counted from the start of both logs. FROM, the start of the reported milliseconds, is a `time.monotonic()` reading. A failure marker beats the ready marker, an early QEMU exit is reported at once, and DEADLINE is an absolute `time.monotonic()` reading.
export proc watch(
  guest: Guest,
  ready: Str,
  failures: List[Str],
  from: Int,
  deadline: Int,
  occurrences: Int = 1,
) [fs, process, time, error] -> Result[Ready, Error] {
  assert occurrences >= 1, "watch needs at least one occurrence"
  let overlap = longest([ready, @failures])
  var console_at = 0
  var qemu_at = 0
  var seen = 0
  loop {
    let now = time.monotonic()?
    let console = scan_log(guest.console_log, console_at, overlap, ready, failures)?
    let qemu = scan_log(guest.qemu_log, qemu_at, overlap, ready, failures)?
    seen += console.seen + qemu.seen
    return {elapsed_ms: (now - from) / 1000000, exited: null} when seen >= occurrences
    console_at = console.offset
    qemu_at = qemu.offset

    let left = deadline - now
    return Err(VmError.Deadline("watch")) when left <= 0
    let step = if left < poll_ms * 1000000 { (left + 999999) / 1000000 } else { poll_ms }
    if let done = process.wait_timeout([guest.handle], timeout: time.millis(step))? {
      let last_console = scan_log(guest.console_log, console_at, overlap, ready, failures)?
      let last_qemu = scan_log(guest.qemu_log, qemu_at, overlap, ready, failures)?
      if seen + last_console.seen + last_qemu.seen >= occurrences {
        return {elapsed_ms: (time.monotonic()? - from) / 1000000, exited: done.status}
      }

      return Err(VmError.Exited("watch", done.status))
    }
  }
}

## Wait until QEMU exits, normally because the guest powered itself off, and return its status. DEADLINE is an absolute `time.monotonic()` reading.
export proc wait_exit(guest: Guest, deadline: Int) [process, time, error] -> Result[Status, Error] {
  let left = deadline - time.monotonic()?
  let done = process.wait_timeout(
    [guest.handle],
    timeout: time.millis(if left > 0 { (left + 999999) / 1000000 } else { 0 }),
  )?
  guard done != null else { return Err(VmError.Deadline("wait_exit")) }
  done.status
}

## End the guest: TERM, then KILL after five seconds, then reap. Safe on a guest that already exited.
export proc stop(guest: Guest) [process, error] -> Result[Unit, Error] {
  guest.handle.cancel(signal: "TERM", kill_after: stop_grace)
}

## The serial arguments that put the guest console on a Unix socket at SOCKET and record all of its output in LOG. HostUnsupported when the socket path is longer than a Unix socket address allows on any supported host, checked before QEMU starts.
export pure console_argv(socket: Path, log: Path) -> Result[List[Str], Error] {
  guard socket.display().byte_len() <= socket_path_limit else {
    return Err(VmError.HostUnsupported(f"console socket path exceeds the {socket_path_limit}-byte limit: {socket}"))
  }

  [
    "-chardev",
    f"socket,id=vmconsole,path={qemu_option_value(socket.display())},server=on,wait=off,logfile={qemu_option_value(log.display())},logappend=on",
    "-serial",
    "chardev:vmconsole",
  ]
}

proc wait_fd(fd: Int, event: Str, deadline: Int, phase: Str) {
  let left = deadline - time.monotonic()?
  return Err(VmError.Deadline(phase)) when left <= 0
  let ready = unix.poll_fd(fd, [event], timeout_ms: (left + 999999) / 1000000)?
  return Err(VmError.Deadline(phase)) when ready.is_empty()
}

proc send_all(
  fd: Int,
  payload: Bytes,
  deadline: Int,
  operation: Str,
) {
  var sent = 0
  while sent < payload.len() {
    wait_fd(fd, "writable", deadline, "console send")
    match unix.write_fd(fd, payload.slice(sent)) {
      Ok(count) => sent += count
      Err(failure) => {
        return Err(VmError.Indeterminate(operation)) when sent > 0
        return Err(failure)
      }
    }
  }
}

## Send TEXT to the guest console, for installer prompts, which are not shell commands. Send nothing before `watch` has seen a prompt: bytes sent earlier are lost. The connection stays open until the console has been quiet for a moment, because QEMU drops what it has not yet fed the guest when the client hangs up.
export proc console_send(socket: Path, text: Str) [net, process, time, error] -> Result[Unit, Error] {
  let deadline = time.monotonic()? + send_timeout_ms * 1000000
  let fd = unix.connect_stream(socket, timeout: time.millis(send_timeout_ms))?
  defer unix.close_fd(fd)
  send_all(fd, bytes.from_text(text), deadline, "console_send")
  while time.monotonic()? < deadline {
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: send_settle_ms)?
    return when ready.is_empty()
    return when unix.read_fd(fd, 65536)?.is_empty()
  }
}

proc console_reply(
  fd: Int,
  command: Str,
  nonce: Str,
  deadline: Int,
) -> Result[Reply, Error] {
  let finish = f"vm-{nonce}-[0-9]+-end"
  var seen = b""
  loop {
    wait_fd(fd, "readable", deadline, "console reply")
    let part = unix.read_fd(fd, 65536)?
    return Err(VmError.Indeterminate(command)) when part.is_empty()
    let before = seen.len()
    seen = bytes.concat([seen, part])
    return Err(VmError.Indeterminate(command)) when seen.len() > reply_limit
    let skip = if before > 64 { before - 64 } else { 0 }
    let hit = regex.find_bytes(finish, seen.slice(skip), extended: true)?
    continue when hit.is_empty()
    let end = skip + hit[0].start
    let status = seen[end..skip + hit[0].end].utf8()?.split("-")[2] as Int
    let begun = regex.find_bytes(f"vm-{nonce}-begin.?\n", seen.slice(0, end), extended: true)?
    let first = if begun.is_empty() { 0 } else { begun[0].end }
    let body = seen[first..end]
    return {status, text: printable(body).replace("\r\n", with: "\n")}
  }
}

## Run COMMAND, one shell line, at the prompt of the guest console on SOCKET and return its status and output, for a console that `console_argv` set up. DEADLINE is an absolute `time.monotonic()` reading for the whole call. A reply lost after the command was sent is Indeterminate and is never retried, since the command may have run. A kernel message printed inside the reply's end marker hides it and the call runs to its DEADLINE, so quiet the guest's kernel console first.
export proc console_run(
  socket: Path,
  command: Str,
  deadline: Int,
) [net, process, env, time, error] -> Result[Reply, Error] {
  let seed = bytes.concat([random.bytes(8)?, bytes.from_text(f"{time.monotonic()?}")])
  let nonce = seed.sha256().hex()[0..16]
  let left = deadline - time.monotonic()?
  return Err(VmError.Deadline("console connect")) when left <= 0
  let fd = unix.connect_stream(socket, timeout: time.millis((left + 999999) / 1000000))?
  defer unix.close_fd(fd)
  send_all(fd, bytes.from_text(f"echo vm-{nonce}-begin; {command}; echo vm-{nonce}-$?-end\n"), deadline, command)
  match console_reply(fd, command, nonce, deadline) {
    Ok(reply) => Ok(reply)
    Err(VmError.Deadline {phase}) => Err(VmError.Deadline(phase))
    Err(_) => Err(VmError.Indeterminate(command))
  }
}

type QemuQmpKey = {type: Str, data: Str}

type QemuQmpKeyData = {key: QemuQmpKey, down: Bool}

type QemuQmpKeyEvent = {type: Str, data: QemuQmpKeyData}

## One QMP step that presses or releases KEYS, named by their QMP key codes.
export proc key_step(keys: List[Str], down: Bool) -> Result[QmpStep, Error] {
  let events: List[QemuQmpKeyEvent] = [
    {type: "key", data: {key: {type: "qcode", data: key}, down}}
    for key in keys
  ]
  Ok(.QmpExecute("input-send-event", json.encode({events})?, QmpMutation))
}

## Pause or resume a disposable guest without retrying an unknown outcome.
export enum QemuControl { QemuStop, QemuContinue }

## Send one pause or resume command over the native Unix stream.
export proc qemu_control(socket: Path, control: QemuControl) [net, process, time, error] -> Result[Unit, Error] {
  let command = match control { QemuStop => "stop", QemuContinue => "cont" }
  qmp_run(socket, [.QmpExecute(command, "{}", QmpMutation)], 5000)
}

## A screenshot is proof evidence only when QMP wrote nonempty image bytes.
export proc screenshot_is_valid(path_value: Path) [fs, error] -> Result[Bool, Error] {
  path_value.exists()? and path_value.is_file()? and path_value.metadata()?.size > 0
}
