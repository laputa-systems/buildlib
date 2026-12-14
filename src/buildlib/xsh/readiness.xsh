##! Run ordinary command checks in a validated project graph.

use check_config
use check_graph
use lifecycle
use tool_cache

type Target = {cwd: Str, tool_target: Str?}
type Row = {name: Str, state: Str, root: List[Str], prerequisites: List[Str], hint: Str, level: Str, evidence: Str, duration_seconds: Float, native: Any}
type Report = {profile: Str, operation: Str, observed_at: Str, target: Target, ready: Bool, results: List[Row]}
type ReportError = {cause: Str, hint: Str}
type ErrorReport = {profile: Str, operation: Str, observed_at: Str, target: Target, ready: Bool, results: List[Row], error: ReportError}
## What the checks were run for: a report, or the gate before a command.
export enum Operation { Check, Exec }

type Active = {name: Str, handle: ProcessHandle, started: Int, deadline: Int, capture: Path?}
type Native = {ready: Bool, report: Any}

## A readiness report and the environment its checks ran in, as additions to the current one.
export type Prepared = {report: Report, additions: Map[Str]}

# The most stdout a native reporter may produce.
const NATIVE_LIMIT = 65536

error Readiness = Invalid

proc observed_at() -> Result[Str, Error] {
  time.format(time.now() * 1000000, "%Y-%m-%dT%H:%M:%S+00:00", utc: true)
}

proc target(cwd: Path) -> Result[Target, Error] {
  Ok(Target(cwd: cwd.display(), tool_target: tool_cache.native_target()?))
}

## Return the public error report for an invalid request.
export proc error_report(profile: Str, cwd: Path, failure: Error) -> Result[ErrorReport, Error] {
  let host = target(cwd)?
  let detail = if host.tool_target == null {
    ReportError(cause: "unsupported target", hint: "Run on a supported target.")
  } else {
    match failure {
      tool_cache.CacheError.Unavailable {message} => ReportError(cause: "tool unavailable", hint: message)
      else => ReportError(cause: "invalid configuration", hint: "Check buildlib.toml, the profile, and the tool lock.")
    }
  }
  Ok(ErrorReport(profile: profile, operation: "check", observed_at: observed_at()?, target: host, ready: false, results: [], error: detail))
}

# Short, printable text is all a native reporter may publish.
proc public_text(value: Any) -> Bool {
  match value {
    text is Str => text.count_chars() <= 1024 and rx"^[^\x00-\x1f]*$".matches(text)
    else => false
  }
}

proc native_fields(value: Any, expected: List[Str]) -> Result[Map[Any], Error] {
  let fields = value.require(Map[Any])?
  if fields.len() != expected.len() or [key for key in expected if key not in fields].len() > 0 {
    return Err(Readiness.Invalid("unexpected native report fields"))
  }
  Ok(fields)
}

proc parsed_native(output: Bytes, level: Str, operation: Str) -> Result[Native, Error] {
  let data = native_fields(json.decode(output.utf8()?)?, ["checks", "evidence", "observed_at", "operation", "ready", "target"])?
  let malformed = Readiness.Invalid("malformed native report")
  let target = data.get("target")?.require(Map[Any])?
  return Err(malformed) when data.get("operation")?.require(Str)? != operation
  return Err(malformed) when target.len() == 0 or target.len() > 16
  for field in target {
    return Err(malformed) when !public_text(field.key) or !(field.value == null or public_text(field.value))
  }
  let checks = data.get("checks")?.require(List[Any])?
  return Err(malformed) when checks.len() == 0 or checks.len() > 64
  var names: Set[Str] = set.empty()
  var passing = true
  for item in checks {
    let entry = native_fields(item, ["hint", "name", "status", "target"])?
    for key in ["hint", "name", "target"] {
      return Err(malformed) when !public_text(entry.get(key)?)
    }
    let name = entry.get("name")?.require(Str)?
    let status = entry.get("status")?.require(Str)?
    return Err(malformed) when name == "" or name in names or status not in ["fail", "pass", "skipped"]
    names = names.add(name)
    passing = passing and status == "pass"
  }
  let evidence = data.get("evidence")?.require(Map[Any])?
  match data.get("observed_at")? {
    number is Int => {}
    number is Float => {}
    else => { return Err(malformed) }
  }
  let claimed = match data.get("ready")? {
    flag is Bool => flag
    else => false
  }
  let proven = level in evidence and (evidence.get(level)?.require(Str) ?? "") == "pass"
  Ok(Native(ready: claimed and passing and proven, report: {checks: checks, target: target}))
}

