##! Typed C and C++ build graphs: tasks with declared inputs, outputs, depfiles and command stamps, helpers that generate compile and link commands, and the scheduler that runs what is out of date.

## The build-semantics epoch. A consumer that caches artifacts hashes it into the key of every artifact this module builds, so raise it with any change to the commands, outputs or rebuild decisions of an unchanged graph. `c_build_test.xsh` compares those with the recording for this epoch.
export const BUILD_EPOCH = 1

## Why a graph was refused or a build failed. `CommandFailed` names the task whose command exited nonzero.
export error MakeError =
  InvalidJobs : InvalidData |
  InvalidTask : InvalidData |
  DuplicateTask : Conflict |
  DuplicateOutput : Conflict |
  MissingDependency : Dependency |
  DependencyCycle : Dependency |
  CommandFailed : ProcessFailure

## One command with its declared inputs and outputs. An empty `depfile` or `stamp` path means the task has none; a stamp records argv, cwd and env, so a changed command reruns the task.
export type MakeTask = {
  name: Str,
  outputs: List[Path],
  inputs: List[Path],
  deps: List[Str],
  argv: List[Any],
  cwd: Path,
  env: Record,
  depfile: Path,
  stamp: Path,
}

## What a confined task may reach besides its declared inputs: files and directories it may read or execute, and ones it may also change.
export type TaskAccess = {read: List[Path], write: List[Path]}

## The tasks that run confined, by name. `xsh` runs `runner`, the `confined_task.xsh` beside this module.
export type Confinement = {xsh: Path, runner: Path, tasks: Map[TaskAccess]}

type RunningTask = {task: MakeTask, handle: ProcessHandle}

## Compile tasks for a source list, with their objects in source order and their names for later `deps`.
export type CompileTasks = {
  tasks: List[MakeTask],
  objects: List[Path],
  deps: List[Str],
}

## The tasks that produce one linked output. `deps` ends with the link task.
export type CTarget = {
  tasks: List[MakeTask],
  objects: List[Path],
  deps: List[Str],
  output: Path,
}

## An executable linked from C sources.
export type CProgram = {
  cc: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  out: Path,
  libs: List[Path],
  ldflags: List[Str],
  deps: List[Str],
}

## A shared library linked from position-independent C objects.
export type CSharedLibrary = {
  cc: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  out: Path,
  soname: Str,
  ldflags: List[Str],
  deps: List[Str],
}

## An archive of position-independent C objects.
export type CStaticLibrary = {
  cc: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  out: Path,
  deps: List[Str],
}

## Sources compiled once with their own flags, which add to the program's, and shared by the targets that name the group. An empty `root` or `out_dir` takes the program's.
export type CSourceGroup = {
  name: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str],
}

## One executable linked from source groups and its own sources.
export type CExecutableTarget = {
  name: Str,
  groups: List[Str],
  sources: List[Path],
  libs: List[Path],
  ldflags: List[Str],
  out: Path,
  deps: List[Str],
}

## Several executables that share C and C++ source groups.
export type CMultiProgram = {
  cc: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  out_dir: Path,
  groups: List[CSourceGroup],
  targets: List[CExecutableTarget],
}

## The combined graph of a `CMultiProgram`, by group and by target name.
export type CMultiTarget = {
  tasks: List[MakeTask],
  groups: Map[CompileTasks],
  outputs: Map[Path],
  deps: List[Str],
}

pure has_path(path_value: Path) -> Bool {
  path_value != ""
}

pure stamp_path(out: Path) -> Path {
  fp"{out}.cmd"
}

pure depfile_path(out: Path) -> Path {
  fp"{out}.d"
}

## Task argv is `List[Any]` because it mixes `Str` flags with `Path` operands
## and lists are invariant. Words are validated here, once, as they become
## process text; any other value is a malformed task.
export pure argv_text(argv: List[Any]) -> Result[List[Str], Error] {
  [argv_word(arg)? for arg in argv]
}

pure argv_word(arg: Any) -> Result[Str] {
  match arg {
    word is Str => Ok(word)
    operand is Path => Ok(f"{operand}")
    else => Err(MakeError.InvalidTask("make task argv words must be Str or Path"))
  }
}

pure object_name_for_source(src: Path, ext: Str) -> Str {
  src.display()
    .replace("/", with: "_")
    .replace(".cxx", with: ext)
    .replace(".cpp", with: ext)
    .replace(".cc", with: ext)
    .replace(".c", with: ext)
    .replace(".S", with: ext)
    .replace(".s", with: ext)
}

pure object_path_for_source(src: Path, out_dir: Path, ext: Str) -> Path {
  fp"{out_dir}/{object_name_for_source(src, ext)}"
}

pure source_is_cxx(src: Path) -> Bool {
  src.ext == "cxx" or src.ext == "cpp" or src.ext == "cc"
}

