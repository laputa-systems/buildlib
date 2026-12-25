use task_runner

const DRIVER = """use task_runner
let scenario = args[0]
let root = Path(args[1])

pure shell(name: Str, script: Str, needs: List[Str] = [], resources: List[Str] = []) -> task_runner.Step {
  task_runner.command(name, ["/bin/sh", "-c", script], needs:, resources:)
}

pure remove(name: Str, paths: List[Str], needs: List[Str] = []) -> task_runner.Step {
  task_runner.Step(name:, needs:, resources: [], effects: [.Delete], action: .Remove(paths))
}

pure meet(name: Str, peer: Str, resources: List[Str], tries: Int) -> task_runner.Step {
  shell(name, f"touch up-{name}; i=0; while [ $i -lt {tries} ]; do if [ -e up-{peer} ]; then touch overlapped; break; fi; sleep 0.02; i=$((i+1)); done; rm up-{name}", resources: resources)
}

pure catalog_of(steps: List[task_runner.Step], targets: List[Str]) -> task_runner.Catalog {
  task_runner.Catalog(steps:, tasks: [task_runner.Task(name: "go", summary: "scenario", targets:)])
}

let branches = [
  shell("broken", "echo broken >>ran; exit 5"),
  shell("after-broken", "echo after-broken >>ran", needs: ["broken"]),
  shell("other", "echo other >>ran; exit 6"),
  shell("healthy", "echo healthy >>ran"),
]

let catalogs: Map[task_runner.Catalog] = {
  sentinel: catalog_of([shell("act", "touch acted")], ["act"]),
  branches: catalog_of(branches, ["after-broken", "other", "healthy"]),
  "failure-beside-running": catalog_of([
    shell("broken", "i=0; while [ ! -e started ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i+1)); done; exit 5"),
    shell("running", "touch started; sleep 0.3; touch finished"),
    shell("waiting", "touch acted"),
  ], ["broken", "running", "waiting"]),
  "shared-resource": catalog_of([meet("a", "b", ["one"], 25), meet("b", "a", ["one"], 25)], ["a", "b"]),
  "separate-resources": catalog_of([meet("a", "b", ["one"], 500), meet("b", "a", ["two"], 500)], ["a", "b"]),
  killed: catalog_of([shell("act", "kill -KILL $$")], ["act"]),
  "unselected-cycle": catalog_of([shell("act", "touch acted"), shell("x", ":", needs: ["y"]), shell("y", ":", needs: ["x"])], ["act"]),
  "unselected-missing": catalog_of([shell("act", "touch acted"), shell("x", ":", needs: ["gone"])], ["act"]),
  "duplicate-resource": catalog_of([shell("act", "touch acted", resources: ["one", "one"])], ["act"]),
  "no-program": catalog_of([task_runner.Step(name: "act", needs: [], resources: [], effects: [], action: .Argv([]))], ["act"]),
  "no-remove": catalog_of([remove("wipe", [])], ["wipe"]),
  "parent-escape": catalog_of([shell("first", "touch acted"), remove("wipe", ["./kept", "../outside"], needs: ["first"])], ["wipe"]),
  "absolute-escape": catalog_of([remove("wipe", ["./kept", f"{root}/kept"])], ["wipe"]),
  "root-itself": catalog_of([remove("wipe", ["./kept", "./."])], ["wipe"]),
  "linked-parent": catalog_of([shell("first", "touch acted"), remove("wipe", ["./kept", "./link/inner"], needs: ["first"])], ["wipe"]),
  "linked-later": catalog_of([shell("first", "ln -s ../outside link"), remove("wipe", ["./link/inner"], needs: ["first"])], ["wipe"]),
  "two-removals": catalog_of([remove("early", ["./kept"]), remove("late", ["./bad"], needs: ["early"])], ["late"]),
}

let catalog = catalogs.get(scenario)?
proc apply(name: Str) {
  task_runner.execute(catalog, root, name)
}
exit task_runner.run_cli(catalog, root, args[2..], apply)?
"""

type Run = {code: Int, stdout: Str, stderr: Str}

proc scenario(ctx: TestContext, name: Str, root: Path, arguments: List[Str]) -> Result[Run, Error] {
  let ran = test.run_xsh(ctx, source: DRIVER, script_args: [name, root.display(), @arguments])?
  Ok(Run(code: ran.status, stdout: ran.stdout, stderr: ran.stderr))
}

test test_plan_leaves_a_sentinel_action_unrun { |ctx|
  let root = test.temp_dir(ctx, name: "task-sentinel")?
  let planned = scenario(ctx, "sentinel", root, ["plan", "go", "--json"])?
  assert planned.code == 0, planned.stderr
  assert ! fp"{root}/acted".exists()?
  let ran = scenario(ctx, "sentinel", root, ["run", "go"])?
  assert ran.code == 0, ran.stderr
  assert fp"{root}/acted".exists()?
}

test test_keep_going_blocks_only_dependents_and_first_failure_in_plan_order_sets_status { |ctx|
  for jobs in ["1", "4"] {
    let root = test.temp_dir(ctx, name: f"task-branches-{jobs}")?
    let planned = scenario(ctx, "branches", root, ["plan", "go", "--json"])?
    assert planned.code == 0, planned.stderr
    let plan = json.decode(planned.stdout)?.require(Map[Any])?
    let steps = plan.get("steps")?.require(List[Any])?
    let order = [step.require(Map[Any])?.get("name")?.require(Str)? for step in steps]
    var broken_at = 0
    var other_at = 0
    for index, name in order {
      if name == "broken" { broken_at = index }
      if name == "other" { other_at = index }
    }
    let first_failing = if broken_at < other_at { "broken" } else { "other" }
    let expected_status = if first_failing == "broken" { 5 } else { 6 }
    let ran = scenario(ctx, "branches", root, ["run", "go", "--keep-going", "--jobs", jobs])?
    assert ran.code == expected_status, f"{ran.code} != {expected_status}"
    let recorded = fp"{root}/ran".read_lines()? |> sort |> collect()
    assert recorded == ["broken", "healthy", "other"], recorded.join(separator: " ")
  }
}

