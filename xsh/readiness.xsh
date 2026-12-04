##! Readiness for the single-command pilot.

type Profile = {checks: List[Str]}
type Job = {command: List[Str], needs: List[Str], timeout: Int}
type Project = {jobs: Int, env: Map[Str]}
type Config = {project: Project, profiles: Map[Profile], checks: Map[Job]}
type Target = {cwd: Str, tool_target: Str}
type Row = {name: Str, state: Str, root: List[Str], prerequisites: List[Str], hint: Str, level: Str, evidence: Str, duration_seconds: Float, native: Str?}
type Report = {profile: Str, operation: Str, observed_at: Str, target: Target, ready: Bool, results: List[Row]}

error PilotError = Unsupported

## Run one configured command and return its readiness report.
export proc check(profile: Str, cwd: Path) -> Result[Report, Error] {
  let input = toml.read(fp"{cwd}/buildlib.toml")?
  let raw = input.require(Map[Any])?
  let config = input.require(Config)?
  let project = raw.get("project")?.require(Map[Any])?
  let selected = config.profiles.get(profile)?.checks
  if raw.len() != 3 or project.len() != 2 or config.checks.len() != 1 or selected.len() != 1 {
    return Err(PilotError.Unsupported("pilot supports one ordinary command check"))
  }
  let name = selected[0]
  let check = config.checks.get(name)?
  let jobs = raw.get("checks")?.require(Map[Map[Any]])?
  if check.command.len() == 0 or check.needs.len() != 0 or jobs.get(name)?.len() != 3 or check.timeout < 1 or check.timeout > 3600 or config.project.jobs < 1 or config.project.jobs > 64 {
    return Err(PilotError.Unsupported("pilot supports one ordinary command check"))
  }
  let host = system.uname()?
  let tool_target = match host.sysname {
    "Linux" => match host.machine {
      "x86_64" => "x86_64-unknown-linux-musl"
      "aarch64" => "aarch64-unknown-linux-musl"
      else => ""
    }
    "Darwin" => if host.machine == "arm64" { "aarch64-apple-darwin" } else { "" }
    else => ""
  }
  if tool_target == "" {
    return Err(PilotError.Unsupported("unsupported target"))
  }
  let started = time.monotonic()?
  let evidence = env (config.project.env) {
    let command = process.command_argv(check.command[0], check.command, cwd: cwd, stdin: p"/dev/null", stdout: p"/dev/null", stderr: p"/dev/null", timeout: time.seconds(check.timeout))
    match process.run(command) {
      Ok(status) => if status.exited_with(0) { "passed" } else { "failed" }
      Err(is Timeout) => "timed out"
      Err(_) => "unavailable"
    }
  }?
  let ready = evidence == "passed"
  let elapsed = (time.monotonic()? - started + 500000) / 1000000
  let row = Row(name: name, state: if ready { "passed" } else { "failed" }, root: if ready { [] } else { [name] }, prerequisites: [], hint: "", level: "local", evidence: evidence, duration_seconds: elapsed.float() / 1000.0, native: null)
  Ok(Report(profile: profile, operation: "check", observed_at: time.format(time.now(), "%Y-%m-%dT%H:%M:%S+00:00", utc: true)?, target: Target(cwd: cwd.display(), tool_target: tool_target), ready: ready, results: [row]))
}