pure source_path(root: Path, src: Path) -> Path {
  return src when root == "" or root == "."

  fp"{root}/{src}"
}

## The names of the tasks whose first output is in `outputs`.
export pure task_deps(tasks: List[MakeTask], outputs: List[Path]) -> List[Str] {
  var wanted = {[output.display()]: true for output in outputs}
  [task.name for task in tasks if ! task.outputs.is_empty() and (wanted.get(task.outputs[0].display()) ?? false)]
}

## The pkg-config executable and the search paths, sysroot and library path it runs with.
export type PkgConfigSettings = {
  pkg_config: Path,
  pkg_config_path: Str,
  pkg_config_libdir: Str,
  pkg_config_sysroot: Str,
  ld_library_path: Str,
}

proc pkg_config_words(
  pc: PkgConfigSettings,
  mode: Str,
  packages: List[Str],
) [process, env, error] -> Result[List[Str]] {
  let {pkg_config_path, pkg_config_libdir, pkg_config_sysroot, ld_library_path, ..} = pc
  let pkg_config = pc.pkg_config.display()
  let out = run.text LD_LIBRARY_PATH=$ld_library_path PKG_CONFIG=$pkg_config PKG_CONFIG_LIBDIR=$pkg_config_libdir \
    PKG_CONFIG_PATH=$pkg_config_path PKG_CONFIG_SYSROOT_DIR=$pkg_config_sysroot $pc.pkg_config $mode @packages
  out.words()
}

## Compiler and linker arguments returned by pkg-config.
export type PkgConfigFlags = {cflags: List[Str], libs: List[Str]}

## The words `pkg-config --cflags` and `--libs` print for `packages`.
export proc pkg_config_flags(pc: PkgConfigSettings, packages: List[Str]) [process, env, error] -> Result[PkgConfigFlags, Error] {
  {
    cflags: pkg_config_words(pc, "--cflags", packages)?,
    libs: pkg_config_words(pc, "--libs", packages)?,
  }
}

pure path_in_list(path_value: Path, paths: List[Path]) -> Bool {
  let text = path_value.display()

  for candidate in paths {
    return true when candidate.display() == text
  }

  false
}

## The files below `root` with one of `extensions`, relative to `root` and ordered by path.
export proc discover_sources(
  root: Path,
  extensions: List[Str],
  exclude: List[Path] = [],
) [fs, error] -> Result[List[Path], Error] {
  let source_root = path.absolute(root)?
  let sources = collect {
    for entry in fs.walk(source_root, gitignore: false)? |> sort-by .path {
      continue unless entry.kind == "file"
      continue unless entry.ext in extensions
      let rel = entry.path.relative_to(source_root)
      continue when path_in_list(rel, exclude)
      yield rel
    }
  }

  sources
}

## Copy a header tree into `dest_dir` with file mode 0644.
export proc install_header_tree(src_dir: Path, dest_dir: Path, exclude: List[Path] = []) [fs, error] -> Result[Unit, Error] {
  let source_root = path.absolute(src_dir)?
  dest_dir.mkdir()

  for entry in fs.walk(source_root, gitignore: false)? {
    let rel = entry.path.relative_to(source_root)
    continue when path_in_list(rel, exclude)
    let target = fp"{dest_dir}/{rel}"

    if entry.kind == "dir" {
      target.mkdir()
    } else {
      fs.install(entry.path, target, 0o644, parents: true, overwrite: true)
    }
  }
}

pure parse_jobs(value: Str, source: Str) -> Result[Int] {
  let parsed = value as Int

  if parsed <= 0 {
    return Err(MakeError.InvalidJobs(f"{source} must be a positive integer"))
  }

  parsed
}

pure makeflags_jobs(flags: Str, cpus: Int) -> Result[Int] {
  let words = flags.words()

  for index, word in words {
    if word.starts_with("-j") and word.count_chars() > 2 {
      return parse_jobs(word.replace("-j", with: ""), "MAKEFLAGS -j")?
    }

    if word == "-j" or word == "--jobs" {
      if index + 1 >= words.len() {
        return Err(MakeError.InvalidJobs(f"MAKEFLAGS {word} requires a job count"))
      }

      return parse_jobs(words[index + 1], f"MAKEFLAGS {word}")?
    }

    if word.starts_with("--jobs=") {
      return parse_jobs(word.replace("--jobs=", with: ""), "MAKEFLAGS --jobs")?
    }
  }

  cpus
}

## The job count from `MAKEFLAGS`, or the CPU count when it names none.
export proc jobs() [env, error] -> Result[Int, Error] {
  let value = e"MAKEFLAGS" ?? ""

  makeflags_jobs(value, cpu.count())?
}

