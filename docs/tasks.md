# Tasks

A task is a named selection of declared steps, run by XSH. Buildlib declares two in
[`scripts/tasks.xsh`](../scripts/tasks.xsh):

```sh
bootstrap/buildlib-xsh tasks --json
bootstrap/buildlib-xsh plan lint --json
bootstrap/buildlib-xsh run lint
bootstrap/buildlib-xsh run clean
```

`lint` runs `make lint`, which acquires the pinned `xsht` and checks the XSH sources. `clean` removes `build`, `dist` and `.work/coverage`. Both act on the checkout that holds the script, from any working directory.

The launcher downloads the pinned XSH runtime on first use, so the first run needs network
access, and it supports the hosts listed in [`bootstrap/xsh-runtime.lock`](../bootstrap/xsh-runtime.lock).
For that reason `make lint` and `make clean` keep their own recipes.

## Commands

| Command | Does |
| --- | --- |
| `tasks --json` | Lists tasks with their arguments, declared effects and resources |
| `plan TASK --json [--jobs N]` | Validates the catalog and prints the selected steps in dependency order. Runs no step |
| `run TASK [--jobs N] [--keep-going]` | Runs the steps, at most `N` at a time (1 to 64, default 1) |

`run` echoes each step's command, then runs it from the repository root with the caller's
environment and standard streams. After a step fails, the steps already running finish and no
further step starts. With `--keep-going`, a failed step blocks only the steps that need it.

| Status | Meaning |
| --- | --- |
| 0 | Every step succeeded |
| the step's status | The first failed step in plan order; 128 plus the signal if one killed it |
| 127 | That step's program could not start |
| 1 | An invalid declaration, or a removal path that is not safe |
| 2 | An unknown task or a bad argument |

On `SIGHUP`, `SIGINT`, `SIGQUIT` or `SIGTERM`, XSH stops the running steps, no further step
starts, and the runner ends by the signal it received. A second signal kills the steps. If two
signals arrive before the first is handled, the run can exit 3 with no message instead.

A hook replaces a signal the caller ignored, so `nohup` does not keep `SIGHUP` from stopping a
run ([XSH issue](https://github.com/laputa-systems/xsh/issues/268)).

## Removal steps

A removal step runs `rm -rf --` on its paths. Before any step of the task starts, every
removal path it declares must:

- be relative, contain no `..`, and name something other than the root itself;
- reach its target without passing through a symlink;
- be a directory or absent. A symlink at the path is refused, as `make clean` refuses it.

A violation deletes nothing. A removal step checks its paths again just before it deletes them,
and refuses one that an earlier step turned into a link; what ran before it stays done. Links
inside a removed directory are removed as links; their targets stay.

## Declaring tasks

[`task_runner`](../src/buildlib/xsh/task_runner.xsh) holds the types and the CLI. A catalog
lists steps (an argument vector or removal paths, with `needs`, exclusive `resources` and
declared `effects`) and tasks (the steps they target). Every declaration is validated, not
only the selected ones. Effects describe a step; nothing enforces them.

`command` builds a step that runs a program, and only the name and the argument vector are
required. It always declares `write`, and `network: true` adds `network`:

```xsh
task_runner.command("lint", ["make", "lint"], resources: ["xsh-lint"], network: true)
```

A step with other effects, or one that removes paths, uses `Step` itself.

An entry script declares the catalog, an `apply` proc that calls `task_runner.execute` for one
step, and the signal hooks, which XSH allows only in an entry script. Copy
[`scripts/tasks.xsh`](../scripts/tasks.xsh), with an `xsht-config.ini` beside it that puts
the library on the module path.

## Consuming the pinned entry from another repository

Copy [`bootstrap/buildlib-tasks`](../bootstrap/buildlib-tasks) into the consumer's
`bootstrap/` and save the release lock rows as `bootstrap/buildlib-tasks.lock`. The lock
names the pinned XSH runtime records (the rows of
[`bootstrap/xsh-runtime.lock`](../bootstrap/xsh-runtime.lock)) and the release ZIP's
`archive` and `module` records. Pass the repository's own catalog first:

```sh
bootstrap/buildlib-tasks tasks/tasks.xsh tasks --json
bootstrap/buildlib-tasks tasks/tasks.xsh plan lint --json
bootstrap/buildlib-tasks tasks/tasks.xsh run lint
```

The entry verifies the runtime and the ZIP's byte count and SHA-256, extracts the modules
with the pinned XSH runtime without Python, verifies every module digest, and publishes
the module directory atomically under `${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-xsh` (or
`$RUNNER_TEMP/buildlib-xsh` when set). Warm runs verify and run offline; a corrupt or
partial cache is rejected and reacquired. Set `BUILDLIB_XSH_LIBRARY_ASSET` to an absolute
local `buildlib-xsh.zip` (and `BUILDLIB_XSH_RUNTIME_ASSET` to a local runtime) to install
without the network. A release's notes carry these combined lock rows, so updating a
consumer copies the entry and the lock.

## Tests

`src/buildlib/xsh/task_runner_test.xsh` and `tests/xsh/tasks_test.xsh` run the runner and this catalog on copies of the layout. `make test-native` runs them with the pinned runtime.
