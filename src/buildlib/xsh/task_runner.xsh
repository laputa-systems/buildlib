##! Run a repository's declared tasks: typed steps in a validated graph, with argv commands,
##! declared effects, exclusive resources and guarded removal.
##!
##! An entry script declares a `Catalog`, passes `run_cli` a proc that calls `execute` for one step,
##! and arms the interrupt hooks that end in `reraise`; hooks are only allowed in an entry script.

use check_graph

## What a step may do outside its own process.
export enum Effect: Str { Network = "network", Write = "write", Delete = "delete" }

## A step runs one argument vector, or removes build directories under the repository root.
export enum Action { Argv(List[Str]), Remove(List[Str]) }

## One unit of work. Steps naming the same resource never run at the same time.
export type Step = {name: Str, needs: List[Str], resources: List[Str], effects: List[Effect], action: Action}

## A named selection of steps: its targets and everything they need.
export type Task = {name: Str, summary: Str, targets: List[Str]}

## Every step and task a repository declares.
export type Catalog = {steps: List[Step], tasks: List[Task]}

enum ArgumentType: Str { Integer = "int" }

type Argument = {name: Str, type: ArgumentType, default: Int, minimum: Int, maximum: Int}

# The only typed argument a task takes so far.
const JOBS = Argument(name: "jobs", type: .Integer, default: 1, minimum: 1, maximum: 64)

type Listing = {name: Str, summary: Str, arguments: List[Argument], effects: List[Effect], resources: List[Str]}

type PlannedStep = {name: Str, needs: List[Str], resources: List[Str], effects: List[Effect], argv: List[Str], removes: List[Str]}

type Arguments = {jobs: Int}

type Plan = {task: Str, arguments: Arguments, steps: List[PlannedStep]}

type Selection = {plan: Plan, graph: check_graph.Graph}

## A step that runs one command. It always declares `Write`, and `Network` too when `network` is true.
export pure command(name: Str, argv: List[Str], needs: List[Str] = [], resources: List[Str] = [], network: Bool = false) -> Step {
  Step(name:, needs:, resources:, effects: if network { [.Write, .Network] } else { [.Write] }, action: .Argv(argv))
}

error TaskError = Invalid(message: Str) | Usage(message: Str) | Exited(status: Int) | Unstartable(program: Str)

const USAGE = """usage: tasks --json | plan TASK --json [--jobs N] | run TASK [--jobs N] [--keep-going]
The first failure starts no more steps; --keep-going still runs the steps that do not need a failed one.
Ctrl-C or SIGTERM stops the running steps and starts no more, then ends the run by that signal
(130 or 143 in a shell). A second signal kills the steps."""

# The command a step runs. A removal is `rm -rf`, which removes a link and never its target.
pure command_of(action: Action) -> List[Str] {
  match action {
    Argv(argv) => argv
    Remove(paths) => ["rm", "-rf", "--", @paths]
  }
}

pure removals(action: Action) -> List[Str] {
  match action {
    Argv(_) => []
    Remove(paths) => paths
  }
}

pure components(declared: Str) -> List[Str] {
  [part for part in declared.split("/") if part != "" and part != "."]
}

proc distinct(kind: Str, names: List[Str]) -> Result[Unit, Error] {
  if "" in names or names.to_set().len() != names.len() {
    return Err(TaskError.Invalid(f"{kind} names must be distinct and not empty"))
  }
  Ok()
}

proc check_step(step: Step) -> Result[Unit, Error] {
  distinct(f"step {step.name}: resource", step.resources)?
  match step.action {
    Argv(argv) => {
      if argv.len() == 0 or argv[0] == "" or [word for word in argv if word.find("\0") != null].len() > 0 {
        return Err(TaskError.Invalid(f"step {step.name}: argv needs a program and no NUL bytes"))
      }
    }
    Remove(paths) => {
      if paths.len() == 0 {
        return Err(TaskError.Invalid(f"step {step.name}: nothing to remove"))
      }
      for declared in paths {
        let parts = components(declared)
        if declared.starts_with("/") or declared.find("\0") != null or ".." in parts or parts.len() == 0 {
          return Err(TaskError.Invalid(f"{declared} must name a path inside the repository"))
        }
      }
    }
  }
  Ok()
}

