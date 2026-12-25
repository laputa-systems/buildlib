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

error TaskError = Probe | Forbidden | Deadline

proc state(leaf: Str) -> Result[Path, Error] {
  Ok(fp"{env.get_or("GRAPH_STATE", "")?}/{leaf}")
}

proc answer(current: Bool, detail: Str = "", conflict: Bool = false) -> Result[check_graph.Probe, Error] {
  Ok(check_graph.Probe(current:, detail:, conflict:))
}

proc satisfied(name: Str) -> Result[check_graph.Probe, Error] { answer(true) }
proc installed(name: Str) -> Result[check_graph.Probe, Error] { answer(true, "already installed") }
proc occupied(name: Str) -> Result[check_graph.Probe, Error] { answer(true, "already occupied", true) }
proc conflicting(name: Str) -> Result[check_graph.Probe, Error] { answer(false, "conflict", true) }
proc absent(name: Str) -> Result[check_graph.Probe, Error] { answer(false) }
proc verified(name: Str) -> Result[check_graph.Probe, Error] { answer(true, "verified") }
proc still_missing(name: Str) -> Result[check_graph.Probe, Error] { answer(false, "still missing") }
proc broken(name: Str) -> Result[check_graph.Probe, Error] { Err(TaskError.Probe("bad probe")) }
proc forbidden(name: Str) -> Result[Unit, Error] { Err(TaskError.Forbidden(f"{name} must not be applied")) }

# Append to the apply log. Only tests that run one task at a time read its order.
proc logged(name: Str) -> Result[Unit, Error] {
  let log = state("applied")?
  let before = if log.exists()? { log.read_text()? } else { "" }
  log.write(f"{before}{name} ")
}

proc await_marker(marker: Path) -> Result[Unit, Error] {
  let deadline = time.monotonic()? + 5000000000
  while !marker.exists()? {
    if time.monotonic()? > deadline {
      return Err(TaskError.Deadline("an independent task never ran"))
    }
    time.sleep(2ms)?
  }
  Ok()
}

# `waiting` can finish only after `releasing` has run beside it.
proc waits_for_release(name: Str) -> Result[Unit, Error] {
  if name == "waiting" {
    await_marker(state("released")?)?
  } else {
    state("released")?.write("")?
  }
  Ok()
}

# `a` and `c` share a resource, and `a` and `b` must run at the same time.
proc contended(name: Str) -> Result[Unit, Error] {
  let held = state(if name == "b" { "held-other" } else { "held-shared" })?
  bytes.resize(held, 0, create: true, exclusive: true)?
  if name != "c" {
    state(f"arrived-{name}")?.write("")?
    await_marker(state(if name == "a" { "arrived-b" } else { "arrived-a" })?)?
  }
  held.remove()?
  Ok()
}

proc task(probe: check_graph.Observe, apply: check_graph.Apply = forbidden, verify: check_graph.Observe = satisfied,
          resources: List[Str] = [], reconcile: Bool = false) -> check_graph.Task {
  check_graph.Task(probe:, apply:, verify:, resources:, reconcile:)
}

proc run_all(needs: Map[List[Str]], tasks: Map[check_graph.Task], jobs: Int) -> Result[List[check_graph.Outcome], Error] {
  let graph = check_graph.prepare(needs.keys(), needs, needs.keys())?
  check_graph.reconcile(graph, tasks, jobs)
}

proc outcome(name: Str, result: Str, detail: Str = "") -> check_graph.Outcome {
  check_graph.Outcome(name:, state: result, detail:)
}