## The process words `run_tasks` executes and stamps for a task.
export proc effective_task_argv(raw_argv: List[Any], _: Record) [error] -> Result[List[Str], Error] {
  argv_text(raw_argv)?
}

## The environment `run_tasks` executes and stamps for a task.
export proc effective_task_env(_: List[Any], task_env: Record) [error] -> Result[Record, Error] {
  task_env
}

pure check_confinement(tasks: List[MakeTask], confinement: Confinement?) -> Result[Unit, Error] {
  guard let {tasks: confined, ..} = confinement else { return Ok() }
  let names = set.from([task.name for task in tasks])
  for name in confined.keys() {
    if name not in names {
      return Err(MakeError.InvalidTask(f"confinement names the missing task '{name}'"))
    }
  }
}

proc check_tasks(tasks: List[MakeTask], jobs_count: Int) [error] {
  guard jobs_count > 0 else {
    return Err(MakeError.InvalidJobs("job count must be positive"))
  }

  check_task_graph(tasks)
}

pure check_task_graph(tasks: List[MakeTask]) -> Result[Unit, Error] {
  var names: Map[Bool] = {}
  var outputs: Map[Bool] = {}

  for task in tasks {
    if task.name == "" {
      return Err(MakeError.InvalidTask("make task name must not be empty"))
    }

    if names.get(task.name) ?? false {
      return Err(MakeError.DuplicateTask(f"duplicate make task '{task.name}'"))
    }

    if task.argv.is_empty() {
      return Err(MakeError.InvalidTask(f"make task '{task.name}' has empty argv"))
    }

    names[task.name] = true

    for output in task.outputs {
      let key = output.display()

      if key == "" {
        return Err(MakeError.InvalidTask(f"make task '{task.name}' has empty output path"))
      }

      if outputs.get(key) ?? false {
        return Err(MakeError.DuplicateOutput(f"duplicate make output '{key}'"))
      }

      outputs[key] = true
    }
  }

  for task in tasks {
    for dep in task.deps {
      guard names.get(dep) ?? false else {
        return Err(MakeError.MissingDependency(f"make task '{task.name}' depends on missing task '{dep}'"))
      }
    }
  }
}

## Validate and return the graph in input order without inspecting files or executing tasks.
export pure plan_tasks(tasks: List[MakeTask]) -> Result[List[MakeTask], Error] {
  check_task_graph(tasks)
  var dependents: Map[List[Str]] = {}
  var remaining: Map[Int] = {}
  var ready: List[Str] = []
  let no_dependents: List[Str] = []

  for task in tasks {
    remaining[task.name] = task.deps.len()
    if task.deps.is_empty() {
      ready += [task.name]
    }
    for dep in task.deps {
      dependents[dep] = (dependents.get(dep) ?? no_dependents).push(task.name)
    }
  }

  var index = 0
  while index < ready.len() {
    let name = ready[index]
    index += 1
    for dependent in dependents.get(name) ?? no_dependents {
      let count = (remaining.get(dependent) ?? 0) - 1
      remaining[dependent] = count
      if count == 0 {
        ready += [dependent]
      }
    }
  }

  if index != tasks.len() {
    return Err(MakeError.DependencyCycle("cycle in make task graph"))
  }

  tasks
}

pure dep_path(cwd: Path, dep: Str) -> Path {
  return fp"{dep}" when dep.starts_with("/")

  fp"{cwd}/{dep}"
}

proc depfile_inputs(depfile: Path, cwd: Path) -> Result[List[Path]] {
  guard depfile.exists() else {
    let deps = []
    return deps
  }

  let normalized = depfile.read_text()?.replace(
    """\\
""",
    with: " ",
  )

  let first = normalized.split("\n")[0]

  if ! (":" in first) {
    let deps = []
    return deps
  }

  let parts = first.split(":")
  let deps_text = parts[1]
  [dep_path(cwd, dep) for dep in deps_text.words() if dep != "\\"]
}

proc all_inputs(task: MakeTask) -> Result[List[Path]] {
  var inputs: List[Path] = task.inputs

  if has_path(task.depfile) {
    inputs += depfile_inputs(task.depfile, task.cwd)?
  }

  inputs
}

proc output_missing(task: MakeTask) -> Result[Bool] {
  for output in task.outputs {
    guard output.exists() else {
      return true
    }
  }

  false
}

proc oldest_output_mtime(outputs: List[Path]) -> Result[Int] {
  var oldest = fs.stat(outputs[0])?.mtime_ns

  for output in outputs {
    let modified = fs.stat(output)?.mtime_ns

    if modified < oldest {
      oldest = modified
    }
  }

  oldest
}

proc input_newer(task: MakeTask) -> Result[Bool] {
  return true when task.outputs.is_empty()

  let oldest_output = oldest_output_mtime(task.outputs)?

  for input in all_inputs(task)? {
    guard input.exists() else {
      return true
    }

    return true when fs.stat(input)?.mtime_ns > oldest_output
  }

  false
}

