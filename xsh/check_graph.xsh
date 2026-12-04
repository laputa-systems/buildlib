##! Dependency validation and deterministic order for readiness checks.

## A validated selected graph in Python graphlib report order.
export type Graph = {order: List[Str], needs: Map[List[Str]], priority: Map[Int]}

error InvalidGraph = Invalid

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
      if parent not in needs {
        return Err(InvalidGraph.Invalid(f"missing prerequisite {parent}"))
      }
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
    return Err(InvalidGraph.Invalid("check dependency cycle"))
  }
  Ok(order)
}

## Validate the full declaration graph and select the requested predecessor closure.
export proc prepare(declared: List[Str], needs: Map[List[Str]], targets: List[Str]) -> Result[Graph, Error] {
  if declared.to_set() != needs.keys().to_set() or declared.len() != needs.len() or targets.len() == 0 {
    return Err(InvalidGraph.Invalid("invalid declarations or empty selection"))
  }
  let _ = ordered(declared, needs)?
  var selected: Set[Str] = set.empty()
  var pending = targets
  var cursor = 0
  while cursor < pending.len() {
    let name = pending[cursor]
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
