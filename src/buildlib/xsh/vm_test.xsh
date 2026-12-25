use vm

const SECOND = 1000000000
const MILLISECOND = 1000000

type Console = {handle: ProcessHandle, socket: Path, record: Path}

pure fake_qemu(ctx: TestContext) -> Path {
  fp"{ctx.file.parent}/fixtures/vm/fake-qemu"
}

# Where the cgroups of a fake host are: none by default, so these tests do not depend on the host they run on.
proc launch_in(
  ctx: TestContext,
  actions: List[Str],
  tree: Bool,
  own: Str?,
) [fs, process, error] -> Result[vm.Guest, Error] {
  let dir = test.temp_dir(ctx, name: "vm")?
  let qemu = fake_qemu(ctx)
  let root = fp"{dir}/cgroup"
  root.mkdir(parents: true)?
  fp"{root}/experimental".mkdir()? when tree
  let self_cgroup = fp"{dir}/self-cgroup"
  if let text = own {
    self_cgroup.write(text)?
  }

  vm.start(
    qemu,
    [qemu.display(), @actions],
    fp"{dir}/console.log",
    fp"{dir}/qemu.log",
    cgroup_root: root,
    self_cgroup:,
  )
}

proc launch(ctx: TestContext, actions: List[Str]) [fs, process, error] -> Result[vm.Guest, Error] {
  launch_in(ctx, actions, false, null)
}

proc ready_within(
  guest: vm.Guest,
  marker: Str,
  failures: List[Str],
  limit_ms: Int,
) [fs, process, time, error] -> Result[vm.Ready, Error] {
  let began = time.monotonic()?
  vm.watch(guest, marker, failures, began, began + limit_ms * MILLISECOND)
}

proc is_gone(pid: Int) [process, error] -> Result[Bool, Error] {
  for entry in process.list()? |> where .pid == pid {
    return false
  }

  true
}

test test_start_runs_the_consumers_argv_and_appends_exit_with_parent { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  let guest = launch(ctx, ["record", record.display(), "print", "READY", "hold"])?
  defer vm.stop(guest)
  let seen = ready_within(guest, "READY", [], 10000)?
  assert seen.exited == null and seen.elapsed_ms >= 0 and seen.elapsed_ms < 10000, f"{seen.elapsed_ms} ms"
  assert record.read_lines()? == [
    "record",
    record.display(),
    "print",
    "READY",
    "hold",
    "-run-with",
    "exit-with-parent=on",
  ]
}

test test_start_refuses_an_argv_that_daemonizes { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  match launch(ctx, ["record", record.display(), "-daemonize"]) {
    Err(vm.VmError.HostUnsupported {what}) => assert "-daemonize" in what, what
    else => fail "expected HostUnsupported for -daemonize"
  }

  assert ! record.exists()?, "QEMU was started"
}

test test_start_requires_qemu_to_support_exit_with_parent { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  env ({FAKE_QEMU_NO_EXIT_WITH_PARENT: "1"}) {
    match launch(ctx, ["record", record.display()]) {
      Err(vm.VmError.HostUnsupported {what}) => assert "exit-with-parent" in what, what
      else => fail "expected HostUnsupported without exit-with-parent"
    }
  }?
  assert ! record.exists()?, "QEMU was started"
}

test test_a_cgroup_listing_is_inside_only_under_the_experimental_tree { |_|
  for inside in ["0::/experimental\n", "0::/experimental/bench/job\n", "12:memory:/x\n0::/experimental/agent\n"] {
    assert vm.inside_experimental(inside), inside
  }

  for outside in [
    "",
    "0::/\n",
    "0::/user.slice/session-1.scope\n",
    "0::/experimental-other/job\n",
    "0::/openrc.stuff/experimental\n",
    "12:memory:/experimental\n",
  ] {
    assert ! vm.inside_experimental(outside), outside
  }
}

