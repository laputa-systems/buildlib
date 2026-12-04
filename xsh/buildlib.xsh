use readiness
use lifecycle

if args.len() != 3 or args[0] != "check" or args[2] != "--json" {
  eprint "usage: buildlib.xsh check PROFILE --json"
  exit 2
}
unix.signal_setup(["INT", "TERM"])?
let result = readiness.check(args[1], fs.cwd()?, capture_interrupts: true)
let signals = unix.take_signals()?
if signals.len() > 0 {
  eprint "buildlib: interrupted; stopping checks"
  lifecycle.finish_interrupt(signals)
}
let report = result?
print (json.encode(report)?)
exit 1 unless report.ready
