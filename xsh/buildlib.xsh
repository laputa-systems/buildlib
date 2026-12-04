use readiness

if args.len() != 3 or args[0] != "check" or args[2] != "--json" {
  eprint "usage: buildlib.xsh check PROFILE --json"
  exit 2
}
let report = readiness.check(args[1], fs.cwd()?)?
print (json.encode(report)?)
exit 1 unless report.ready