test test_start_refuses_a_caller_outside_the_experimental_tree { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  match launch_in(ctx, ["record", record.display()], true, "0::/user.slice/session-1.scope\n") {
    Err(vm.VmError.HostUnsupported {what}) => assert "experimental" in what and "smolrunners-launcher" in what, what
    else => fail "expected HostUnsupported outside the experimental tree"
  }

  assert ! record.exists()?, "QEMU was started"
}

test test_start_refuses_when_the_tree_exists_and_the_callers_cgroup_is_unreadable { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  match launch_in(ctx, ["record", record.display()], true, null) {
    Err(vm.VmError.HostUnsupported {what}) => assert "cannot be read" in what, what
    else => fail "expected HostUnsupported without the caller's cgroup"
  }

  assert ! record.exists()?, "QEMU was started"
}

test test_start_runs_a_caller_inside_the_experimental_tree { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  let guest = launch_in(ctx, ["record", record.display(), "print", "READY", "hold"], true, "0::/experimental/agent/job\n")?
  defer vm.stop(guest)
  let _ = ready_within(guest, "READY", [], 10000)?
  assert record.exists()?, "QEMU was not started"
}

test test_start_leaves_a_host_without_the_tree_alone { |ctx|
  let record = fp"{test.temp_dir(ctx, name: "argv")?}/argv"
  let guest = launch_in(ctx, ["record", record.display(), "print", "READY", "hold"], false, "0::/user.slice/session-1.scope\n")?
  defer vm.stop(guest)
  let _ = ready_within(guest, "READY", [], 10000)?
  assert record.exists()?, "QEMU was not started"
}

test test_a_failure_marker_beats_the_ready_marker { |ctx|
  for actions in [
    ["print", "READY", "print", "FAILED boom", "hold"],
    ["print", "FAILED boom", "print", "READY", "hold"],
    ["warn", "FAILED boom", "print", "READY", "hold"],
    ["print", "READY", "warn", "PANIC", "hold"],
  ] {
    let guest = launch(ctx, actions)?
    defer vm.stop(guest)
    match ready_within(guest, "READY", ["FAILED", "PANIC"], 10000) {
      Err(vm.VmError.GuestFailed {marker}) => assert marker == "FAILED" or marker == "PANIC", marker
      else => fail f"{actions.join(" ")}: expected GuestFailed"
    }
  }
}