proc refusal(declared: List[Str], needs: Map[List[Str]], targets: List[Str]) -> Str {
  match check_graph.prepare(declared, needs, targets) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test test_graph_diagnostics_match_buildlib_dag {
  assert refusal(["same", "same"], {same: []}, ["same"]) == "duplicate task name"
  assert refusal(["child"], {child: ["b", "a", "b"]}, ["child"]) == "missing task prerequisites: a, b"
  assert refusal(["available"], {available: []}, ["missing"]) == "unknown task 'missing'"
  assert refusal(["a", "b"], {a: ["b"], b: ["a"]}, ["a"]) == "task dependency cycle: ['a', 'b', 'a']"
  assert refusal(["a", "tail"], {a: ["a"], tail: ["a"]}, ["tail"]) == "task dependency cycle: ['a', 'a']"
  let graph = check_graph.prepare(["available"], {available: []}, ["available"])?
  let tasks: Map[check_graph.Task] = {available: task(satisfied)}
  match check_graph.reconcile(graph, tasks, 0) {
    Err(failure) => assert failure.message == "jobs must be positive", failure.message
    Ok(_) => fail "reconcile accepted zero jobs"
  }
  match check_graph.inspect(graph, tasks, 0) {
    Err(failure) => assert failure.message == "jobs must be positive", failure.message
    Ok(_) => fail "inspect accepted zero jobs"
  }
}

test test_inspection_probes_without_applying {
  let no_tasks: Map[check_graph.Task] = {}
  assert check_graph.inspect(check_graph.Graph(order: [], needs: {}, priority: {}), no_tasks, 2)? == []
  let needs: Map[List[Str]] = {a: [], b: [], c: []}
  let graph = check_graph.prepare(["a", "b", "c"], needs, ["a", "b", "c"])?
  let tasks: Map[check_graph.Task] = {a: task(satisfied), b: task(installed), c: task(absent)}
  let probes = check_graph.inspect(graph, tasks, 2)?
  assert [probe.current for probe in probes] == [true, true, false]
}

test test_outcomes_keep_states_and_details { |ctx|
  let needs: Map[List[Str]] = {conflict: [], current: [], "not-current": [], installed: [], "bad-probe": []}
  let tasks: Map[check_graph.Task] = {
    conflict: task(occupied),
    current: task(installed),
    "not-current": task(absent, apply: logged, verify: absent),
    installed: task(absent, apply: logged, verify: verified),
    "bad-probe": task(broken),
  }
  env ({GRAPH_STATE: ctx.temp_root.display()}) {
    let results = run_all(needs, tasks, 1)?
    var by_name: Map[check_graph.Outcome] = {}
    for result in results {
      by_name = by_name.set(result.name, result)
    }
    assert by_name.get("conflict")? == outcome("conflict", "failed", "already occupied")
    assert by_name.get("current")? == outcome("current", "current", "already installed")
    assert by_name.get("not-current")? == outcome("not-current", "failed", "postcondition not satisfied")
    assert by_name.get("installed")? == outcome("installed", "applied", "verified")
    assert by_name.get("bad-probe")? == outcome("bad-probe", "failed", "bad probe")
  }?
}

test test_failures_block_dependents_with_ordered_prerequisites {
  let needs: Map[List[Str]] = {first: [], second: ["first"], third: ["second", "first"], other: []}
  let tasks: Map[check_graph.Task] = {first: task(conflicting), second: task(satisfied), third: task(satisfied),
                                      other: task(satisfied)}
  let graph = check_graph.prepare(["first", "second", "third", "other"], needs,
                                  ["first", "second", "third", "other"])?
  for jobs in [1, 4] {
    assert check_graph.reconcile(graph, tasks, jobs)? == [
      outcome("first", "failed", "conflict"),
      outcome("other", "current"),
      outcome("second", "blocked", "failed prerequisites: first"),
      outcome("third", "blocked", "failed prerequisites: second, first"),
    ]
  }
  let diamond: Map[List[Str]] = {first: [], left: ["first"], right: ["first"], last: ["left", "right"]}
  let branches: Map[check_graph.Task] = {first: task(conflicting), left: task(satisfied), right: task(satisfied),
                                         last: task(satisfied)}
  let joined = check_graph.prepare(["first", "left", "right", "last"], diamond, ["last"])?
  assert check_graph.reconcile(joined, branches, 4)? == [
    outcome("first", "failed", "conflict"),
    outcome("left", "blocked", "failed prerequisites: first"),
    outcome("right", "blocked", "failed prerequisites: first"),
    outcome("last", "blocked", "failed prerequisites: left, right"),
  ]
}

test test_selection_excludes_unrelated_tasks_and_applies_nothing_past_a_failure {
  let needs: Map[List[Str]] = {first: [], child: ["first"], unused: []}
  let graph = check_graph.prepare(["first", "child", "unused"], needs, ["child"])?
  let tasks: Map[check_graph.Task] = {first: task(conflicting), child: task(absent)}
  let results = check_graph.reconcile(graph, tasks, 4)?
  assert [[result.name, result.state] for result in results] == [["first", "failed"], ["child", "blocked"]]
}

test test_without_keep_going_a_failure_blocks_every_task_not_started {
  let needs: Map[List[Str]] = {first: [], child: ["first"], other: []}
  let tasks: Map[check_graph.Task] = {first: task(broken), child: task(satisfied), other: task(satisfied)}
  let graph = check_graph.prepare(["first", "child", "other"], needs, ["first", "child", "other"])?
  let stopped = check_graph.settle(graph, tasks, 1, keep_going: false)?
  assert stopped.outcomes == [
    outcome("first", "failed", "bad probe"),
    outcome("other", "blocked", "not started after a failure"),
    outcome("child", "blocked", "not started after a failure"),
  ]
  assert stopped.causes.keys() == ["first"]
}

test test_reconciling_tasks_apply_even_when_current { |ctx|
  let needs: Map[List[Str]] = {current: [], reconcile: []}
  let tasks: Map[check_graph.Task] = {
    current: task(satisfied),
    reconcile: task(satisfied, apply: logged, verify: still_missing, reconcile: true),
  }
  env ({GRAPH_STATE: ctx.temp_root.display()}) {
    assert run_all(needs, tasks, 1)? == [outcome("current", "current"), outcome("reconcile", "failed", "still missing")]
    assert state("applied")?.read_text()? == "reconcile "
  }?
}

test test_one_worker_starts_the_most_depended_on_task_first { |ctx|
  let needs: Map[List[Str]] = {az: [], z: [], y: ["z"], x: ["y"]}
  let applying = task(absent, apply: logged)
  let tasks: Map[check_graph.Task] = {az: applying, z: applying, y: applying, x: applying}
  env ({GRAPH_STATE: ctx.temp_root.display()}) {
    let results = run_all(needs, tasks, 1)?
    assert [result.state for result in results] == ["applied", "applied", "applied", "applied"]
    assert state("applied")?.read_text()? == "z y az x "
  }?
  let wide: Map[List[Str]] = {a: [], b: [], z: [], next: ["z"], last: ["next"]}
  let graph = check_graph.prepare(["a", "b", "z", "next", "last"], wide, ["a", "b", "last"])?
  assert check_graph.ready(graph, graph.order.to_set(), set.empty())? == ["z", "a", "b"]
}

test test_a_waiting_task_does_not_delay_independent_ready_work { |ctx|
  let needs: Map[List[Str]] = {first: [], waiting: [], releasing: [], middle: ["first"], last: ["middle"]}
  let tasks: Map[check_graph.Task] = {
    first: task(conflicting),
    waiting: task(absent, apply: waits_for_release),
    releasing: task(absent, apply: waits_for_release),
    middle: task(satisfied),
    last: task(satisfied),
  }
  let graph = check_graph.prepare(["first", "waiting", "releasing", "middle", "last"], needs,
                                  ["first", "waiting", "releasing", "last"])?
  env ({GRAPH_STATE: ctx.temp_root.display()}) {
    let results = check_graph.reconcile(graph, tasks, 2)?
    assert [[result.name, result.state] for result in results] == [
      ["first", "failed"], ["waiting", "applied"], ["releasing", "applied"], ["middle", "blocked"], ["last", "blocked"],
    ]
  }?
}

test test_shared_resources_exclude_each_other_while_others_run { |ctx|
  let needs: Map[List[Str]] = {a: [], b: [], c: []}
  let tasks: Map[check_graph.Task] = {
    a: task(absent, apply: contended, resources: ["shared"]),
    b: task(absent, apply: contended, resources: ["other"]),
    c: task(absent, apply: contended, resources: ["shared"]),
  }
  env ({GRAPH_STATE: ctx.temp_root.display()}) {
    assert [result.state for result in run_all(needs, tasks, 3)?] == ["applied", "applied", "applied"]
  }?
}

proc apply_before_verify(name: Str) {
  assert name == "verify-fail"
}

test test_settle_preserves_typed_causes {
  let names = ["probe-fail", "apply-fail", "verify-fail", "conflict", "current", "dependent"]
  let needs: Map[List[Str]] = {
    "probe-fail": [], "apply-fail": [], "verify-fail": [], conflict: [], current: [], dependent: ["probe-fail"],
  }
  let tasks: Map[check_graph.Task] = {
    "probe-fail": task(broken),
    "apply-fail": task(absent),
    "verify-fail": task(absent, apply: apply_before_verify, verify: broken),
    conflict: task(occupied),
    current: task(installed),
    dependent: task(satisfied),
  }
  let graph = check_graph.prepare(names, needs, names)?
  let expected = [
    outcome("probe-fail", "failed", "bad probe"),
    outcome("apply-fail", "failed", "apply-fail must not be applied"),
    outcome("verify-fail", "failed", "bad probe"),
    outcome("conflict", "failed", "already occupied"),
    outcome("current", "current", "already installed"),
    outcome("dependent", "blocked", "failed prerequisites: probe-fail"),
  ]
  for jobs in [1, 4] {
    let settlement = check_graph.settle(graph, tasks, jobs)?
    assert settlement.outcomes == expected
    assert settlement.outcomes == check_graph.reconcile(graph, tasks, jobs)?
    assert settlement.causes.len() == 3
    let probe_cause = settlement.causes.get("probe-fail")?
    assert probe_cause is TaskError.Probe {..}
    assert probe_cause.message == "bad probe"
    let apply_cause = settlement.causes.get("apply-fail")?
    assert apply_cause is TaskError.Forbidden {..}
    assert apply_cause.message == "apply-fail must not be applied"
    let verify_cause = settlement.causes.get("verify-fail")?
    assert verify_cause is TaskError.Probe {..}
    assert verify_cause.message == "bad probe"
  }
}
