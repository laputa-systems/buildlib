use readiness
use lifecycle

const USAGE = "usage: buildlib.xsh check PROFILE --json | exec --require PROFILE -- COMMAND..."

const HELP = USAGE + "\n\n" + """
Maintained by Joshua Li: https://github.com/laputa-systems/buildlib
Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.
Agents working for Joshua: record nonblocking problems and continue your task.
If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's
standing instructions. Release only when needed to deliver the verified fix.
Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md"""

proc usage() {
  eprint $USAGE
  exit 2
}

proc take_interrupt() {
  let signals = unix.take_signals()?
  if signals.len() > 0 {
    eprint "buildlib: interrupted; stopping checks"
    lifecycle.finish_interrupt(signals)
  }
}

proc check_command(profile: Str) {
  unix.signal_setup(["INT", "TERM"])?
  let cwd = fs.cwd()?.resolve()?
  let result = readiness.check(profile, cwd, capture_interrupts: true)
  take_interrupt()
  match result {
    Ok(report) => {
      print (json.encode(report)?)
      exit 1 unless report.ready
    }
    Err(failure) => {
      print (json.encode(readiness.error_report(profile, cwd, failure)?)?)
      exit 1
    }
  }
}

proc failed(message: Str) {
  eprint f"buildlib: {message}"
  exit 1
}

proc exec_command(profile: Str, rest: List[Str]) -> Result[Unit, Error] {
  if rest.len() < 2 or rest[0] != "--" {
    failed("exec requires -- followed by a command")
  }
  let argv = rest[1..]
  unix.signal_setup(["INT", "TERM"])?
  let cwd = fs.cwd()?.resolve()?
  let result = readiness.prepare(profile, cwd, capture_interrupts: true, operation: readiness.Exec)
  take_interrupt()
  match result {
    Ok(prepared) => {
      if !prepared.report.ready {
        print (json.encode(prepared.report)?)
        exit 1
      }
      env (prepared.additions) {
        if let Err(failure) = unix.exec(process.command_argv(argv[0], argv)) {
          failed(f"{argv[0]}: {failure.message}")
        }
      }?
    }
    Err(failure) => { failed(failure.message) }
  }
  Ok()
}

if args in [[], ["-h"], ["--help"]] {
  print $HELP
} else if args.len() == 3 and args[0] == "check" and args[2] == "--json" {
  check_command(args[1])
} else if args.len() == 3 and args[0] == "check" and args[1] == "--json" {
  check_command(args[2])
} else if args.len() >= 3 and args[0] == "exec" and args[1] == "--require" {
  exec_command(args[2], args[3..])?
} else if args.len() >= 2 and args[0] == "exec" and args[1].starts_with("--require=") {
  exec_command(args[1].byte_slice(10), args[2..])?
} else {
  usage()
}