## Judge a native reporter's output: ready only when it claims so, every sub-check passed and
## the evidence at `level` is "pass". An unusable report is not ready and publishes nothing.
export proc native_result(output: Bytes, level: Str, operation: Str) -> Result[Native, Error] {
  match parsed_native(output, level, operation) {
    Ok(native) => Ok(native)
    Err(_) => {
      let nothing: Map[Any] = {}
      Ok(Native(ready: false, report: nothing))
    }
  }
}

proc outcome(name: Str, job: check_config.Job, evidence: Str, started: Int, passed: Bool = false,
             native: Any = null) -> Result[Row, Error] {
  let elapsed = (time.monotonic()? - started + 500000) / 1000000
  Ok(Row(name: name, state: if passed { "passed" } else { "failed" }, root: if passed { [] } else { [name] },
    prerequisites: [], hint: job.hint, level: job.level, evidence: evidence, duration_seconds: elapsed.float() / 1000.0, native:))
}

# The row for a check whose process exited.
proc finished_row(item: Active, job: check_config.Job, succeeded: Bool) -> Result[Row, Error] {
  guard let capture = item.capture else {
    return outcome(item.name, job, if succeeded { "passed" } else { "failed" }, item.started, passed: succeeded)
  }
  if fs.stat(capture)?.size > NATIVE_LIMIT {
    return outcome(item.name, job, "output exceeded limit", item.started)
  }
  let judged = native_result(capture.read_bytes()?, job.level, job.operation ?? "")?
  let passed = succeeded and judged.ready
  let evidence = if passed { f"{job.level} passed" } else { "native evidence not ready" }
  outcome(item.name, job, evidence, item.started, passed:, native: judged.report)
}

# Whether anything in the reporter's process group survives it, which may still be writing.
proc group_survives(leader: Int) -> Result[Bool, Error] {
  let deadline = time.monotonic()? + 100000000
  loop {
    let alive = process.list()? |> where .pgrp == leader and !.status.starts_with("Z") |> collect()
    return Ok(false) when alive.len() == 0
    return Ok(true) when time.monotonic()? > deadline
    time.sleep(5ms)?
  }
}

proc capture_in(directory: Str) -> Result[Path, Error] {
  let capture = fs.temp_sibling(fp"{directory}/buildlib-check")?
  bytes.resize(capture, 0, create: true, exclusive: true)?
  capture.chmod(0o600)?
  Ok(capture)
}

# A private, empty file for one native reporter's stdout. An unusable TMPDIR falls back to
# /tmp, as Python's temporary files do.
proc new_capture() -> Result[Path, Error] {
  match capture_in(env.get_or("TMPDIR", "/tmp")?) {
    Ok(capture) => Ok(capture)
    Err(_) => capture_in("/tmp")
  }
}

proc discard(items: List[Active]) -> Result[Unit, Error] {
  for item in items {
    if let capture = item.capture {
      capture.remove(missing_ok: true)?
    }
  }
  Ok()
}

# A failed run must not leave its checks running or their captures behind.
proc stop(items: List[Active]) -> Result[Unit, Error] {
  for item in items {
    # The group may already be gone; the remaining checks still have to be stopped.
    let _ = unix.kill_process_group(item.handle.pid, "KILL")
    let _ = wait item.handle
  }
  discard(items)
}

