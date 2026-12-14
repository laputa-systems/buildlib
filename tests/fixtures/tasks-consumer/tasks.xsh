use task_runner

let root = process.script_path()?.resolve()?.parent()

let catalog = task_runner.Catalog(
  steps: [
    task_runner.Step(name: "mark", needs: [], resources: ["work"], effects: [.Write],
                     action: .Argv(["/bin/sh", "-c", "echo ran >> calls"])),
    task_runner.Step(name: "fail", needs: [], resources: [], effects: [],
                     action: .Argv(["/bin/sh", "-c", "exit 7"])),
  ],
  tasks: [
    task_runner.Task(name: "hello", summary: "write a call marker", targets: ["mark"]),
    task_runner.Task(name: "broken", summary: "exit 7", targets: ["fail"]),
  ],
)

proc apply(name: Str) {
  task_runner.execute(catalog, root, name)
}

exit task_runner.run_cli(catalog, root, args, apply)?
