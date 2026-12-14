##! Load the command-readiness configuration.

use check_graph

## Execution settings for one command task.
export type Job = {command: List[Str], resources: List[Str], timeout: Float, hint: Str, level: Str, operation: Str?}
## Validated project settings and selected dependencies.
export type Config = {graph: check_graph.Graph, checks: Map[Job], jobs: Int, overrides: Map[Str], tools: List[Str], lock: Str}

## A configuration defect.
export error InvalidConfig = Invalid

proc closed(fields: Map[Any], allowed: List[Str]) -> Result[Unit, Error] {
  for key in fields.keys() {
    if key not in allowed {
      return Err(InvalidConfig.Invalid(f"unknown configuration key {key}"))
    }
  }
  Ok()
}

proc strings(values: List[Str], required: Bool = false) -> Result[List[Str], Error] {
  if required and values.len() == 0 {
    return Err(InvalidConfig.Invalid("empty selection or command"))
  }
  for value in values {
    if value == "" {
      return Err(InvalidConfig.Invalid("empty list entry"))
    }
  }
  Ok(values)
}

## Validate the configuration, including declarations outside the profile closure.
export proc load(profile: Str, cwd: Path) -> Result[Config, Error] {
  let source = fp"{cwd}/buildlib.toml".read_text()?
  let root = toml.decode(source)?.require(Map[Map[Any]])?
  if root.keys() != ["checks", "profiles", "project"] {
    return Err(InvalidConfig.Invalid("expected project, profiles and checks tables"))
  }
  let project = root.get("project")?
  closed(project, ["tools", "lock", "jobs", "env"])?
  let jobs = if "jobs" in project { project.get("jobs")?.require(Int)? } else { 4 }
  if jobs < 1 or jobs > 64 {
    return Err(InvalidConfig.Invalid("invalid jobs limit"))
  }
  let overrides: Map[Str] = if "env" in project { project.get("env")?.require(Map[Str])? } else { {} }
  let valid_name = regex.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")?
  for entry in overrides {
    if !valid_name.matches(entry.key) or entry.key == "PATH" or entry.value.find("\0") != null {
      return Err(InvalidConfig.Invalid("invalid environment override"))
    }
  }
  let tools = if "tools" in project { strings(project.get("tools")?.require(List[Str])?)? } else { [] }
  let profiles = root.get("profiles")?
  for entry in profiles {
    if entry.value.require(Map[Any])?.keys() != ["checks"] {
      return Err(InvalidConfig.Invalid("profile must contain only checks"))
    }
  }
  let selected = strings(profiles.get(profile)?.require(Map[Any])?.get("checks")?.require(List[Str])?, required: true)?
  let raw = root.get("checks")?
  let declared = toml.declared_keys(source, ["checks"])?
  var checks: Map[Job] = {}
  var needs: Map[List[Str]] = {}
  for name in declared {
    let fields = raw.get(name)?.require(Map[Any])?
    closed(fields, ["command", "needs", "resources", "timeout", "hint", "level", "kind", "native_operation"])?
    let kind = if "kind" in fields { fields.get("kind")?.require(Str)? } else { "command" }
    if kind not in ["command", "native"] {
      return Err(InvalidConfig.Invalid("invalid check kind"))
    }
    var operation: Str? = null
    if kind == "native" {
      let declared_operation = fields.get("native_operation")?.require(Str)?
      if declared_operation == "" {
        return Err(InvalidConfig.Invalid("native check needs native_operation"))
      }
      operation = declared_operation
    }
    let timeout = if "timeout" in fields {
      let value = fields.get("timeout")?
      match value.require(Int) { Ok(seconds) => seconds.float(), Err(_) => value.require(Float)? }
    } else { 30.0 }
    let hint = if "hint" in fields { fields.get("hint")?.require(Str)? } else { "" }
    let level = if "level" in fields { fields.get("level")?.require(Str)? } else { "local" }
    if level == "" or !(0.0 < timeout and timeout <= 3600.0) {
      return Err(InvalidConfig.Invalid("invalid check level or timeout"))
    }
    let argv = strings(fields.get("command")?.require(List[Str])?, required: true)?
    let parents = if "needs" in fields { strings(fields.get("needs")?.require(List[Str])?)? } else { [] }
    let resources = if "resources" in fields { strings(fields.get("resources")?.require(List[Str])?)? } else { [] }
    checks = checks.set(name, Job(command: argv, resources: resources, timeout: timeout, hint: hint, level: level, operation: operation))
    needs = needs.set(name, parents)
  }
  let graph = check_graph.prepare(declared, needs, selected)?
  let lock = if tools.len() > 0 and "lock" in project { project.get("lock")?.require(Str)? } else { "tools.lock.json" }
  if lock == "" {
    return Err(InvalidConfig.Invalid("invalid tool lock"))
  }
  Ok(Config(graph: graph, checks: checks, jobs: jobs, overrides: overrides, tools: tools, lock: lock))
}