proc run_checks(config: check_config.Config, cwd: Path, capture_interrupts: Bool) -> Result[List[Row], Error] {
  let graph = config.graph
  var pending = graph.order.to_set()
  var active: List[Active] = []
  errdefer stop(active)
  var finished: Map[Row] = {}
  while pending.len() > 0 or active.len() > 0 {
    if capture_interrupts {
      let signals = unix.take_signals()?
      if signals.len() > 0 {
        let running = [item.handle for item in active]
        discard(active)?
        active = []
        lifecycle.interrupt(running, signals)
      }
    }
    let choices = check_graph.ready(graph, pending, finished.keys().to_set())?
    var busy: Set[Str] = set.empty()
    for item in active {
      for resource in config.checks.get(item.name)?.resources {
        busy = busy.add(resource)
      }
    }
    for name in choices {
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
      } else if active.len() < config.jobs and check_graph.available(job.resources, busy) {
        let started = time.monotonic()?
        let capture = if job.operation != null { new_capture()? } else { null }
        match lifecycle.start_check(job.command, cwd, output: capture ?? p"/dev/null") {
          Ok(handle) => {
            let deadline = time.monotonic()? + (job.timeout * 1000000000.0).ceil()?
            active += [Active(name:, handle:, started:, deadline:, capture:)]
            for resource in job.resources {
              busy = busy.add(resource)
            }
          }
          Err(_) => {
            finished = finished.set(name, outcome(name, job, "unavailable", started)?)
            if let unused = capture {
              unused.remove(missing_ok: true)?
            }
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
      var excess = false
      if let capture = item.capture {
        excess = fs.stat(capture)?.size > NATIVE_LIMIT
      }
      if excess or duration <= 0 {
        unix.kill_process_group(item.handle.pid, "KILL")?
        let _ = wait item.handle?
        let evidence = if excess { "output exceeded limit" } else { "timed out" }
        finished = finished.set(item.name, outcome(item.name, config.checks.get(item.name)?, evidence, item.started)?)
        discard([item])?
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
        let job = config.checks.get(item.name)?
        let lingering = item.capture != null and group_survives(ended.pid)?
        unix.kill_process_group(ended.pid, "KILL")?
        let row = if lingering {
          outcome(item.name, job, "output remained open", item.started)?
        } else {
          finished_row(item, job, ended.status.exited_with(0))?
        }
        finished = finished.set(item.name, row)
        discard([item])?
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

## Run selected checks and also return the environment they ran in, for a command to follow.
export proc prepare(profile: Str, cwd: Path, capture_interrupts: Bool = false,
                    operation: Operation = Check) -> Result[Prepared, Error] {
  let config = check_config.load(profile, cwd)?
  let host = target(cwd)?
  let triple = host.tool_target
  if triple == null {
    return Err(Readiness.Invalid("unsupported target"))
  }
  var additions = config.overrides
  if config.tools.len() > 0 {
    let lock_path = Path(config.lock)
    let source = if lock_path.starts_with(p"/") { lock_path } else { fp"{cwd}/{lock_path}" }
    let search = env (config.overrides) { tool_cache.search_path(config.tools, source, triple)? }?
    additions = additions.set("PATH", search)
  }
  let rows = env (additions) { run_checks(config, cwd, capture_interrupts)? }?
  let verb = match operation {
    Check => "check"
    Exec => "exec"
  }
  let report = Report(profile:, operation: verb, observed_at: observed_at()?, target: host,
    ready: [row for row in rows if row.state != "passed"].len() == 0, results: rows)
  Ok(Prepared(report:, additions:))
}

## Run selected checks and return a dependency-ordered report.
export proc check(profile: Str, cwd: Path, capture_interrupts: Bool = false) -> Result[Report, Error] {
  Ok(prepare(profile, cwd, capture_interrupts:)?.report)
}
