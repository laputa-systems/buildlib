##! Dependency validation and deterministic order for readiness checks.

## A validated selected graph in Python graphlib report order.
export type Graph = {order: List[Str], needs: Map[List[Str]], priority: Map[Int]}

## Select the eligible tasks in descending height and ascending name order.
export proc ready(graph: Graph, pending: Set[Str], done: Set[Str]) -> Result[List[Str], Error] {
  var choices: List[Str] = []
  for name in pending {
    if [parent for parent in graph.needs.get(name)? if parent not in done].len() == 0 {
      choices += [name]
    }
  }
  choices |> sort-by { |name| {height: -graph.priority.get(name)?, name: name} } |> collect()
}

## Check if a task can acquire all of its exclusive resources.
export pure available(resources: List[Str], busy: Set[Str]) -> Bool {
  [resource for resource in resources if resource in busy].len() == 0
}

## A probe can be current, missing, or in conflict.
export type Probe = {current: Bool, detail: Str, conflict: Bool}

## Inspect or verify a named task.
export type Observe = proc(name: Str) -> Result[Probe, Error]

## Apply a named task.
export type Apply = proc(name: Str) -> Result[Unit, Error]

## Describe the effects and resource constraints of one reconciliation task.
export type Task = {probe: Observe, apply: Apply, verify: Observe, resources: List[Str], reconcile: Bool}

## An ordered reconciliation result.
export type Outcome = {name: Str, state: Str, detail: Str}

error InvalidGraph = Invalid

# Every unordered task waits on another unordered one, so walking prerequisites must revisit one.
proc cycle_among(unordered: List[Str], needs: Map[List[Str]]) -> Result[List[Str], Error] {
  let waiting = unordered.to_set()
  var walk: List[Str] = []
  var current = unordered[0]
  while current not in walk {
    walk += [current]
    current = [parent for parent in needs.get(current)? if parent in waiting][0]
  }
  var cycle = [current]
  var index = walk.len()
  while index > 0 {
    index -= 1
    cycle += [walk[index]]
    if walk[index] == current {
      break
    }
  }
  Ok(cycle)
}

proc ordered(declared: List[Str], needs: Map[List[Str]]) -> Result[List[Str], Error] {
  var discovered: List[Str] = []
  var seen: Set[Str] = set.empty()
  var incoming: Map[Int] = {}
  var outgoing: Map[List[Str]] = {}
  for name in declared {
    if name not in seen {
      seen = seen.add(name)
      discovered += [name]
    }
    let parents = needs.get(name)?
    incoming = incoming.set(name, parents.len())
    for parent in parents {
      if parent not in seen {
        seen = seen.add(parent)
        discovered += [parent]
      }
      outgoing = outgoing.set(parent, (outgoing.get(parent) ?? []) + [name])
    }
  }
  var wave: List[Str] = []
  for name in discovered {
    if incoming.get(name)? == 0 {
      wave += [name]
    }
  }
  var order: List[Str] = []
  while wave.len() > 0 {
    var next: List[Str] = []
    for name in wave {
      for child in outgoing.get(name) ?? [] {
        let remaining = incoming.get(child)? - 1
        incoming = incoming.set(child, remaining)
        if remaining == 0 {
          next += [child]
        }
      }
    }
    order += wave
    wave = next
  }
  if order.len() != declared.len() {
    let cycle = cycle_among([name for name in declared if name not in order.to_set()], needs)?
    let listed = cycle.join(separator: "', '")
    return Err(InvalidGraph.Invalid(f"task dependency cycle: ['{listed}']"))
  }
  Ok(order)
}

## Validate the full declaration graph and select the requested predecessor closure.
export proc prepare(declared: List[Str], needs: Map[List[Str]], targets: List[Str]) -> Result[Graph, Error] {
  if declared.to_set().len() != declared.len() {
    return Err(InvalidGraph.Invalid("duplicate task name"))
  }
  if declared.to_set() != needs.keys().to_set() or targets.len() == 0 {
    return Err(InvalidGraph.Invalid("invalid declarations or empty selection"))
  }
  var missing: Set[Str] = set.empty()
  for name in declared {
    for parent in needs.get(name)? {
      if parent not in needs {
        missing = missing.add(parent)
      }
    }
  }
  if missing.len() > 0 {
    let listed = missing.to_list() |> sort |> collect()
    let names = listed.join(separator: ", ")
    return Err(InvalidGraph.Invalid(f"missing task prerequisites: {names}"))
  }
  let _ = ordered(declared, needs)?
  var selected: Set[Str] = set.empty()
  var pending = targets
  var cursor = 0
  while cursor < pending.len() {
    let name = pending[cursor]
    if name not in needs {
      return Err(InvalidGraph.Invalid(f"unknown task '{name}'"))
    }
    if name not in selected {
      selected = selected.add(name)
      pending += needs.get(name)?
    }
    cursor += 1
  }
  var names: List[Str] = []
  var dependencies: Map[List[Str]] = {}
  for name in declared {
    if name in selected {
      names += [name]
      dependencies = dependencies.set(name, needs.get(name)?)
    }
  }
  let order = ordered(names, dependencies)?
  var priority: Map[Int] = {}
  var index = order.len()
  while index > 0 {
    index -= 1
    let name = order[index]
    let height = priority.get(name) ?? 0
    priority = priority.set(name, height)
    for parent in dependencies.get(name)? {
      if (priority.get(parent) ?? 0) < height + 1 {
        priority = priority.set(parent, height + 1)
      }
    }
  }
  Ok(Graph(order: order, needs: dependencies, priority: priority))
}

