use check_graph

test test_validation_sees_unselected_missing_prerequisites_and_cycles {
  let declarations = ["good", "a", "b"]
  let missing: Map[List[Str]] = {good: [], a: ["missing"], b: []}
  let cycle: Map[List[Str]] = {good: [], a: ["b"], b: ["a"]}
  assert check_graph.prepare(declarations, missing, ["good"]) is Err(_)
  assert check_graph.prepare(declarations, cycle, ["good"]) is Err(_)
  assert check_graph.prepare(["good"], {good: []}, ["unknown"]) is Err(_)
  assert check_graph.prepare(["good"], {good: []}, []) is Err(_)
}

test test_selection_preserves_first_discovery_and_topological_waves {
  let declared = ["end", "later", "beta", "alpha", "start"]
  let needs: Map[List[Str]] = {end: ["beta", "alpha"], later: [], beta: ["start"], alpha: ["start"], start: []}
  let expected: Map[Int] = {start: 2, beta: 1, alpha: 1, end: 0}
  let graph = check_graph.prepare(declared, needs, ["end"])?
  assert graph.order == ["start", "beta", "alpha", "end"]
  assert graph.priority == expected
  let subset = check_graph.prepare(["lost", "late", "first"], {lost: ["first"], late: [], first: []}, ["first", "late"])?
  assert subset.order == ["late", "first"]
}