proc command_signature(task: MakeTask) [fs, env, error] -> Result[Str] {
  json.encode({
    argv: effective_task_argv(task.argv, task.env)?,
    cwd: task.cwd.display(),
    env: effective_task_env(task.argv, task.env)?,
  })?
}

proc stamp_changed(task: MakeTask) -> Result[Bool] {
  guard has_path(task.stamp) else {
    return false
  }

  return true unless task.stamp.exists()

  task.stamp.read_text()? != command_signature(task)?
}

proc should_run(task: MakeTask) -> Result[Bool] {
  return true when output_missing(task)

  return true when stamp_changed(task)

  return true when has_path(task.depfile) and ! task.depfile.exists()

  input_newer(task)?
}

pure dependencies_rebuilt(task: MakeTask, rebuilt: Set[Str]) -> Bool {
  for dep in task.deps {
    return true when dep in rebuilt
  }
  false
}

proc prepare_task_dirs(task: MakeTask) {
  for output in task.outputs {
    output.parent.mkdir()
  }

  if has_path(task.depfile) {
    task.depfile.parent.mkdir()
  }

  if has_path(task.stamp) {
    task.stamp.parent.mkdir()
  }
}

proc confined_argv(task: MakeTask, argv: List[Str], confinement: Confinement?) [error] -> Result[List[Str], Error] {
  guard let {xsh, runner, tasks} = confinement else { return argv }
  guard let access = tasks.get(task.name) else { return argv }
  let request = json.encode({
    task: task.name,
    read: [entry.display() for entry in task.inputs.extend(access.read)],
    write: [entry.display() for entry in [output.parent for output in task.outputs].extend(access.write)],
  })?
  [xsh.display(), runner.display(), "--", request, @argv]
}

proc spawn_task(task: MakeTask, confinement: Confinement?) [fs, process, env, error] -> Result[RunningTask] {
  prepare_task_dirs(task)

  if has_path(task.stamp) {
    task.stamp.remove()
  }

  for output in task.outputs {
    output.remove()
  }

  let task_argv = effective_task_argv(task.argv, task.env)?
  let task_env = effective_task_env(task.argv, task.env)?
  let argv = confined_argv(task, task_argv, confinement)?
  let handle = spawn process.command_argv(argv[0], argv, cwd: task.cwd, env: task_env)?
  {task: task, handle: handle}
}

# A dependent of a task that runs must run too, also when this build is killed in between and the next one finds the task complete.
proc forget_stamps(names: List[Str], tasks: Map[MakeTask]) {
  for name in names {
    let task = tasks.get(name)?
    if has_path(task.stamp) {
      task.stamp.remove()
    }
  }
}

# A task without a stamp has nothing to forget, so only the missing stamp of its dependency makes it run again.
pure all_stamped(names: List[Str], tasks: Map[MakeTask]) -> Result[Bool] {
  for name in names {
    return false unless has_path(tasks.get(name)?.stamp)
  }
  true
}

proc publish_stamp(task: MakeTask) [fs, env, error] -> Result[Unit, Error] {
  return Ok() when ! has_path(task.stamp) or output_missing(task)?

  match task.stamp.write_atomic(command_signature(task)?) {
    Ok(_) => {}
    Err(_) => {}
  }
}

pure completed_index_key(index: Int) -> Str {
  f"{index}"
}

proc remove_running_indices(running: List[RunningTask], completed_indices: Map[Bool]) -> List[RunningTask] {
  var index = 0

  let next = collect {
    for row in running {
      yield row unless completed_indices.get(completed_index_key(index)) ?? false

      index += 1
    }
  }

  next
}

proc cancel_running_uncompleted(running: List[RunningTask], completed_indices: Map[Bool]) {
  var index = 0

  for row in running {
    if ! (completed_indices.get(completed_index_key(index)) ?? false) {
      match row.handle.cancel() {
        Ok(_) => {}
        Err(_) => {}
      }
    }

    index += 1
  }
}

proc make_progress(message: Str) {
  if (e"XSH_MAKE_PROGRESS" ?? "") == "1" or (e"XSH_LINUX_KBUILD_PROGRESS" ?? "") == "1" {
    print $message
  }
}

proc emit_dynamic_state(
  event: Str,
  task_count: Int,
  completed_count: Int,
  ready_count: Int,
  running_count: Int,
  jobs_count: Int,
  peak_running: Int,
  idle_intervals: Int,
  task = "",
) {
  let task_suffix = if task == "" { "" } else { f" task={task}" }
  make_progress(
    f"xsh-make-dynamic-state event={event} tasks={task_count} completed={completed_count} ready={ready_count} running={running_count} slots={jobs_count} peak-running={peak_running} idle-intervals={idle_intervals}{task_suffix}",
  )
}

