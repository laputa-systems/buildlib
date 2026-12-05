use check_graph

type Spec = {name: Str, needs: List[Str], resources: List[Str], reconcile: Bool, action: Str}
type Journey = {tasks: List[Spec], targets: List[Str]}

if args.len() != 3 {
  eprint "usage: reconcile.xsh JOURNEY STATE JOBS"
  exit 2
}
let journey = json.read(Path(args[0]))?.require(Journey)?
let root = Path(args[1])
let jobs = args[2].parse_int()?
var specs: Map[Spec] = {}
var needs: Map[List[Str]] = {}
let valid_name = regex.compile("^[A-Za-z0-9_-]+$")?
for task in journey.tasks {
  if !valid_name.matches(task.name) {
    eprint "invalid task name"
    exit 2
  }
  specs = specs.set(task.name, task)
  needs = needs.set(task.name, task.needs)
}
let graph = check_graph.prepare([task.name for task in journey.tasks], needs, journey.targets)?

proc record(phase: Str, name: Str) -> Result[Unit, Error] {
  let marker = fp"{root}/counts/{phase}/{name}"
  let count = if marker.exists()? { marker.read_text()?.parse_int()? } else { 0 }
  marker.write(f"{count + 1}")
}

proc read_state(name: Str) -> Result[check_graph.Probe, Error] {
  let file = fp"{root}/tree/{name}/value"
  let present = file.exists()?
  let current = present and file.read_text()? == name
  Ok(check_graph.Probe(current: current, detail: if current { "matches" } else if present { "conflicting contents" } else { "missing" }, conflict: present and !current))
}

proc probe(name: Str) -> Result[check_graph.Probe, Error] {
  record("probe", name)?
  read_state(name)
}

proc verify(name: Str) -> Result[check_graph.Probe, Error] {
  record("verify", name)?
  read_state(name)
}

error CoordinationError = Deadline | Overlap

proc await_marker(marker: Path) -> Result[Unit, Error] {
  let deadline = time.monotonic()? + 2000000000
  while !marker.exists()? {
    if time.monotonic()? > deadline {
      return Err(CoordinationError.Deadline("independent apply did not overlap"))
    }
    time.sleep(2ms)?
  }
  Ok()
}

proc apply(name: Str) -> Result[Unit, Error] {
  record("apply", name)?
  let action = specs.get(name)?.action
  if action == "skip" {
    return Ok()
  }
  let ready = fp"{root}/a-ready"
  let peer = fp"{root}/b-ready"
  let released = fp"{root}/a-released"
  if action == "hold" {
    ready.write("")?
    await_marker(peer)?
    released.write("")?
  } else if action == "peer" {
    await_marker(ready)?
    peer.write("")?
  } else if action == "await-release" {
    await_marker(fp"{root}/released")?
  } else if action == "release" {
    fp"{root}/released".write("")?
  } else if action == "same-resource" and (!released.exists()? or !fp"{root}/counts/verify/a".exists()?) {
    return Err(CoordinationError.Overlap("shared resource overlapped"))
  }
  let directory = fp"{root}/tree/{name}"
  directory.mkdir(parents: true)?
  fp"{directory}/value".write(name)
}

var tasks: Map[check_graph.Task] = {}
for spec in journey.tasks {
  tasks = tasks.set(spec.name, check_graph.Task(
    probe: probe, apply: apply, verify: verify, resources: spec.resources, reconcile: spec.reconcile,
  ))
}
let inspected = check_graph.inspect(graph, tasks, jobs)?
let outcomes = check_graph.reconcile(graph, tasks, jobs)?
print (json.encode({order: graph.order, inspected: inspected, outcomes: outcomes})?)
