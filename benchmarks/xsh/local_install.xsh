use tool_install

error LocalError = UnexpectedUrl | GateTimeout

var start = 0
var fixtures: Map[Path] = {}
while start + 1 < args.len() and args[start] != "tools" {
  fixtures[args[start]] = Path(args[start + 1])
  start += 2
}
if start == args.len() or args[start] != "tools" {
  eprint "usage: local_install.xsh [RELEASE_URL ARCHIVE]... tools install ..."
  exit 2
}
let gate = env.get_or("BUILDLIB_TEST_ENGINE_GATE", "")?

proc wait_for_release(dest: Path) -> Result[Unit, Error] {
  fp"{gate}/{dest.parent().name()}".touch()?
  for attempt in range(0, 1000) {
    return Ok() when fp"{gate}/release".exists()?
    time.sleep(10ms)?
  }
  Err(LocalError.GateTimeout("timed out waiting for the engine fixture"))
}

proc fixture_body(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  if url not in fixtures {
    return Err(LocalError.UnexpectedUrl("unknown fixture URL"))
  }
  if gate != "" and dest.name().starts_with("kache-engine-") {
    wait_for_release(dest)?
  }
  let _ = fs.copy_file(fixtures.get(url)?, dest)?
  Ok()
}

match tool_install.install_command(args[start..], fixture_body) {
  Ok(_) => {}
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