pure should_log_dynamic_progress(tasks_count: Int, event_count: Int, running_count: Int, jobs_count: Int) -> Bool {
  guard tasks_count > 100 else {
    return true
  }

  return true when event_count % 100 == 0

  running_count < jobs_count
}

## Run every task that is out of date, at most `jobs_count` at once. A failure cancels running peers. A task's stamp is removed before its command starts and written when the command has succeeded and every output exists, so a later run never trusts the output of a command that failed or was killed. A task that `confinement` names can use only its inputs, the directories of its outputs and the access listed for it, and no TCP. It needs Linux with Landlock ABI 6 and fails anywhere else. The stamp does not record confinement, so a finished task does not run again for it.
export proc run_tasks(tasks: List[MakeTask], jobs_count: Int, confinement: Confinement? = null) [fs, process, env, error] -> Result[Unit, Error] {
  check_tasks(tasks, jobs_count)
  check_confinement(tasks, confinement)?
  var task_by_name: Map[MakeTask] = {}
  var dependents: Map[List[Str]] = {}
  var remaining_deps: Map[Int] = {}
  var ready = []
  var ready_index = 0
  var done: Set[Str] = set.empty()
  var rebuilt: Set[Str] = set.empty()
  var scheduled: Map[Bool] = {}
  var running: List[RunningTask] = []
  var pending_stamps: List[RunningTask] = []
  let no_dependents = []
  var done_count = 0
  var spawn_count = 0
  var skip_count = 0
  var peak_running = 0
  var idle_intervals = 0

  for task in tasks {
    task_by_name[task.name] = task
    remaining_deps[task.name] = task.deps.len()

    if task.deps.is_empty() {
      ready += [task.name]
    }

    for dep in task.deps {
      dependents[dep] = (dependents.get(dep) ?? no_dependents).push(task.name)
    }
  }

  make_progress(f"xsh-make-dynamic-start tasks {tasks.len()} jobs {jobs_count}")

  while done_count < tasks.len() {
    while running.len() < jobs_count and ready_index < ready.len() {
      let task_name = ready[ready_index]
      ready_index += 1

      if ! (scheduled.get(task_name) ?? false) {
        let task = task_by_name.get(task_name)?
        scheduled[task.name] = true

        if dependencies_rebuilt(task, rebuilt) or should_run(task) {
          forget_stamps(dependents.get(task.name) ?? no_dependents, task_by_name)?
          running += [spawn_task(task, confinement)?]
          spawn_count += 1
          if running.len() > peak_running {
            peak_running = running.len()
          }

          if should_log_dynamic_progress(tasks.len(), spawn_count, running.len(), jobs_count) {
            emit_dynamic_state(
              "spawn",
              tasks.len(),
              done_count,
              ready.len() - ready_index,
              running.len(),
              jobs_count,
              peak_running,
              idle_intervals,
              task.name,
            )
          }
        } else {
          done = done.add(task.name)
          done_count += 1
          skip_count += 1

          if should_log_dynamic_progress(tasks.len(), skip_count, running.len(), jobs_count) {
            emit_dynamic_state(
              "skip",
              tasks.len(),
              done_count,
              ready.len() - ready_index,
              running.len(),
              jobs_count,
              peak_running,
              idle_intervals,
              task.name,
            )
          }

          for dependent in dependents.get(task.name) ?? no_dependents {
            let remaining = (remaining_deps.get(dependent) ?? 0) - 1
            remaining_deps[dependent] = remaining

            if remaining == 0 {
              ready += [dependent]
            }
          }
        }
      }
    }

    break when done_count >= tasks.len()

    if running.is_empty() {
      return Err(MakeError.DependencyCycle("cycle in make task graph"))
    }

    let wait_is_idle = running.len() < jobs_count and ready_index >= ready.len()
    emit_dynamic_state(
      "wait",
      tasks.len(),
      done_count,
      ready.len() - ready_index,
      running.len(),
      jobs_count,
      peak_running,
      idle_intervals,
    )

    let completed_rows = process.wait_ready([row.handle for row in running])?
    if wait_is_idle {
      idle_intervals += 1
    }

    var completed_indices: Map[Bool] = {}
    let completed_tasks: List[RunningTask] = collect {
      for completed in completed_rows {
        let completed_index = completed.index
        let row = running[completed_index]
        completed_indices[completed_index_key(completed_index)] = true

        if ! completed.status.ok {
          cancel_running_uncompleted(running, completed_indices)
          return Err(MakeError.CommandFailed(f"make task '{row.task.name}' failed"))
        }

        yield row
      }
    }

    running = remove_running_indices(running, completed_indices)

    for row in completed_tasks {
      if all_stamped(dependents.get(row.task.name) ?? no_dependents, task_by_name)? {
        publish_stamp(row.task)?
      } else {
        pending_stamps += [row]
      }
      rebuilt = rebuilt.add(row.task.name)
      done = done.add(row.task.name)
      done_count += 1

      for dependent in dependents.get(row.task.name) ?? no_dependents {
        let remaining = (remaining_deps.get(dependent) ?? 0) - 1
        remaining_deps[dependent] = remaining

        if remaining == 0 {
          ready += [dependent]
        }
      }

      while running.len() < jobs_count and ready_index < ready.len() {
        let task_name = ready[ready_index]
        ready_index += 1

        if ! (scheduled.get(task_name) ?? false) {
          let task = task_by_name.get(task_name)?
          scheduled[task.name] = true

          if dependencies_rebuilt(task, rebuilt) or should_run(task) {
            forget_stamps(dependents.get(task.name) ?? no_dependents, task_by_name)?
            running += [spawn_task(task, confinement)?]
            spawn_count += 1
            if running.len() > peak_running {
              peak_running = running.len()
            }

            if should_log_dynamic_progress(tasks.len(), spawn_count, running.len(), jobs_count) {
              emit_dynamic_state(
                "spawn",
                tasks.len(),
                done_count,
                ready.len() - ready_index,
                running.len(),
                jobs_count,
                peak_running,
                idle_intervals,
                task.name,
              )
            }
          } else {
            done = done.add(task.name)
            done_count += 1
            skip_count += 1

            if should_log_dynamic_progress(tasks.len(), skip_count, running.len(), jobs_count) {
              emit_dynamic_state(
                "skip",
                tasks.len(),
                done_count,
                ready.len() - ready_index,
                running.len(),
                jobs_count,
                peak_running,
                idle_intervals,
                task.name,
              )
            }

            for dependent in dependents.get(task.name) ?? no_dependents {
              let remaining = (remaining_deps.get(dependent) ?? 0) - 1
              remaining_deps[dependent] = remaining

              if remaining == 0 {
                ready += [dependent]
              }
            }
          }
        }
      }
    }

    if should_log_dynamic_progress(tasks.len(), done_count, running.len(), jobs_count) {
      emit_dynamic_state(
        "complete",
        tasks.len(),
        done_count,
        ready.len() - ready_index,
        running.len(),
        jobs_count,
        peak_running,
        idle_intervals,
      )
    }
  }

  emit_dynamic_state(
    "summary",
    tasks.len(),
    done_count,
    ready.len() - ready_index,
    running.len(),
    jobs_count,
    peak_running,
    idle_intervals,
  )

  for row in pending_stamps {
    publish_stamp(row.task)?
  }
}

