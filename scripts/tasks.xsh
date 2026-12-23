##! Buildlib's own tasks. Run them with `bootstrap/buildlib-xsh`.

use task_runner

let root = process.script_path()?.resolve()?.parent().parent()

let catalog = task_runner.Catalog(
  steps: [
    task_runner.Step(name: "lint", needs: [], resources: ["xsh-lint"], effects: [.Write, .Network],
                     action: .Argv(["make", "lint"])),
    task_runner.Step(name: "build-outputs", needs: [], resources: ["build-outputs"], effects: [.Delete],
                     action: .Remove(["./build", "./dist", "./.work/coverage"])),
  ],
  tasks: [
    task_runner.Task(name: "lint", summary: "check the XSH sources with the pinned xsht", targets: ["lint"]),
    task_runner.Task(name: "clean", summary: "remove root build outputs and coverage", targets: ["build-outputs"]),
  ],
)

# A hook cannot set the script's bindings, and its environment writes can fail during `par-map`
# (https://github.com/laputa-systems/xsh/issues/266), so it records its signal in a file for the
# deferred `reraise`.
let interrupted = fs.temp_sibling(fp"{env.get_or("TMPDIR", "/tmp")?}/buildlib-tasks")?
defer task_runner.reraise(interrupted)

on SIGHUP [fs, process, error] {
  interrupted.write("HUP")
  exit 129
}

on SIGINT [fs, process, error] {
  interrupted.write("INT")
  exit 130
}

on SIGQUIT [fs, process, error] {
  interrupted.write("QUIT")
  exit 131
}

on SIGTERM [fs, process, error] {
  interrupted.write("TERM")
  exit 143
}

proc apply(name: Str) {
  task_runner.execute(catalog, root, name)
}

exit task_runner.run_cli(catalog, root, args, apply)?
