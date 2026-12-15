##! Buildlib's own tasks. Run them with `bootstrap/buildlib-xsh`.

use task_runner

let root = process.script_path()?.resolve()?.parent().parent()

let catalog = task_runner.Catalog(
  steps: [
    task_runner.Step(name: "ruff", needs: [], resources: ["uv-environment"], effects: [.Write, .Network],
                     action: .Argv(["uv", "run", "--locked", "ruff", "check"])),
    task_runner.Step(name: "ty", needs: ["ruff"], resources: ["uv-environment"], effects: [.Write, .Network],
                     action: .Argv(["uv", "run", "--locked", "ty", "check"])),
    task_runner.Step(name: "build-outputs", needs: [], resources: ["build-outputs"], effects: [.Delete],
                     action: .Remove(["./build", "./dist", "./.pytest_cache", "./.ruff_cache"])),
  ],
  tasks: [
    task_runner.Task(name: "lint", summary: "ruff check, then ty check", targets: ["ty"]),
    task_runner.Task(name: "clean", summary: "remove root build outputs and tool caches", targets: ["build-outputs"]),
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