## Compile one C source to a position-independent object.
export proc compile_lo_task(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  src: Path,
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let depfile = depfile_path(out)
  var argv: List[Union[Str, Path]] = [toolchain, "-target", triple, "-c", "-fPIC", "-DPIC"]
  argv = [@argv, @cflags, @defs, @includes]
  argv += [src, "-o", out, "-MMD", "-MP", "-MF", depfile]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: [
      src,
    ],
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: depfile,
    stamp: stamp_path(out),
  }
}

## Compile C sources to position-independent `.lo` objects in `out_dir`.
export proc compile_lo_tasks(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str] = [],
) [] -> CompileTasks {
  var tasks = []
  var objects = []

  for src in sources {
    let out = object_path_for_source(src, out_dir, ".lo")
    let task = compile_lo_task(toolchain, triple, cflags, defs, includes, source_path(root, src), out, deps)
    tasks += [task]
    objects += [out]
  }

  {tasks, objects, deps: [task.name for task in tasks]}
}

## Assemble one source to a position-independent object, without a depfile.
export proc compile_asm_lo_task(
  toolchain: Path,
  triple: Str,
  includes: List[Str],
  src: Path,
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  var argv: List[Union[Str, Path]] = [toolchain, "-target", triple, "-c", "-fPIC", "-DPIC", "-Wa,--noexecstack"]
  argv = [@argv, @includes, src, "-o", out]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: [
      src,
    ],
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: p"",
    stamp: stamp_path(out),
  }
}

## Assemble sources to position-independent `.lo` objects in `out_dir`.
export proc compile_asm_lo_tasks(
  toolchain: Path,
  triple: Str,
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str] = [],
) [] -> CompileTasks {
  var tasks = []
  var objects = []

  for src in sources {
    let out = object_path_for_source(src, out_dir, ".lo")
    let task = compile_asm_lo_task(toolchain, triple, includes, source_path(root, src), out, deps)
    tasks += [task]
    objects += [out]
  }

  {tasks, objects, deps: [task.name for task in tasks]}
}