test test_an_early_exit_is_reported_at_once { |ctx|
  let guest = launch(ctx, ["print", "booting", "exit", "3"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  match vm.watch(guest, "READY", ["FAILED"], began, began + 60 * SECOND) {
    Err(vm.VmError.Exited {phase, status}) => {
      assert phase == "watch", phase
      assert status.exit_code()? == 3
    }
    else => fail "expected Exited"
  }

  let waited = (time.monotonic()? - began) / MILLISECOND
  assert waited < 5000, f"reported after {waited} ms"
}

test test_a_ready_marker_printed_before_the_exit_still_counts_and_the_status_survives { |ctx|
  let guest = launch(ctx, ["sleep", "0.1", "print", "READY", "exit", "4"])?
  defer vm.stop(guest)
  let seen = ready_within(guest, "READY", [], 10000)?
  let status = seen.exited ?? vm.wait_exit(guest, time.monotonic()? + 10 * SECOND)?
  assert status.exit_code()? == 4
}

test test_watch_waits_for_the_requested_occurrence { |ctx|
  let began = time.monotonic()?
  let guest = launch(ctx, ["print", "READY", "sleep", "0.3", "print", "READY", "hold"])?
  defer vm.stop(guest)
  let ready = vm.watch(guest, "READY", [], began, began + 10 * SECOND, occurrences: 2)?
  assert ready.elapsed_ms >= 300, f"{ready.elapsed_ms} ms"
}

test test_watch_counts_a_marker_at_the_edge_of_a_read_once { |ctx|
  for before in [0, 1, 4, 5, 6] {
    let guest = launch(ctx, ["hold"])?
    defer vm.stop(guest)
    guest.console_log.write(bytes.concat([bytes.zero(1048576 - before)?, b"READY", bytes.zero(64)?]))
    let began = time.monotonic()?
    let _ = vm.watch(guest, "READY", ["longer than READY"], began, began + 10 * SECOND)?
    match vm.watch(guest, "READY", ["longer than READY"], began, time.monotonic()? + 100 * MILLISECOND, occurrences: 2) {
      Err(vm.VmError.Deadline {..}) => {}
      else => fail f"a marker {before} bytes before the edge was counted twice"
    }
  }
}

test test_watch_refuses_to_wait_for_no_occurrence { |ctx|
  let guest = launch(ctx, ["hold"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  match vm.watch(guest, "READY", [], began, began + 100 * MILLISECOND, occurrences: 0) {
    Err(AssertionError.Failed {..}) => {}
    else => fail "expected a refusal"
  }
}

test test_watch_counts_one_occurrence_once { |ctx|
  let guest = launch(ctx, ["print", "READY", "sleep", "0.1", "print", "later", "hold"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  match vm.watch(guest, "READY", ["a failure marker much longer than both lines"], began, began + 500 * MILLISECOND, occurrences: 2) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "watch", phase
    else => fail "expected Deadline"
  }
}

test test_watch_keeps_its_count_when_qemu_exits { |ctx|
  let guest = launch(ctx, ["print", "READY", "sleep", "0.2", "print", "READY", "exit", "0"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  let ready = vm.watch(guest, "READY", [], began, began + 10 * SECOND, occurrences: 2)?
  assert ready.elapsed_ms >= 200, f"{ready.elapsed_ms} ms"
}

test test_watch_adds_the_occurrences_of_both_logs { |ctx|
  let guest = launch(ctx, ["print", "READY", "warn", "READY", "exit", "0"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  assert vm.watch(guest, "READY", [], began, began + 10 * SECOND, occurrences: 2)?.elapsed_ms < 10000
}

test test_watch_stops_at_its_deadline { |ctx|
  let guest = launch(ctx, ["print", "booting", "hold"])?
  defer vm.stop(guest)
  let began = time.monotonic()?
  match vm.watch(guest, "READY", [], began, began + 300 * MILLISECOND) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "watch", phase
    else => fail "expected Deadline"
  }

  let waited = (time.monotonic()? - began) / MILLISECOND
  assert waited >= 300 and waited < 5000, f"returned after {waited} ms"
}

test test_wait_exit_returns_the_qemu_status_and_stops_at_its_deadline { |ctx|
  let powered_off = launch(ctx, ["sleep", "0.2", "exit", "7"])?
  defer vm.stop(powered_off)
  let status = vm.wait_exit(powered_off, time.monotonic()? + 10 * SECOND)?
  assert status.exit_code()? == 7

  let running = launch(ctx, ["hold"])?
  defer vm.stop(running)
  match vm.wait_exit(running, time.monotonic()? + 200 * MILLISECOND) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "wait_exit", phase
    else => fail "expected Deadline"
  }
}

test test_stop_ends_a_live_guest { |ctx|
  let guest = launch(ctx, ["print", "UP", "hold"])?
  let _ = ready_within(guest, "UP", [], 10000)?
  let pid = guest.handle.pid
  let began = time.monotonic()?
  vm.stop(guest)?
  assert (time.monotonic()? - began) / MILLISECOND < 3000, "TERM did not end the guest"
  assert is_gone(pid)?, "the guest is still listed"
}

test test_stop_kills_a_guest_that_ignores_term_after_five_seconds { |ctx|
  let guest = launch(ctx, ["ignore-term", "print", "UP", "hold"])?
  let _ = ready_within(guest, "UP", [], 10000)?
  let pid = guest.handle.pid
  let began = time.monotonic()?
  vm.stop(guest)?
  let took = (time.monotonic()? - began) / MILLISECOND
  assert took >= 4500 and took < 9000, f"stop took {took} ms"
  assert is_gone(pid)?, "the guest is still listed"
}

test test_stop_is_safe_on_a_guest_that_already_exited { |ctx|
  let collected = launch(ctx, ["exit", "0"])?
  let _ = vm.wait_exit(collected, time.monotonic()? + 10 * SECOND)?
  vm.stop(collected)?
  vm.stop(collected)?

  let unreaped = launch(ctx, ["exit", "0"])?
  let pid = unreaped.handle.pid
  time.sleep(300ms)
  vm.stop(unreaped)?
  assert is_gone(pid)?, "the exited guest is still listed"
}

pure long_path(length: Int) -> Path {
  let prefix = "/tmp/"
  fp"{prefix}{["a" for index in range(length - prefix.byte_len())].join("")}"
}

test test_console_argv_names_the_socket_and_the_complete_log { |_|
  let argv = vm.console_argv(p"/tmp/vm.sock", p"/tmp/vm,console.log")?
  assert argv == [
    "-chardev",
    "socket,id=vmconsole,path=/tmp/vm.sock,server=on,wait=off,logfile=/tmp/vm,,console.log,logappend=on",
    "-serial",
    "chardev:vmconsole",
  ]
}

test test_console_argv_rejects_a_socket_path_over_the_platform_limit { |_|
  let _ = vm.console_argv(long_path(104), p"/tmp/vm.log")?
  for length in [105, 107, 108, 200] {
    match vm.console_argv(long_path(length), p"/tmp/vm.log") {
      Err(vm.VmError.HostUnsupported {what}) => assert "104" in what, what
      else => fail f"a {length}-byte socket path was accepted"
    }
  }
}

proc serve(ctx: TestContext, mode: Str) [fs, process, env, time, error] -> Result[Console, Error] {
  let dir = test.temp_dir(ctx, name: "console")?
  let seed = bytes.concat([random.bytes(8)?, bytes.from_text(f"{time.monotonic()?}")])
  let socket = fp"/tmp/vm-test-{seed.sha256().hex()[0..16]}.sock"
  let record = fp"{dir}/record"
  let handle = spawn process.command_argv(
    ctx.xsh_bin,
    [
      ctx.xsh_bin.display(),
      fp"{ctx.file.parent}/fixtures/vm/fake_console.xsh".display(),
      "--",
      socket.display(),
      mode,
      record.display(),
    ],
    stdout: fp"{dir}/server.out",
    stderr: fp"{dir}/server.err",
  )?
  var waited = 0
  while ! record.exists()? {
    waited += 1
    assert waited < 5000, f"the fake console did not listen: {fp"{dir}/server.err".read_text()?}"
    time.sleep(2ms)
  }

  {handle, socket, record}
}

proc unserve(console: Console) [fs, process, error] {
  console.handle.cancel(signal: "TERM", kill_after: 5s)
  console.socket.remove()
}

proc run_in(console: Console, command: Str, limit_ms: Int) [net, process, env, time, error] -> Result[vm.Reply, Error] {
  vm.console_run(console.socket, command, time.monotonic()? + limit_ms * MILLISECOND)
}

test test_a_nonzero_guest_status_is_a_reply { |ctx|
  let console = serve(ctx, "shell")?
  defer unserve(console)
  let failed = run_in(console, "printf 'a\\nb\\n'; sh -c 'exit 3'", 10000)?
  assert failed == vm.Reply(status: 3, text: "a\nb\n"), f"{failed.status} {failed.text}"
  let truth = run_in(console, "true", 10000)?
  assert truth == vm.Reply(status: 0, text: ""), f"{truth.status} {truth.text}"
  let falsehood = run_in(console, "false", 10000)?
  assert falsehood.status == 1
}

test test_output_split_across_reads_still_parses { |ctx|
  let console = serve(ctx, "split")?
  defer unserve(console)
  for padding in ["", " ", "  ", "   ", "    ", "     "] {
    let reply = run_in(console, f"{padding}printf 'one\\ntwo\\n'; sh -c 'exit 12'", 10000)?
    assert reply == vm.Reply(status: 12, text: "one\ntwo\n"), f"{reply.status} {reply.text}"
  }
}

test test_kernel_messages_in_the_text_do_not_break_the_parse { |ctx|
  let console = serve(ctx, "noisy")?
  defer unserve(console)
  let reply = run_in(console, "printf 'one\\ntwo\\n'; sh -c 'exit 5'", 10000)?
  assert reply.status == 5, f"{reply.status}"
  assert "one\n" in reply.text and "two\n" in reply.text and "random: crng init done" in reply.text, reply.text
}

test test_the_echoed_command_is_not_the_reply { |ctx|
  let console = serve(ctx, "echo")?
  defer unserve(console)
  match run_in(console, "true", 500) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "console reply", phase
    Ok(reply) => fail f"the echo was taken for the reply: {reply.status} {reply.text}"
    else => fail "expected Deadline"
  }
}

test test_a_lost_reply_is_indeterminate_and_is_never_retried { |ctx|
  let console = serve(ctx, "lost")?
  defer unserve(console)
  match run_in(console, "touch /nonexistent/once", 10000) {
    Err(vm.VmError.Indeterminate {operation}) => assert operation == "touch /nonexistent/once", operation
    else => fail "expected Indeterminate"
  }

  time.sleep(300ms)
  assert console.record.read_lines()?.len() == 1, "the command was sent again"
}

test test_the_deadline_covers_the_whole_call { |ctx|
  let console = serve(ctx, "trickle")?
  defer unserve(console)
  let began = time.monotonic()?
  match run_in(console, "true", 400) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "console reply", phase
    else => fail "expected Deadline"
  }

  let waited = (time.monotonic()? - began) / MILLISECOND
  assert waited >= 400 and waited < 5000, f"returned after {waited} ms"

  let before = console.record.read_lines()?.len()
  match vm.console_run(console.socket, "true", time.monotonic()? - SECOND) {
    Err(vm.VmError.Deadline {phase}) => assert phase == "console connect", phase
    else => fail "expected Deadline before connecting"
  }

  assert console.record.read_lines()?.len() == before, "an expired call still connected"
}

test test_every_call_has_its_own_nonce { |ctx|
  let console = serve(ctx, "shell")?
  defer unserve(console)
  let _ = run_in(console, "true", 10000)?
  let _ = run_in(console, "true", 10000)?
  let lines = console.record.read_lines()?
  assert lines.len() == 2
  let first = lines[0].split("-")[1]
  let second = lines[1].split("-")[1]
  assert first != second and first.byte_len() == 16, f"{first} {second}"
  assert lines[0] == f"echo vm-{first}-begin; true; echo vm-{first}-$?-end", lines[0]
}

test test_an_unreachable_console_is_not_indeterminate { |ctx|
  let missing = fp"/tmp/vm-test-missing-{test.temp_dir(ctx, name: "none")?.components().len()}.sock"
  match vm.console_run(missing, "true", time.monotonic()? + 2 * SECOND) {
    Err(vm.VmError.Indeterminate {operation: _}) => fail "nothing was sent"
    Err(_) => {}
    Ok(_) => fail "no console answered"
  }
}

test test_console_send_stays_connected_until_the_console_has_taken_the_text { |ctx|
  let console = serve(ctx, "hup")?
  defer unserve(console)
  vm.console_send(console.socket, "root\n")?
  var waited = 0
  while console.record.read_lines()?.len() == 0 {
    waited += 1
    assert waited < 5000, "the text never arrived"
    time.sleep(2ms)
  }

  assert console.record.read_lines()? == ["root"]
}

test test_logs_with_bytes_that_are_not_utf8_still_show_markers { |ctx|
  let dir = test.temp_dir(ctx, name: "bytes")?
  let console_log = fp"{dir}/console.log"
  let qemu_log = fp"{dir}/qemu.log"
  console_log.write(bytes.concat([b"half a character ", bytes.from_ints([226, 150])?, b" READY\n"]))
  qemu_log.write("")
  assert "READY" in vm.qemu_log_text(console_log, qemu_log)?
}

test test_a_marker_split_between_two_writes_is_seen { |ctx|
  let dir = test.temp_dir(ctx, name: "split")?
  let guest = vm.start(fake_qemu(ctx), [fake_qemu(ctx).display(), "hold"], fp"{dir}/console.log", fp"{dir}/qemu.log")?
  defer vm.stop(guest)
  let writer = spawn process.command_argv(
    p"/bin/sh",
    ["sh", "-c", "printf 'noise REA' >> \"$1\"; sleep 0.3; printf 'DY tail' >> \"$1\"", "sh", guest.console_log.display()],
  )?
  let _ = ready_within(guest, "READY", ["FAILED"], 10000)?
  let _ = wait writer?
}

test test_markers_are_found_past_the_first_read_of_a_long_log { |ctx|
  for expected in ["READY", "FAILED"] {
    let dir = test.temp_dir(ctx, name: f"long-{expected}")?
    let guest = vm.start(fake_qemu(ctx), [fake_qemu(ctx).display(), "hold"], fp"{dir}/console.log", fp"{dir}/qemu.log")?
    defer vm.stop(guest)
    guest.console_log.write(
      bytes.concat([bytes.zero(1048576 - 2)?, bytes.from_text(f"{expected} "), bytes.zero(3000000)?]),
    )
    match ready_within(guest, "READY", ["FAILED"], 10000) {
      Ok(_) => assert expected == "READY"
      Err(vm.VmError.GuestFailed {marker}) => assert marker == expected, marker
      Err(problem) => fail problem.message
    }
  }
}

test test_overlay_backs_a_new_image_with_a_base_it_never_replaces { |ctx|
  let dir = test.temp_dir(ctx, name: "vm-overlay")?
  let bin_dir = fp"{dir}/bin"
  bin_dir.mkdir()
  let argv = fp"{dir}/argv"
  fp"{bin_dir}/qemu-img".write(r"""#!/bin/sh
printf '%s\n' "$@" > "$X_TEST_ARGV"
printf 'no space left\n' >&2
exit "$X_TEST_STATUS"
""", mode: 0o755)
  let base = fp"{dir}/base.qcow2"
  let dest = fp"{dir}/overlay.qcow2"
  base.write("base")
  let path = f"{bin_dir}:{e"PATH"?}"
  env ({PATH: path, X_TEST_ARGV: argv.display(), X_TEST_STATUS: "0"}) {
    vm.overlay(base, dest)?
    assert argv.read_lines()? == ["create", "-f", "qcow2", "-b", base.display(), "-F", "qcow2", dest.display()]
    argv.remove()
    for item in [
      {base: dir, dest, reason: "not a file"},
      {base, dest: fp"{bin_dir}/../base.qcow2", reason: "is its base"},
    ] {
      match vm.overlay(item.base, item.dest) {
        Ok(_) => fail f"the overlay was accepted; expected: {item.reason}"
        Err(failure) => assert item.reason in failure.message, failure.message
      }
      assert !argv.exists()?, "qemu-img ran for a refused overlay"
    }
  }?
  env ({PATH: path, X_TEST_ARGV: argv.display(), X_TEST_STATUS: "1"}) {
    match vm.overlay(base, dest) {
      Ok(_) => fail "a failed qemu-img was accepted"
      Err(failure) => assert "no space left" in failure.message, failure.message
    }
  }?
  assert base.read_text()? == "base"
}

test test_firmware_names_the_images_qemu_ships_for_each_architecture { |ctx|
  let root = test.temp_dir(ctx, name: "firmware")?
  fp"{root}/share/qemu".mkdir()
  for image in ["edk2-x86_64-code.fd", "edk2-i386-vars.fd", "edk2-aarch64-code.fd", "edk2-arm-vars.fd"] {
    fp"{root}/share/qemu/{image}".write("")
  }

  for expected in [
    {arch: "x86_64", code: "edk2-x86_64-code.fd", vars: "edk2-i386-vars.fd"},
    {arch: "aarch64", code: "edk2-aarch64-code.fd", vars: "edk2-arm-vars.fd"},
  ] {
    let config = vm.QemuConfig(qemu: fp"{root}/bin/qemu", target: vm.qemu_target("Linux", expected.arch)?)
    let found = vm.firmware(config)?
    assert found.code.name == expected.code and found.vars.name == expected.vars, f"{found.code.name} {found.vars.name}"
  }

  fp"{root}/share/qemu/edk2-arm-vars.fd".remove()
  match vm.firmware(vm.QemuConfig(qemu: fp"{root}/bin/qemu", target: vm.qemu_target("Linux", "aarch64")?)) {
    Err(vm.VmError.HostUnsupported {what}) => assert "edk2-arm-vars.fd" in what, what
    else => fail "expected HostUnsupported for missing firmware"
  }
}

type QmpServer = {handle: ProcessHandle, socket: Path, record: Path}

proc serve_qmp(ctx: TestContext, mode: Str) [fs, process, env, time, error] -> Result[QmpServer, Error] {
  let dir = test.temp_dir(ctx, name: f"qmp-{mode}")?
  let seed = bytes.concat([random.bytes(8)?, bytes.from_text(f"{time.monotonic()?}")])
  let socket = fp"/tmp/vm-test-qmp-{seed.sha256().hex()[0..16]}.sock"
  let record = fp"{dir}/record"
  let handle = spawn process.command_argv(
    ctx.xsh_bin,
    [
      ctx.xsh_bin.display(),
      fp"{ctx.file.parent}/fixtures/vm/fake_qmp.xsh".display(),
      "--",
      socket.display(),
      mode,
      record.display(),
    ],
    stdout: fp"{dir}/server.out",
    stderr: fp"{dir}/server.err",
  )?
  var waited = 0
  while ! record.exists()? {
    waited += 1
    assert waited < 5000, f"the fake QMP did not listen: {fp"{dir}/server.err".read_text()?}"
    time.sleep(2ms)
  }

  {handle, socket, record}
}

proc unserve_qmp(server: QmpServer) [fs, process, error] {
  server.handle.cancel(signal: "TERM", kill_after: 5s)
  server.socket.remove()
}

test test_qmp_query_returns_the_parsed_reply { |ctx|
  let server = serve_qmp(ctx, "ok")?
  defer unserve_qmp(server)
  let reply = vm.qmp_query(server.socket, "query-blockstats", {}, 5000)?
  assert json.get(reply, ["device"], "") == "disk0", json.encode(reply)?
  assert json.get(reply, ["stats", "rd_bytes"], 0) == 4096, json.encode(reply)?
  let lines = server.record.read_lines()?
  assert lines.len() == 2, f"{lines.len()}"
  let caps = json.decode(lines[0])?
  let query = json.decode(lines[1])?
  assert json.get(caps, ["execute"], "") == "qmp_capabilities" and json.get(caps, ["id"], 0) == 1, lines[0]
  assert json.get(query, ["execute"], "") == "query-blockstats" and json.get(query, ["id"], 0) == 2, lines[1]
}

test test_qmp_query_reports_qmp_error_class_and_message { |ctx|
  let server = serve_qmp(ctx, "error")?
  defer unserve_qmp(server)
  match vm.qmp_query(server.socket, "query-blockstats", {}, 5000) {
    Err(vm.QmpError.Rejected {class, message}) => {
      assert class == "GenericError", class
      assert message == "no such block device: missing", message
    }
    Ok(reply) => fail f"unexpected reply: {json.encode(reply)?}"
    Err(problem) => fail f"unexpected error: {problem.message}"
  }
}

test test_qmp_query_skips_interleaved_async_events { |ctx|
  let server = serve_qmp(ctx, "events")?
  defer unserve_qmp(server)
  let reply = vm.qmp_query(server.socket, "query-status", {}, 5000)?
  assert json.get(reply, ["events_skipped"], false) == true, json.encode(reply)?
  assert json.get(reply, ["value"], 0) == 7, json.encode(reply)?
}

test test_qmp_query_deadline_covers_the_whole_call { |ctx|
  let server = serve_qmp(ctx, "stall")?
  defer unserve_qmp(server)
  let began = time.monotonic()?
  match vm.qmp_query(server.socket, "query-blockstats", {}, 300) {
    Err(vm.QmpError.Protocol {message}) => {
      assert message == "QMP deadline expired" or message == "QMP socket unavailable or timed out", message
    }
    Ok(reply) => fail f"unexpected reply: {json.encode(reply)?}"
    Err(problem) => fail f"unexpected error: {problem.message}"
  }

  let waited = (time.monotonic()? - began) / MILLISECOND
  assert waited >= 300 and waited < 5000, f"returned after {waited} ms"
}

test test_qmp_rejects_nonpositive_timeouts_before_connecting { |ctx|
  let missing = fp"{test.temp_dir(ctx, name: "qmp-timeout")?}/missing.sock"
  match vm.qmp_query(missing, "query-status", {}, 0) {
    Err(vm.QmpError.Protocol {message}) => assert message == "QMP timeout must be positive", message
    else => fail "qmp_query accepted a zero timeout"
  }
  match vm.qmp_run(missing, [], 0) {
    Err(vm.QmpError.Protocol {message}) => assert message == "QMP timeout must be positive", message
    else => fail "qmp_run accepted a zero timeout"
  }
  match vm.qmp_run_until(missing, [], time.monotonic()? - SECOND) {
    Err(vm.QmpError.Protocol {message}) => assert message == "QMP deadline expired", message
    else => fail "qmp_run_until accepted an expired deadline"
  }
}

test test_qmp_run_refuses_a_delay_past_its_deadline { |ctx|
  let server = serve_qmp(ctx, "ok")?
  defer unserve_qmp(server)
  match vm.qmp_run(server.socket, [.QmpDelay(-1)], 5000) {
    Err(vm.QmpError.Protocol {message}) => assert message == "QMP delay exceeds deadline", message
    else => fail "a negative delay was accepted"
  }
}

test test_qmp_run_marks_a_lost_mutation_indeterminate { |ctx|
  let server = serve_qmp(ctx, "stall")?
  defer unserve_qmp(server)
  let steps: List[vm.QmpStep] = [.QmpExecute("stop", "{}", .QmpMutation)]
  match vm.qmp_run(server.socket, steps, 300) {
    Err(vm.QmpError.Indeterminate {operation}) => assert operation == "stop", operation
    Err(problem) => fail f"unexpected error: {problem.message}"
    Ok(_) => fail "a lost mutation reply was reported as successful"
  }
}

test test_qmp_reports_closed_oversized_and_mismatched_frames { |ctx|
  for item in [
    {mode: "close", message: "QMP socket closed"},
    {mode: "huge", message: "QMP frame exceeds 1 MiB"},
    {mode: "flood", message: "QMP frame exceeds 1 MiB"},
    {mode: "wrong-id", message: "unexpected QMP response id"},
  ] {
    let server = serve_qmp(ctx, item.mode)?
    defer unserve_qmp(server)
    match vm.qmp_query(server.socket, "query-status", {}, 3000) {
      Err(vm.QmpError.Protocol {message}) => assert message == item.message, f"{item.mode}: {message}"
      Ok(reply) => fail f"{item.mode} returned {json.encode(reply)?}"
      Err(problem) => fail f"{item.mode}: {problem.message}"
    }
  }
}

test test_console_reply_limit_is_enforced { |ctx|
  let console = serve(ctx, "huge")?
  defer unserve(console)
  match run_in(console, "true", 3000) {
    Err(vm.VmError.Indeterminate {operation}) => assert operation == "true", operation
    Err(problem) => fail f"unexpected error: {problem.message}"
    Ok(reply) => fail f"an oversized reply was accepted: {reply.status}"
  }
}

test test_console_send_reports_a_lost_connection_as_indeterminate { |ctx|
  let console = serve(ctx, "drop")?
  defer unserve(console)
  let payload = "x".repeat(1000000)?
  match vm.console_send(console.socket, payload) {
    Err(vm.VmError.Indeterminate {operation}) => assert operation == "console_send", operation
    Err(problem) => fail f"unexpected error: {problem.message}"
    Ok(_) => fail "a dropped console send succeeded"
  }
}