test test_the_first_failure_starts_no_more_steps { |ctx|
  let root = test.temp_dir(ctx, name: "task-fail-fast")?
  let ran = scenario(ctx, "branches", root, ["run", "go"])?
  let recorded = fp"{root}/ran".read_lines()?
  assert recorded.len() == 1 and recorded[0] in ["broken", "other"], recorded.join(separator: " ")
  assert ran.code == (if recorded[0] == "broken" { 5 } else { 6 }), f"{ran.code}"
}

test test_steps_already_running_finish_after_a_failure { |ctx|
  let root = test.temp_dir(ctx, name: "task-running")?
  let ran = scenario(ctx, "failure-beside-running", root, ["run", "go", "--jobs", "2"])?
  assert ran.code == 5, f"{ran.code}: {ran.stderr}"
  assert fp"{root}/finished".exists()?
  assert ! fp"{root}/acted".exists()?
}

test test_a_plan_refuses_keep_going { |ctx|
  let root = test.temp_dir(ctx, name: "task-plan-keep-going")?
  assert scenario(ctx, "sentinel", root, ["plan", "go", "--json", "--keep-going"])?.code == 2
}

test test_only_steps_sharing_a_resource_are_kept_apart { |ctx|
  for item in [{name: "shared-resource", overlapped: false}, {name: "separate-resources", overlapped: true}] {
    let root = test.temp_dir(ctx, name: f"task-{item.name}")?
    let ran = scenario(ctx, item.name, root, ["run", "go", "--jobs", "2"])?
    assert ran.code == 0, ran.stderr
    assert fp"{root}/overlapped".exists()? == item.overlapped, item.name
  }
}

test test_a_step_killed_by_a_signal_reports_128_plus_the_signal { |ctx|
  let root = test.temp_dir(ctx, name: "task-killed")?
  let ran = scenario(ctx, "killed", root, ["run", "go"])?
  assert ran.code == 137, f"{ran.code}"
}

test test_bad_declarations_anywhere_refuse_plan_and_run { |ctx|
  for item in [
    {name: "unselected-cycle", message: "task dependency cycle"},
    {name: "unselected-missing", message: "missing task prerequisites: gone"},
    {name: "duplicate-resource", message: "resource names must be distinct"},
    {name: "no-program", message: "argv needs a program"},
  ] {
    let root = test.temp_dir(ctx, name: f"task-{item.name}")?
    for arguments in [["plan", "go", "--json"], ["run", "go"]] {
      let ran = scenario(ctx, item.name, root, arguments)?
      assert ran.code == 1, f"{item.name}: {ran.code}"
      assert item.message in ran.stderr, f"{item.name}: {ran.stderr}"
      assert ran.stdout == ""
    }
    assert ! fp"{root}/acted".exists()?, item.name
  }
}

test test_empty_removal_is_refused { |ctx|
  let root = test.temp_dir(ctx, name: "task-no-remove")?
  for arguments in [["plan", "go", "--json"], ["run", "go"]] {
    let ran = scenario(ctx, "no-remove", root, arguments)?
    assert ran.code == 1, f"{ran.code}"
    assert ran.stdout == ""
    assert ran.stderr == "buildlib: step wipe: nothing to remove\n", ran.stderr
  }
}

test test_unsafe_removal_paths_stop_before_any_deletion { |ctx|
  for item in [
    {name: "parent-escape", message: "../outside must name a path inside the repository"},
    {name: "absolute-escape", message: "/kept must name a path inside the repository"},
    {name: "root-itself", message: "./. must name a path inside the repository"},
    {name: "linked-parent", message: "./link/inner passes through a symlink"},
    {name: "two-removals", message: "./bad must be a local build directory"},
  ] {
    let base = test.temp_dir(ctx, name: f"task-{item.name}")?
    let root = fp"{base}/root"
    fp"{root}/kept".mkdir(parents: true)?
    fp"{base}/outside/inner".mkdir(parents: true)?
    fs.symlink(fp"{base}/outside", fp"{root}/link")?
    fp"{root}/bad".write("a file")
    let ran = scenario(ctx, item.name, root, ["run", "go"])?
    assert ran.code == 1, f"{item.name}: {ran.code}"
    assert item.message in ran.stderr, f"{item.name}: {ran.stderr}"
    assert fp"{root}/kept".is_dir()?, item.name
    assert fp"{base}/outside/inner".is_dir()?, item.name
    assert ! fp"{root}/acted".exists()?, item.name
  }
  let root = test.temp_dir(ctx, name: "task-linked-later")?
  fp"{root.parent()}/outside/inner".mkdir(parents: true)?
  let ran = scenario(ctx, "linked-later", root, ["run", "go"])?
  assert ran.code == 1
  assert ran.stderr == "buildlib: ./link/inner passes through a symlink\n", ran.stderr
  assert fp"{root.parent()}/outside/inner".is_dir()?
}

test test_a_command_declares_writing_and_the_network_only_when_asked {
  assert task_runner.command("build", ["make"]) == task_runner.Step(name: "build", needs: [], resources: [], effects: [.Write], action: .Argv(["make"]))
  let fetch = task_runner.command("fetch", ["make", "fetch"], needs: ["build"], resources: ["cache"], network: true)
  assert fetch == task_runner.Step(name: "fetch", needs: ["build"], resources: ["cache"], effects: [.Write, .Network], action: .Argv(["make", "fetch"]))
}