# Validate every declaration, including steps the task does not select, then select its closure.
proc select(catalog: Catalog, task: Str, jobs: Int) -> Result[Selection, Error] {
  distinct("task", [declared.name for declared in catalog.tasks])?
  let names = [step.name for step in catalog.steps]
  distinct("step", names)?
  var steps: Map[Step] = {}
  var needs: Map[List[Str]] = {}
  for step in catalog.steps {
    check_step(step)?
    steps = steps.set(step.name, step)
    needs = needs.set(step.name, step.needs)
  }
  var graphs: Map[check_graph.Graph] = {}
  for declared in catalog.tasks {
    graphs = graphs.set(declared.name, check_graph.prepare(names, needs, declared.targets)?)
  }
  if task not in graphs {
    return Err(TaskError.Usage(f"unknown task '{task}'"))
  }
  if jobs < JOBS.minimum or jobs > JOBS.maximum {
    return Err(TaskError.Usage(f"jobs must be between {JOBS.minimum} and {JOBS.maximum}"))
  }
  let graph = graphs.get(task)?
  var planned: List[PlannedStep] = []
  for name in graph.order {
    let step = steps.get(name)?
    planned += [PlannedStep(name:, needs: step.needs, resources: step.resources, effects: step.effects,
                            argv: command_of(step.action), removes: removals(step.action))]
  }
  Ok(Selection(plan: Plan(task:, arguments: Arguments(jobs:), steps: planned), graph:))
}

proc listing(catalog: Catalog) -> Result[List[Listing], Error] {
  var rows: List[Listing] = []
  for task in catalog.tasks {
    let steps = select(catalog, task.name, JOBS.default)?.plan.steps
    let effects = [effect for step in steps for effect in step.effects] |> unique-by { |effect| effect } |> collect()
    let resources = [resource for step in steps for resource in step.resources] |> unique-by { |resource| resource } |> collect()
    rows += [Listing(name: task.name, summary: task.summary, arguments: [JOBS], effects:, resources:)]
  }
  Ok(rows)
}

# Why a declared removal path may not be removed. Nothing on the way to it may be a link, and it
# must be a directory or absent.
proc refusal(root: Path, declared: Str) -> Result[Str?, Error] {
  let parts = components(declared)
  var current = root
  for index, part in parts {
    current = fp"{current}/{part}"
    let linked = match current.is_symlink() {
      Ok(found) => found
      Err(is NotFound) => false
      Err(failure) => { return Err(failure) }
    }
    if index + 1 < parts.len() {
      if linked {
        return Ok(f"{declared} passes through a symlink")
      }
    } else if linked or (current.exists()? and !current.is_dir()?) {
      return Ok(f"{declared} must be a local build directory")
    }
  }
  Ok(null)
}

proc check_removals(root: Path, paths: List[Str]) -> Result[Unit, Error] {
  for declared in paths {
    if let reason = refusal(root, declared)? {
      return Err(TaskError.Invalid(reason))
    }
  }
  Ok()
}

## Run one step's command from the repository root, echoing it first. A removal step checks its
## paths again just before deleting. A failed command's error carries its exit status, or 128 plus
## the signal that killed it.
export proc execute(catalog: Catalog, root: Path, name: Str) -> Result[Unit, Error] {
  let action = [step for step in catalog.steps if step.name == name][0].action
  check_removals(root, removals(action))?
  let argv = command_of(action)
  let line = argv.join(" ")
  print --flush $line
  let status = process.run(process.command_argv(argv[0], argv, cwd: root))?
  if status.ok {
    return Ok()
  }
  if status.exited() or status.signaled() {
    return Err(TaskError.Exited(status: status.shell_code()?))
  }
  Err(TaskError.Unstartable(program: argv[0]))
}

proc not_yet(name: Str) -> Result[check_graph.Probe, Error] {
  Ok(check_graph.Probe(current: false, detail: "", conflict: false))
}

proc succeeded(name: Str) -> Result[check_graph.Probe, Error] {
  Ok(check_graph.Probe(current: true, detail: "", conflict: false))
}

