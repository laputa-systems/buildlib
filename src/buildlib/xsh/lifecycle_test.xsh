use lifecycle

test test_start_check_runs_quiet_with_captured_stdout { |ctx|
  let dir = test.temp_dir(ctx, name: "lifecycle")?
  let output = fp"{dir}/out"
  let marker = fp"{dir}/cwd"
  let handle = lifecycle.start_check(
    ["/bin/sh", "-c", f"printf out; printf err >&2; pwd > {marker}; exit 7"], dir, output: output)?
  let status = wait handle?
  assert status.exit_code()? == 7
  assert output.read_text()? == "out"
  assert marker.read_text()?.trim() == dir.display()
}

test test_start_check_defaults_to_discarding_output { |ctx|
  let dir = test.temp_dir(ctx, name: "lifecycle-null")?
  let handle = lifecycle.start_check(["/bin/sh", "-c", "printf hidden; exit 0"], dir)?
  let status = wait handle?
  assert status.exit_code()? == 0
}

test test_start_check_reports_a_missing_program { |ctx|
  let dir = test.temp_dir(ctx, name: "lifecycle-missing")?
  assert lifecycle.start_check(["/nonexistent-program-for-buildlib"], dir) is Err(_)
}

test test_finish_interrupt_ends_the_process_by_signal { |ctx|
  let outcome = test.run_xsh(ctx, source: "use lifecycle\nlifecycle.finish_interrupt([\"TERM\"])\n")?
  assert outcome.status == 143, f"{outcome.status} {outcome.stderr}"
  assert outcome.stdout == "" and outcome.stderr == ""
}

test test_interrupt_stops_checks_reaps_them_and_preserves_the_signal { |ctx|
  let dir = test.temp_dir(ctx, name: "lifecycle-interrupt")?
  let marker = fp"{dir}/pid"
  let source = f"""use lifecycle
unix.signal_setup(["INT", "TERM"])?
let handle = lifecycle.start_check(["/bin/sh", "-c", "echo $$ > {marker}; exec sleep 30"], p"{dir}")?
time.sleep(100ms)?
lifecycle.interrupt([handle], ["TERM"])
"""
  let outcome = test.run_xsh(ctx, source: source)?
  assert outcome.status == 143, f"{outcome.status} {outcome.stderr}"
  assert outcome.stderr == "buildlib: interrupted; stopping checks\n", outcome.stderr
  let pid = marker.read_text()?.trim().parse_int()?
  match process.kill(pid, signal: "0") {
    Err(failure) => assert failure.errno == 3, f"{failure.errno ?? -1}"
    Ok(_) => fail f"the interrupted check {pid} is still alive"
  }
}