## Compile one C++ source with `c++` from `PATH`.
export proc compile_cxx_task(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  src: Path,
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let _ = toolchain
  let depfile = depfile_path(out)
  var argv: List[Union[Str, Path]] = ["c++", "-target", triple, "-c"]
  argv = [@argv, @cflags, @defs, @includes]
  argv += [src, "-o", out, "-MMD", "-MP", "-MF", depfile]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: [
      src,
    ],
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: depfile,
    stamp: stamp_path(out),
  }
}

## Compile C++ sources to `.o` objects in `out_dir`.
export proc compile_cxx_tasks(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str] = [],
) [] -> CompileTasks {
  var tasks = []
  var objects = []

  for src in sources {
    let out = object_path_for_source(src, out_dir, ".o")
    let task = compile_cxx_task(toolchain, triple, cflags, defs, includes, source_path(root, src), out, deps)
    tasks += [task]
    objects += [out]
  }

  {tasks, objects, deps: [task.name for task in tasks]}
}

## Compile one C source to an object.
export proc compile_c_task(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  src: Path,
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let depfile = depfile_path(out)
  var argv: List[Union[Str, Path]] = [toolchain, "-target", triple, "-c"]
  argv = [@argv, @cflags, @defs, @includes]
  argv += [src, "-o", out, "-MMD", "-MP", "-MF", depfile]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: [
      src,
    ],
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: depfile,
    stamp: stamp_path(out),
  }
}

## Compile C sources to `.o` objects in `out_dir`.
export proc compile_c_tasks(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str] = [],
) [] -> CompileTasks {
  var tasks = []
  var objects = []

  for src in sources {
    let out = object_path_for_source(src, out_dir, ".o")
    let task = compile_c_task(toolchain, triple, cflags, defs, includes, source_path(root, src), out, deps)
    tasks += [task]
    objects += [out]
  }

  {tasks, objects, deps: [task.name for task in tasks]}
}

## Compile C and C++ sources, choosing the compiler by extension.
export proc compile_mixed_tasks(
  toolchain: Path,
  triple: Str,
  cflags: List[Str],
  defs: List[Str],
  includes: List[Str],
  root: Path,
  sources: List[Path],
  out_dir: Path,
  deps: List[Str] = [],
) [] -> CompileTasks {
  var tasks = []
  var objects = []

  for src in sources {
    let out = object_path_for_source(src, out_dir, ".o")

    let task = if source_is_cxx(src) {
      compile_cxx_task(toolchain, triple, cflags, defs, includes, source_path(root, src), out, deps)
    } else {
      compile_c_task(toolchain, triple, cflags, defs, includes, source_path(root, src), out, deps)
    }

    tasks += [task]
    objects += [out]
  }

  {tasks, objects, deps: [task.name for task in tasks]}
}

## The graph of one executable.
export proc c_program(spec: CProgram) [] -> CTarget {
  let compiled = compile_c_tasks(
    spec.cc,
    spec.triple,
    spec.cflags,
    spec.defs,
    spec.includes,
    spec.root,
    spec.sources,
    spec.out_dir,
    spec.deps,
  )

  let link = link_executable_task(
    spec.cc,
    spec.triple,
    compiled.objects,
    spec.libs,
    spec.ldflags,
    spec.out,
    compiled.deps,
  )

  {
    tasks: compiled.tasks.push(link),
    objects: compiled.objects,
    deps: compiled.deps.push(link.name),
    output: spec.out,
  }
}

## The graph of one shared library.
export proc c_shared_library(spec: CSharedLibrary) [] -> CTarget {
  let compiled = compile_lo_tasks(
    spec.cc,
    spec.triple,
    spec.cflags,
    spec.defs,
    spec.includes,
    spec.root,
    spec.sources,
    spec.out_dir,
    spec.deps,
  )

  let link = link_shared_task(
    spec.cc,
    spec.triple,
    compiled.objects,
    spec.soname,
    spec.ldflags,
    spec.out,
    compiled.deps,
  )

  {
    tasks: compiled.tasks.push(link),
    objects: compiled.objects,
    deps: compiled.deps.push(link.name),
    output: spec.out,
  }
}

## The graph of one static library.
export proc c_static_library(spec: CStaticLibrary) [] -> CTarget {
  let compiled = compile_lo_tasks(
    spec.cc,
    spec.triple,
    spec.cflags,
    spec.defs,
    spec.includes,
    spec.root,
    spec.sources,
    spec.out_dir,
    spec.deps,
  )

  let archive_task = link_archive_task(spec.cc, compiled.objects, spec.out, compiled.deps)

  {
    tasks: compiled.tasks.push(archive_task),
    objects: compiled.objects,
    deps: compiled.deps.push(archive_task.name),
    output: spec.out,
  }
}

