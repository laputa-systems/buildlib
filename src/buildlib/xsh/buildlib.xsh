use readiness
use lifecycle

if args.len() != 3 or args[0] != "check" or args[2] != "--json" {
  if args.len() > 0 and args[0] == "exec" {
    eprint "buildlib: exec --require is outside the XSH readiness subset"
    exit 2
  }
  eprint "usage: buildlib.xsh check PROFILE --json"
  exit 2
}
unix.signal_setup(["INT", "TERM"])?
let cwd = fs.cwd()?.resolve()?
let result = readiness.check(args[1], cwd, capture_interrupts: true)
let signals = unix.take_signals()?
if signals.len() > 0 {
  eprint "buildlib: interrupted; stopping checks"
  lifecycle.finish_interrupt(signals)
}
match result {
  Ok(report) => {
    print (json.encode(report)?)
    exit 1 unless report.ready
  }
  Err(failure) => {
    print (json.encode(readiness.error_report(args[1], cwd, failure)?)?)
    exit 1
  }
}
