##! Run ordinary command checks in a validated project graph.

use check_config
use lifecycle
use tool_cache

type Target = {cwd: Str, tool_target: Str?}
type Row = {name: Str, state: Str, root: List[Str], prerequisites: List[Str], hint: Str, level: Str, evidence: Str, duration_seconds: Float, native: Str?}
type Report = {profile: Str, operation: Str, observed_at: Str, target: Target, ready: Bool, results: List[Row]}
type ReportError = {cause: Str, hint: Str}
type ErrorReport = {profile: Str, operation: Str, observed_at: Str, target: Target, ready: Bool, results: List[Row], error: ReportError}
type Active = {name: Str, handle: ProcessHandle, started: Int, deadline: Int}

error Readiness = Invalid

proc observed_at() -> Result[Str, Error] {
  time.format(time.now(), "%Y-%m-%dT%H:%M:%S+00:00", utc: true)
}

proc target(cwd: Path) -> Result[Target, Error] {
  let host = system.uname()?
  let triple = match host.sysname {
    "Linux" => match host.machine {
      "x86_64" => "x86_64-unknown-linux-musl"
      "aarch64" => "aarch64-unknown-linux-musl"
      else => null
    }
    "Darwin" => if host.machine == "arm64" { "aarch64-apple-darwin" } else { null }
    else => null
  }
  Ok(Target(cwd: cwd.display(), tool_target: triple))
}

## Return the public error report for an invalid request.
export proc error_report(profile: Str, cwd: Path, failure: Error) -> Result[ErrorReport, Error] {
  let host = target(cwd)?
  let detail = if host.tool_target == null {
    ReportError(cause: "unsupported target", hint: "Run on a supported target.")
  } else {
    match failure {
      tool_cache.CacheError.Unavailable {message} => ReportError(cause: "tool unavailable", hint: message)
      check_config.InvalidConfig.Unsupported {message} => ReportError(cause: "invalid configuration", hint: message)
      else => ReportError(cause: "invalid configuration", hint: "Check buildlib.toml, the profile, and the tool lock.")
    }
  }
  Ok(ErrorReport(profile: profile, operation: "check", observed_at: observed_at()?, target: host, ready: false, results: [], error: detail))
}

proc outcome(name: Str, job: check_config.Job, evidence: Str, started: Int) -> Result[Row, Error] {
  let passed = evidence == "passed"
  let elapsed = (time.monotonic()? - started + 500000) / 1000000
  Ok(Row(name: name, state: if passed { "passed" } else { "failed" }, root: if passed { [] } else { [name] },
    prerequisites: [], hint: job.hint, level: job.level, evidence: evidence, duration_seconds: elapsed.float() / 1000.0, native: null))
}

proc run_checks(config: check_config.Config, cwd: Path, capture_interrupts: Bool) -> Result[List[Row], Error] {
  let graph = config.graph
  var pending = graph.order.to_set()
  var active: List[Active] = []
  var finished: Map[Row] = {}
  while pending.len() > 0 or active.len() > 0 {
    if capture_interrupts {
      let signals = unix.take_signals()?
      if signals.len() > 0 {
        lifecycle.interrupt([item.handle for item in active], signals)
      }
    }
    var choices: List[Str] = []
    for name in pending {
      let parents = graph.needs.get(name)?
      if [parent for parent in parents if parent not in finished].len() == 0 {
        choices += [name]
      }
    }
    var busy: Set[Str] = set.empty()
    for item in active {
      for resource in config.checks.get(item.name)?.resources {
        busy = busy.add(resource)
      }
    }
    while choices.len() > 0 {
      var name = choices[0]
      for candidate in choices {
        if graph.priority.get(candidate)? > graph.priority.get(name)? {
          name = candidate
        }
      }
      choices = [candidate for candidate in choices if candidate != name]
      let job = config.checks.get(name)?
      var bad: List[Str] = []
      var roots: List[Str] = []
      for parent in graph.needs.get(name)? {
        let row = finished.get(parent)?
        if row.root.len() > 0 {
          bad += [parent]
          roots += row.root
        }
      }
      if bad.len() > 0 {
        let row = Row(name: name, state: "blocked", root: roots.to_set().to_list(), prerequisites: bad,
          hint: job.hint, level: job.level, evidence: "prerequisite failed", duration_seconds: 0.0, native: null)
        finished = finished.set(name, row)
        pending = pending.remove(name)
      } else if active.len() < config.jobs and [resource for resource in job.resources if resource in busy].len() == 0 {
        let started = time.monotonic()?
        match lifecycle.start_check(job.command, cwd) {
          Ok(handle) => {
            let deadline = time.monotonic()? + (job.timeout * 1000000000.0).ceil()?
            active += [Active(name: name, handle: handle, started: started, deadline: deadline)]
            for resource in job.resources {
              busy = busy.add(resource)
            }
          }
          Err(_) => {
            finished = finished.set(name, outcome(name, job, "unavailable", started)?)
          }
        }
        pending = pending.remove(name)
      }
    }
    if active.len() == 0 {
      continue
    }
    let now = time.monotonic()?
    var remaining = 10000000
    var alive: List[Active] = []
    for item in active {
      let duration = item.deadline - now
      if duration <= 0 {
        unix.kill_process_group(item.handle.pid, "KILL")?
        let _ = wait item.handle?
        finished = finished.set(item.name, outcome(item.name, config.checks.get(item.name)?, "timed out", item.started)?)
      } else {
        alive += [item]
        if duration < remaining {
          remaining = duration
        }
      }
    }
    active = alive
    if active.len() > 0 {
      if let ended = process.wait_timeout([item.handle for item in active], time.millis((remaining + 999999) / 1000000))? {
        let item = active[ended.index]
        unix.kill_process_group(ended.pid, "KILL")?
        let evidence = if ended.status.exited_with(0) { "passed" } else { "failed" }
        finished = finished.set(item.name, outcome(item.name, config.checks.get(item.name)?, evidence, item.started)?)
        active = [running for running in active if running.name != item.name]
      }
    }
  }
  var rows: List[Row] = []
  for name in graph.order {
    rows += [finished.get(name)?]
  }
  Ok(rows)
}

## Run selected command checks and return a dependency-ordered report.
export proc check(profile: Str, cwd: Path, capture_interrupts: Bool = false) -> Result[Report, Error] {
  let config = check_config.load(profile, cwd)?
  let host = target(cwd)?
  let triple = host.tool_target
  if triple == null {
    return Err(Readiness.Invalid("unsupported target"))
  }
  let rows = env (config.overrides) {
    if config.tools.len() == 0 {
      run_checks(config, cwd, capture_interrupts)?
    } else {
      let lock_path = Path(config.lock)
      let search = tool_cache.search_path(config.tools, if lock_path.starts_with(p"/") { lock_path } else { fp"{cwd}/{lock_path}" }, triple)?
      env ({PATH: search}) { run_checks(config, cwd, capture_interrupts)? }?
    }
  }?
  Ok(Report(profile: profile, operation: "check", observed_at: observed_at()?, target: host,
    ready: [row for row in rows if row.state != "passed"].len() == 0, results: rows))
}