## The graph of several executables. A target that links any C++ object links with `c++`.
export proc c_multi_program(spec: CMultiProgram) [] -> Result[CMultiTarget, Error] {
  var tasks = []
  var groups: Map[CompileTasks] = {}
  var cxx_groups: Map[Bool] = {}
  var outputs: Map[Path] = {}
  var deps = []

  for source_group in spec.groups {
    if source_group.name in groups {
      return Err(MakeError.DuplicateTask(f"duplicate source group '{source_group.name}'"))
    }

    let cflags = spec.cflags.extend(source_group.cflags)
    let defs = spec.defs.extend(source_group.defs)
    let includes = spec.includes.extend(source_group.includes)
    let root = if source_group.root == "" { spec.root } else { source_group.root }

    let out_dir = if source_group.out_dir == "" {
      fp"{spec.out_dir}/{source_group.name}"
    } else {
      source_group.out_dir
    }

    let compiled = compile_mixed_tasks(
      spec.cc,
      spec.triple,
      cflags,
      defs,
      includes,
      root,
      source_group.sources,
      out_dir,
      source_group.deps,
    )

    tasks += compiled.tasks
    groups[source_group.name] = compiled
    cxx_groups[source_group.name] = true in [source_is_cxx(src) for src in source_group.sources]
  }

  for target in spec.targets {
    var objects = []
    var target_deps: List[Str] = target.deps
    var needs_cxx_link = true in [source_is_cxx(src) for src in target.sources]

    for group_name in target.groups {
      guard group_name in groups else {
        return Err(
          MakeError.MissingDependency(
            f"target '{target.name}' references missing source group '{group_name}'",
          ),
        )
      }

      let compiled: CompileTasks = groups.get(group_name) ?? {tasks: [], objects: [], deps: []}
      objects += compiled.objects
      target_deps += compiled.deps
      needs_cxx_link = needs_cxx_link or (cxx_groups.get(group_name) ?? false)
    }

    if ! target.sources.is_empty() {
      let target_compile = compile_mixed_tasks(
        spec.cc,
        spec.triple,
        spec.cflags,
        spec.defs,
        spec.includes,
        spec.root,
        target.sources,
        fp"{spec.out_dir}/{target.name}",
      )

      tasks += target_compile.tasks
      objects += target_compile.objects
      target_deps += target_compile.deps
    }

    let link = if needs_cxx_link {
      link_executable_cxx_task(spec.cc, spec.triple, objects, target.libs, target.ldflags, target.out, target_deps)
    } else {
      link_executable_task(spec.cc, spec.triple, objects, target.libs, target.ldflags, target.out, target_deps)
    }

    tasks += [link]
    outputs[target.name] = target.out
    deps += [link.name]
  }

  {tasks, groups, outputs, deps}
}

## Link objects into a shared library with `cc` from `PATH`.
export proc link_shared_task(
  toolchain: Path,
  triple: Str,
  objs: List[Path],
  soname: Str,
  ldflags: List[Str],
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let _ = toolchain
  var argv: List[Union[Str, Path]] = ["cc", "-target", triple, "-shared", f"-Wl,-soname,{soname}"]
  argv = [@argv, @ldflags, @objs, "-o", out]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: objs,
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: p"",
    stamp: stamp_path(out),
  }
}

## Link objects into an executable with `c++` from `PATH`.
export proc link_executable_cxx_task(
  toolchain: Path,
  triple: Str,
  objs: List[Path],
  libs: List[Path],
  ldflags: List[Str],
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let _ = toolchain
  var argv: List[Union[Str, Path]] = ["c++", "-target", triple]
  argv = [@argv, @objs, @libs, @ldflags, "-o", out]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: objs.extend(libs),
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: p"",
    stamp: stamp_path(out),
  }
}

## Link objects into an executable with `cc` from `PATH`.
export proc link_executable_task(
  toolchain: Path,
  triple: Str,
  objs: List[Path],
  libs: List[Path],
  ldflags: List[Str],
  out: Path,
  deps: List[Str] = [],
) [] -> MakeTask {
  let _ = toolchain
  var argv: List[Union[Str, Path]] = ["cc", "-target", triple]
  argv = [@argv, @objs, @libs, @ldflags, "-o", out]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: objs.extend(libs),
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: p"",
    stamp: stamp_path(out),
  }
}

## Archive objects with `ar` from `PATH`.
export proc link_archive_task(toolchain: Path, objs: List[Path], out: Path, deps: List[Str] = []) [] -> MakeTask {
  let _ = toolchain
  var argv: List[Union[Str, Path]] = ["ar", "rcs", out]
  argv = [@argv, @objs]

  {
    name: out.display(),
    outputs: [
      out,
    ],
    inputs: objs,
    deps: deps,
    argv: [@argv],
    cwd: p".",
    env: {},
    depfile: p"",
    stamp: stamp_path(out),
  }
}
