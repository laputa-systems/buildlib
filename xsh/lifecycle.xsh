##! Process lifetime compatibility for buildlib readiness.

## Re-raise a captured interrupt as an OS signal rather than an XSH exit code.
export proc finish_interrupt(signals: List[Str]) [process, error] {
  let signal = signals[signals.len() - 1]
  process.set_signal_action(signal, "default")?
  process.kill(process.current_pid()?, signal: signal)?
}

proc interrupted(child: ProcessHandle, signals: List[Str]) [process, error] {
  eprint "buildlib: interrupted; stopping checks"
  unix.kill_process_group(child.pid, "KILL")?
  let _ = wait child?
  let later = unix.take_signals()?
  finish_interrupt(signals + later)
}

## Wait for a check leader and stop its remaining group even on successful exit.
export proc run_check(argv: List[Str], cwd: Path, seconds: Int, capture_interrupts: Bool) -> Result[Str, Error] {
  let command = process.command_argv(argv[0], argv, cwd: cwd, stdin: p"/dev/null", stdout: p"/dev/null", stderr: p"/dev/null", new_session: true)
  let child = match spawn command {
    Ok(handle) => handle
    Err(_) => { return Ok("unavailable") }
  }
  let deadline = time.monotonic()? + seconds * 1000000000
  while true {
    if capture_interrupts {
      let signals = unix.take_signals()?
      if signals.len() > 0 {
        interrupted(child, signals)
      }
    }
    let remaining = deadline - time.monotonic()?
    if remaining <= 0 {
      unix.kill_process_group(child.pid, "KILL")?
      let _ = wait child?
      return Ok("timed out")
    }
    let millis = (remaining + 999999) / 1000000
    if let finished = process.wait_timeout([child], time.millis(if millis < 10 { millis } else { 10 }))? {
      unix.kill_process_group(finished.pid, "KILL")?
      return Ok(if finished.status.exited_with(0) { "passed" } else { "failed" })
    }
  }
  Ok("unavailable")
}
