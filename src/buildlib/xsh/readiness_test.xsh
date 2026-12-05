use readiness

test test_buildlib_pilot_reads_and_executes_configuration { |ctx|
  let config_path = fp"{ctx.temp_root}/buildlib.toml"
  config_path.write("""
[project]
jobs = 1
[project.env]
BUILD_LIB_VALUE = "selected"
[profiles.example]
checks = ["actual"]
[checks.actual]
command = ["/bin/sh", "-c", 'test "$BUILD_LIB_VALUE" = selected']
needs = []
timeout = 3
""")
  let report = readiness.check("example", ctx.temp_root)?
  assert report.ready
  assert report.results[0].name == "actual"
  assert report.results[0].evidence == "passed"
}
