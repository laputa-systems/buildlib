##! Process lifetime compatibility for buildlib readiness.

## Re-raise a captured interrupt as an OS signal rather than an XSH exit code.
export proc finish_interrupt(signals: List[Str]) [process, error] {
  let signal = signals[signals.len() - 1]
  process.set_signal_action(signal, "default")?
  process.kill(process.current_pid()?, signal: signal)?
}

## Reap all running checks before preserving the interrupt status.
export proc interrupt(children: List[ProcessHandle], signals: List[Str]) [process, error] {
  eprint "buildlib: interrupted; stopping checks"
  for child in children {
    unix.kill_process_group(child.pid, "KILL")?
  }
  let _ = wait children?
  let later = unix.take_signals()?
  finish_interrupt(signals + later)
}

## Start a quiet command in an owned process group, sending its stdout to `output`.
export proc start_check(argv: List[Str], cwd: Path, output: Path = p"/dev/null") -> Result[ProcessHandle, Error] {
  let command = process.command_argv(argv[0], argv, cwd: cwd, stdin: p"/dev/null", stdout: output, stderr: p"/dev/null", new_session: true)
  Ok(spawn command?)
}
