use task_runner

if args.len() < 2 {
  eprint "usage: tasks_driver.xsh SCENARIO ROOT [TASK CLI ARGUMENTS...]"
  exit 2
}
let scenario = args[0]
let root = Path(args[1])

pure shell(name: Str, script: Str, needs: List[Str] = [], resources: List[Str] = []) -> task_runner.Step {
  task_runner.Step(name:, needs:, resources:, effects: [.Write], action: .Argv(["/bin/sh", "-c", script]))
}

pure remove(name: Str, paths: List[Str], needs: List[Str] = []) -> task_runner.Step {
  task_runner.Step(name:, needs:, resources: [], effects: [.Delete], action: .Remove(paths))
}

# Records `overlapped` if the peer step is running at the same time, giving it up to `tries` polls of
# 20 ms to appear.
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

let scenarios: Map[task_runner.Catalog] = {
  sentinel: catalog_of([shell("act", "touch acted")], ["act"]),
  "parent-escape": catalog_of([shell("first", "touch acted"), remove("wipe", ["./kept", "../outside"], needs: ["first"])], ["wipe"]),
  "absolute-escape": catalog_of([remove("wipe", ["./kept", f"{root}/kept"])], ["wipe"]),
  "root-itself": catalog_of([remove("wipe", ["./kept", "./."])], ["wipe"]),
  "linked-parent": catalog_of([shell("first", "touch acted"), remove("wipe", ["./kept", "./link/inner"], needs: ["first"])], ["wipe"]),
  "linked-later": catalog_of([shell("first", "ln -s ../outside link"), remove("wipe", ["./link/inner"], needs: ["first"])], ["wipe"]),
  "two-removals": catalog_of([remove("early", ["./kept"]), remove("late", ["./bad"], needs: ["early"])], ["late"]),
  branches: catalog_of(branches, ["after-broken", "other", "healthy"]),
  "shared-resource": catalog_of([meet("a", "b", ["one"], 25), meet("b", "a", ["one"], 25)], ["a", "b"]),
  "separate-resources": catalog_of([meet("a", "b", ["one"], 500), meet("b", "a", ["two"], 500)], ["a", "b"]),
  "unselected-cycle": catalog_of([shell("act", "touch acted"), shell("x", ":", needs: ["y"]), shell("y", ":", needs: ["x"])], ["act"]),
  "unselected-missing": catalog_of([shell("act", "touch acted"), shell("x", ":", needs: ["gone"])], ["act"]),
  "duplicate-resource": catalog_of([shell("act", "touch acted", resources: ["one", "one"])], ["act"]),
  "no-program": catalog_of([task_runner.Step(name: "act", needs: [], resources: [], effects: [], action: .Argv([]))], ["act"]),
  killed: catalog_of([shell("act", "kill -KILL $$")], ["act"]),
}

let catalog = scenarios.get(scenario)?

proc apply(name: Str) {
  task_runner.execute(catalog, root, name)
}

exit task_runner.run_cli(catalog, root, args[2..], apply)?