# Run the selected steps and return the status of the first one in plan order that failed. A
# failure starts no more steps, or with KEEP_GOING blocks only those that need it. Every removal is checked before any step starts.
proc run_task(catalog: Catalog, root: Path, selection: Selection, keep_going: Bool, apply: check_graph.Apply) -> Result[Int, Error] {
  check_removals(root, [declared for step in selection.plan.steps for declared in step.removes])?
  var tasks: Map[check_graph.Task] = {}
  for step in selection.plan.steps {
    tasks = tasks.set(step.name, check_graph.Task(probe: not_yet, apply:, verify: succeeded,
                                                  resources: step.resources, reconcile: false))
  }
  let settlement = check_graph.settle(selection.graph, tasks, selection.plan.arguments.jobs, keep_going:)?
  for name in selection.graph.order {
    if name in settlement.causes {
      let cause = settlement.causes.get(name)?
      match cause {
        TaskError.Exited {status} => { return Ok(status) }
        TaskError.Unstartable {program} => {
          eprint f"buildlib: cannot run {program}"
          return Ok(127)
        }
        else => { return Err(cause) }
      }
    }
  }
  Ok(0)
}

type Invocation = {json: Bool, jobs: Int?, keep_going: Bool, task: Str}

enum Request { Help, ListTasks, PlanTask(Invocation), RunTask(Invocation), Misuse }

proc invocation(command: Str, words: List[Str]) -> Result[Invocation, Error] {
  let parsed: Invocation = cli.parse(words, {
    json: {kind: "Bool"},
    jobs: {kind: "Int", required: false},
    keep_going: {kind: "Bool"},
    task: {kind: "Str", positional: true, required: true},
  }, f"tasks {command}")?
  Ok(parsed)
}

proc parse_request(arguments: List[Str]) -> Result[Request, Error] {
  if arguments in [["-h"], ["--help"]] {
    return Ok(Help)
  }
  if arguments == ["tasks", "--json"] {
    return Ok(ListTasks)
  }
  if arguments.len() > 0 and arguments[0] == "plan" {
    let wanted = invocation("plan", arguments[1..])?
    return Ok(if wanted.json and !wanted.keep_going { PlanTask(wanted) } else { Misuse })
  }
  if arguments.len() > 0 and arguments[0] == "run" {
    let wanted = invocation("run", arguments[1..])?
    return Ok(if wanted.json { Misuse } else { RunTask(wanted) })
  }
  Ok(Misuse)
}

proc perform(catalog: Catalog, root: Path, request: Request, apply: check_graph.Apply) -> Result[Int, Error] {
  match request {
    Help => {
      print $USAGE
      Ok(0)
    }
    ListTasks => {
      print ${json.encode({tasks: listing(catalog)?})?}
      Ok(0)
    }
    PlanTask(wanted) => {
      print ${json.encode(select(catalog, wanted.task, wanted.jobs ?? JOBS.default)?.plan)?}
      Ok(0)
    }
    RunTask(wanted) => run_task(catalog, root, select(catalog, wanted.task, wanted.jobs ?? JOBS.default)?, wanted.keep_going, apply)
    Misuse => {
      eprint $USAGE
      Ok(2)
    }
  }
}

## Run one command of the task CLI and return its exit status. `apply` runs one named step by
## calling `execute` with the same catalog and root.
export proc run_cli(catalog: Catalog, root: Path, arguments: List[Str], apply: check_graph.Apply) -> Result[Int, Error] {
  # `cli.parse` prints its own usage errors and exits 2 when they are propagated from here.
  let request = parse_request(arguments)?
  match perform(catalog, root, request, apply) {
    Ok(status) => Ok(status)
    Err(failure) => {
      eprint f"buildlib: {failure.message}"
      Ok(match failure {
        TaskError.Usage {..} => 2
        else => 1
      })
    }
  }
}

## End an interrupted run as the signal recorded in `marker` would have, after the running steps
## have been stopped. A run that was not interrupted has no marker, and nothing happens.
export proc reraise(marker: Path) -> Result[Unit, Error] {
  if !marker.exists()? {
    return Ok()
  }
  let signal = marker.read_text()?
  marker.remove()?
  eprint f"buildlib: interrupted by SIG{signal}"
  process.set_signal_action(signal, "default")?
  # XSH keeps absorbing a signal the script sends itself while a hook is armed, so replace the
  # process with one that sends it.
  unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
}