## Inspect the selected graph without applying it.
export proc inspect(graph: Graph, tasks: Map[Task], jobs: Int) -> Result[List[Probe], Error] {
  if jobs < 1 {
    return Err(InvalidGraph.Invalid("jobs must be positive"))
  }
  graph.order |> par-map(jobs: jobs) { |name|
    let task = tasks.get(name)?
    task.probe(name)?
  } |> collect()
}

proc execute(name: Str, task: Task) -> Result[Outcome, Error] {
  let before = task.probe(name)?
  if before.conflict {
    return Ok(Outcome(name: name, state: "failed", detail: before.detail))
  }
  if before.current and !task.reconcile {
    return Ok(Outcome(name: name, state: "current", detail: before.detail))
  }
  task.apply(name)?
  let after = task.verify(name)?
  if after.conflict or !after.current {
    let detail = if after.detail != "" { after.detail } else { "postcondition not satisfied" }
    return Ok(Outcome(name: name, state: "failed", detail: detail))
  }
  Ok(Outcome(name: name, state: "applied", detail: after.detail))
}

## Scheduler state between completions.
export type Admission = {pending: Set[Str], done: Set[Str], failed: Set[Str], busy: Set[Str], finished: Map[Outcome], start: List[Str]}

proc admit(graph: Graph, tasks: Map[Task], state: Admission, running: Int, jobs: Int) -> Result[Admission, Error] {
  var pending = state.pending
  var done = state.done
  var failed = state.failed
  var busy = state.busy
  var finished = state.finished
  var start: List[Str] = []
  var blocked = true
  while blocked {
    blocked = false
    for name in ready(graph, pending, done)? {
      let task = tasks.get(name)?
      let bad = [parent for parent in graph.needs.get(name)? if parent in failed]
      if bad.len() > 0 {
        let detail = "failed prerequisites: " + bad.join(", ")
        finished = finished.set(name, Outcome(name: name, state: "blocked", detail: detail))
        pending = pending.remove(name)
        failed = failed.add(name)
        done = done.add(name)
        blocked = true
      } else if running + start.len() < jobs and available(task.resources, busy) {
        start += [name]
        pending = pending.remove(name)
        for resource in task.resources {
          busy = busy.add(resource)
        }
      }
    }
  }
  Ok(Admission(pending: pending, done: done, failed: failed, busy: busy, finished: finished, start: start))
}

## Ordered outcomes, and the error behind each task that failed by raising one.
export type Settlement = {outcomes: List[Outcome], causes: Map[Error]}

type Settled = {outcome: Outcome, cause: Error?}

## Run typed callbacks on a work list, starting each ready task as soon as a slot and its resources are free.
export proc reconcile(graph: Graph, tasks: Map[Task], jobs: Int) -> Result[List[Outcome], Error] {
  Ok(settle(graph, tasks, jobs)?.outcomes)
}

## Reconcile and keep each failure's error, for callers that decide by its type. Without KEEP_GOING, the first failure lets the running tasks finish and blocks every task that has not started.
export proc settle(graph: Graph, tasks: Map[Task], jobs: Int, keep_going: Bool = true) -> Result[Settlement, Error] {
  if jobs < 1 {
    return Err(InvalidGraph.Invalid("jobs must be positive"))
  }
  let finished: Map[Outcome] = {}
  let initial = Admission(pending: graph.order.to_set(), done: set.empty(), failed: set.empty(), busy: set.empty(), finished: finished, start: [])
  var state = admit(graph, tasks, initial, 0, jobs)?
  var running = state.start.len()
  let work = state.start.to_queue()
  var causes: Map[Error] = {}
  for settled in work |> par-map(jobs: jobs) { |name|
    match execute(name, tasks.get(name)?) {
      Ok(outcome) => Settled(outcome:, cause: null)
      Err(failure) => Settled(outcome: Outcome(name: name, state: "failed", detail: failure.message), cause: failure)
    }
  } {
    let item = settled.outcome
    if let failure = settled.cause {
      causes = causes.set(item.name, failure)
    }
    running -= 1
    var busy = state.busy
    for resource in tasks.get(item.name)?.resources {
      busy = busy.remove(resource)
    }
    let failed = if item.state == "failed" { state.failed.add(item.name) } else { state.failed }
    var pending = state.pending
    var finished = state.finished.set(item.name, item)
    if failed.len() > 0 and !keep_going {
      for name in pending {
        finished = finished.set(name, Outcome(name: name, state: "blocked", detail: "not started after a failure"))
      }
      pending = set.empty()
    }
    state = admit(graph, tasks, Admission(pending: pending, done: state.done.add(item.name), failed: failed,
                                          busy: busy, finished: finished, start: []), running, jobs)?
    running += state.start.len()
    for name in state.start {
      work.push(name)
    }
  }
  Ok(Settlement(outcomes: [state.finished.get(name)? for name in graph.order], causes:))
}
