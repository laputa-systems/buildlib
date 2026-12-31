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

## One command with its declared inputs and outputs. An empty `depfile` or `stamp` path means the task has none; a stamp records argv, cwd and env, and the declared access of a confined task, so a change to any of them reruns the task.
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

type EarlySignal = {name: Str, handle: ProcessHandle}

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

# Everything a confined task may reach by its declaration, by name. An output cannot be allowed before it exists, so its directory is.
pure confined_access(tasks: Map[MakeTask], confinement: Confinement?) -> Result[Map[TaskAccess], Error] {
  var accesses: Map[TaskAccess] = {}
  guard confinement != null else { return accesses }
  for entry in confinement.tasks {
    if entry.key not in tasks {
      return Err(MakeError.InvalidTask(f"confinement names the missing task '{entry.key}'"))
    }
    let task = tasks.get(entry.key)?
    accesses[entry.key] = {
      read: task.inputs.extend(entry.value.read),
      write: [output.parent for output in task.outputs].extend(entry.value.write),
    }
  }
  accesses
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

# What the depfile lists, or null when it is missing or has no rule: a crash can leave it empty beside a complete stamp.
proc depfile_inputs(depfile: Path, cwd: Path) -> Result[List[Path]?] {
  return null unless depfile.exists()

  let normalized = depfile.read_text()?.replace(
    """\\
""",
    with: " ",
  )

  let first = normalized.split("\n")[0]

  return null unless ":" in first

  let parts = first.split(":")
  let deps_text = parts[1]
  [dep_path(cwd, dep) for dep in deps_text.words() if dep != "\\"]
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

  let listed = if has_path(task.depfile) { depfile_inputs(task.depfile, task.cwd)? } else { [] }
  return true when listed == null
  let oldest_output = oldest_output_mtime(task.outputs)?

  for input in [@task.inputs, @listed] {
    guard input.exists() else {
      return true
    }

    return true when fs.stat(input)?.mtime_ns > oldest_output
  }

  false
}

proc command_signature(task: MakeTask, access: TaskAccess?) [fs, env, error] -> Result[Str] {
  let command = {
    argv: effective_task_argv(task.argv, task.env)?,
    cwd: task.cwd.display(),
    env: effective_task_env(task.argv, task.env)?,
  }
  return json.encode(command)? when access == null
  json.encode({
    ...command,
    access: {read: [entry.display() for entry in access.read], write: [entry.display() for entry in access.write]},
  })?
}

proc stamp_changed(task: MakeTask, access: TaskAccess?) -> Result[Bool] {
  guard has_path(task.stamp) else {
    return false
  }

  return true unless task.stamp.exists()

  task.stamp.read_bytes()? != bytes.from_text(command_signature(task, access)?)
}

proc should_run(task: MakeTask, access: TaskAccess?) -> Result[Bool] {
  return true when output_missing(task)

  return true when stamp_changed(task, access)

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

# The runner starts in the directory of the task, where a relative path would name another file.
proc confined_argv(task: MakeTask, argv: List[Str], confinement: Confinement, access: TaskAccess, fifos: List[Path]) -> Result[List[Str]] {
  let request = json.encode({
    task: task.name,
    read: [path.absolute(entry)?.display() for entry in access.read],
    write: [path.absolute(entry)?.display() for entry in access.write.extend(fifos)],
  })?
  [path.absolute(confinement.xsh)?.display(), path.absolute(confinement.runner)?.display(), "--", request, @argv]
}

proc spawn_task(task: MakeTask, confinement: Confinement?, access: TaskAccess?, fifos: List[Path]) [fs, process, env, error] -> Result[RunningTask] {
  prepare_task_dirs(task)

  if has_path(task.stamp) {
    task.stamp.remove()
  }

  for output in task.outputs {
    output.remove()
  }

  let task_argv = effective_task_argv(task.argv, task.env)?
  let task_env = effective_task_env(task.argv, task.env)?
  let argv = if confinement != null and access != null {
    confined_argv(task, task_argv, confinement, access, fifos)?
  } else {
    task_argv
  }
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

# The stamp is not synchronized: a stamp that is cut short differs from the signature, and nothing synchronizes the outputs it vouches for.
proc publish_stamp(task: MakeTask, access: TaskAccess?) [fs, env, error] -> Result[Unit, Error] {
  return Ok() when ! has_path(task.stamp) or output_missing(task)?

  match task.stamp.write(command_signature(task, access)?) {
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

# How many tasks the longest chain of dependents has, the task itself included. A task that leads into a cycle has none.
pure chain_lengths(tasks: List[MakeTask], dependents: Map[List[Str]]) -> Map[Int] {
  let no_names: List[Str] = []
  var deps: Map[List[Str]] = {}
  var waiting: Map[Int] = {}
  var ordered: List[Str] = []
  for task in tasks {
    let count = (dependents.get(task.name) ?? no_names).len()
    deps[task.name] = task.deps
    waiting[task.name] = count
    if count == 0 {
      ordered += [task.name]
    }
  }

  var lengths: Map[Int] = {}
  var index = 0
  while index < ordered.len() {
    let name = ordered[index]
    index += 1
    var longest = 0
    for dependent in dependents.get(name) ?? no_names {
      let length = lengths.get(dependent) ?? 0
      if length > longest {
        longest = length
      }
    }
    lengths[name] = longest + 1
    for dep in deps.get(name) ?? no_names {
      let count = (waiting.get(dep) ?? 0) - 1
      waiting[dep] = count
      if count == 0 {
        ordered += [dep]
      }
    }
  }
  lengths
}

proc put_tokens(pool: Path, count: Int) {
  pool.write("+".repeat(count)?) when count > 0
}

# Ends when it has read one byte. A blocked reader waits in the kernel's queue behind earlier ones. A poll for a token would lose every one to the compiler threads that already wait.
proc read_byte(fifo: Path) [process, error] -> Result[ProcessHandle, Error] {
  spawn process.command_argv("dd", ["dd", f"if={fifo}", "of=/dev/null", "bs=1", "count=1"], stderr: p"/dev/null")?
}

## The FIFO that the command of a task with `stamp` writes one byte to when its early output is complete. It exists while a task started by `run_tasks` may wait for it.
export pure early_signal(stamp: Path) -> Path {
  fp"{stamp}.early"
}

proc open_signal(task: MakeTask) -> Result[EarlySignal, Error] {
  let fifo = early_signal(task.stamp)
  fifo.parent.mkdir()
  fifo.remove()
  fs.mkfifo(fifo, 0o600)
  {name: task.name, handle: read_byte(fifo)?}
}

pure check_early(tasks: Map[MakeTask], early: Map[List[Str]]) -> Result[Unit, Error] {
  for entry in early {
    if entry.key not in tasks {
      return Err(MakeError.InvalidTask(f"no make task '{entry.key}' to start early"))
    }
    let task = tasks.get(entry.key)?
    for dep in entry.value {
      if dep not in task.deps {
        return Err(MakeError.InvalidTask(f"make task '{task.name}' does not depend on '{dep}'"))
      }
      if ! has_path(tasks.get(dep)?.stamp) {
        return Err(MakeError.InvalidTask(f"make task '{dep}' has an early output but no stamp"))
      }
    }
  }
}

proc unanswered(requests: List[ProcessHandle], arrived: Map[Bool]) -> List[ProcessHandle] {
  collect {
    for index, request in requests {
      yield request unless arrived.get(completed_index_key(index)) ?? false
    }
  }
}

# A request may take its token just before it is stopped, and that token would be lost. So each one gets a token and hands it back.
proc return_tokens(pool: Path, held: Int, requests: List[ProcessHandle]) [fs, process, error] -> Result[Unit, Error] {
  put_tokens(pool, held)?
  var waiting = requests
  while ! waiting.is_empty() {
    var arrived: Map[Bool] = {}
    for row in process.wait_ready(waiting)? {
      arrived[completed_index_key(row.index)] = true
    }
    put_tokens(pool, arrived.len())?
    waiting = unanswered(waiting, arrived)
  }
}

## Whether `run_tasks` without `confinement` would run any of these tasks, which it must accept. They are not checked here.
export proc out_of_date(tasks: List[MakeTask]) [fs, env, error] -> Result[Bool, Error] {
  for task in tasks {
    return true when should_run(task, null)?
  }
  false
}

## Run every task that is out of date, at most `jobs_count` at once. Of the tasks that can start, the one with the longest chain of dependents goes first; equal ones start in the order they became ready. A failure cancels running peers. A task's stamp is removed before its command starts and written when the task is finished and every output exists, so a later run never trusts the output of a command that failed or was killed.
##
## `pool` is a FIFO with one byte for each job the build may run, as GNU Make's jobserver uses it; the caller keeps it open for reading and writing. Each running task holds one of its tokens, and the tools a task starts can share the rest. The token of a finished task goes to the next task that can start before anything else gets it. The pool has all its tokens again when this returns, also after a failed task, except those that a cancelled task's own tools had taken.
##
## `early` names, for a task, those of its `deps` whose early output is enough for it to start. Such a dependency needs a stamp. Its command writes one byte to the `early_signal` FIFO of that stamp when the early output is complete; without that byte the task starts when the dependency has ended. A task is finished when its command has ended and every task it started early on is finished. Tasks that depend on all of it wait for that, and so does its stamp. Its `inputs` must not list what such a dependency writes later.
##
## A task that `confinement` names can use only its inputs, the directories of its outputs and the access listed for it, and no TCP. It can also open `pool` and, when a task starts early on it, its `early_signal` FIFO. It needs Linux with Landlock ABI 6 and fails anywhere else. Its stamp records the access, so it runs again when the access changes and when it starts or stops being confined.
##
## `finished` is an existing file. The name of each task is added to it as a line of its own as soon as the task is finished or found up to date, so that another process can use the outputs while the rest still runs. A failure to write it ends the run like a failed task.
export proc run_tasks(tasks: List[MakeTask], jobs_count: Int, pool: Path? = null, early: Map[List[Str]] = {}, confinement: Confinement? = null, finished: Path? = null) [fs, process, env, error] -> Result[Unit, Error] {
  check_tasks(tasks, jobs_count)
  let no_names: List[Str] = []
  var task_by_name: Map[MakeTask] = {}
  var dependents: Map[List[Str]] = {}
  var remaining_deps: Map[Int] = {}
  var open_steps: Map[Int] = {}
  var signalling: Set[Str] = set.empty()
  var ready: List[List[Str]] = [[] for _ in range(tasks.len() + 1)]
  var started = [0 for _ in range(tasks.len() + 1)]
  var ready_count = 0
  var longest = 0
  # Each entry of `released` is one dependency less to wait for before the task starts, each of `ended` one step less before it is finished.
  var released = [task.name for task in tasks]
  var ended: List[Str] = []
  var ended_index = 0
  var signalled: Set[Str] = set.empty()
  var rebuilt: Set[Str] = set.empty()
  var running: List[RunningTask] = []
  var signals: List[EarlySignal] = []
  var pending_stamps: List[MakeTask] = []
  var done_count = 0
  var spawn_count = 0
  var skip_count = 0
  var peak_running = 0
  var idle_intervals = 0
  var held = if pool == null { jobs_count } else { 0 }
  var requests: List[ProcessHandle] = []
  errdefer {
    if pool != null {
      put_tokens(pool, held)?
    }
  }

  for task in tasks {
    let enough = early.get(task.name) ?? no_names
    task_by_name[task.name] = task
    remaining_deps[task.name] = task.deps.len() + 1
    var steps = 1

    for dep in task.deps {
      dependents[dep] = (dependents.get(dep) ?? no_names).push(task.name)
      if dep in enough {
        signalling = signalling.add(dep)
        steps += 1
      }
    }
    open_steps[task.name] = steps
  }
  check_early(task_by_name, early)
  let accesses = confined_access(task_by_name, confinement)?
  let news: FsFile? = if finished == null { null } else { fs.open_file(finished)? }

  let chain = chain_lengths(tasks, dependents)
  make_progress(f"xsh-make-dynamic-start tasks {tasks.len()} jobs {jobs_count}")

  while true {
    while ended_index < ended.len() {
      let name = ended[ended_index]
      ended_index += 1
      let open = (open_steps.get(name) ?? 0) - 1
      open_steps[name] = open
      continue when open > 0

      done_count += 1
      if news != null {
        news.write_at(news.size()?, f"{name}\n")?
      }
      let waiting = dependents.get(name) ?? no_names
      if name in rebuilt {
        let task = task_by_name.get(name)?
        if all_stamped(waiting, task_by_name)? {
          publish_stamp(task, accesses.get(name) ?? null)?
        } else {
          pending_stamps += [task]
        }
      }
      for dependent in waiting {
        let began_early = name in (early.get(dependent) ?? no_names)
        if began_early {
          ended += [dependent]
        }
        if ! (began_early and name in signalled) {
          released += [dependent]
        }
      }
    }

    for name in released {
      let remaining = (remaining_deps.get(name) ?? 0) - 1
      remaining_deps[name] = remaining

      if remaining == 0 {
        let length = chain.get(name) ?? 0
        ready[length] += [name]
        ready_count += 1
        if length > longest {
          longest = length
        }
      }
    }
    released = []

    if running.len() < held and ready_count > 0 {
      while started[longest] == ready[longest].len() {
        longest -= 1
      }
      let task = task_by_name.get(ready[longest][started[longest]])?
      started[longest] += 1
      ready_count -= 1

      let access = accesses.get(task.name) ?? null
      let runs = dependencies_rebuilt(task, rebuilt) or should_run(task, access)?
      if runs {
        forget_stamps(dependents.get(task.name) ?? no_names, task_by_name)?
        var fifos: List[Path] = if pool == null { [] } else { [pool] }
        if task.name in signalling {
          signals += [open_signal(task)?]
          fifos += [early_signal(task.stamp)]
        }
        running += [spawn_task(task, confinement, access, fifos)?]
        spawn_count += 1
        if running.len() > peak_running {
          peak_running = running.len()
        }
      } else {
        ended += [task.name]
        skip_count += 1
      }

      if should_log_dynamic_progress(tasks.len(), if runs { spawn_count } else { skip_count }, running.len(), jobs_count) {
        emit_dynamic_state(
          if runs { "spawn" } else { "skip" },
          tasks.len(),
          done_count,
          ready_count,
          running.len(),
          jobs_count,
          peak_running,
          idle_intervals,
          task.name,
        )
      }
      continue
    }

    break when done_count == tasks.len()

    if running.is_empty() and ready_count == 0 {
      return Err(MakeError.DependencyCycle("cycle in make task graph"))
    }

    let wait_is_idle = running.len() < jobs_count and ready_count == 0
    emit_dynamic_state(
      "wait",
      tasks.len(),
      done_count,
      ready_count,
      running.len(),
      jobs_count,
      peak_running,
      idle_intervals,
    )

    if pool != null {
      let surplus = held - running.len()
      put_tokens(pool, surplus)?
      held -= surplus
      while requests.len() < ready_count and held + requests.len() < jobs_count {
        requests += [read_byte(pool)?]
      }
    }

    let completed_rows = process.wait_ready([@[row.handle for row in running], @[row.handle for row in signals], @requests])?
    if wait_is_idle {
      idle_intervals += 1
    }

    var completed_indices: Map[Bool] = {}
    var arrived: Map[Bool] = {}
    var closed: Set[Str] = set.empty()
    for completed in completed_rows {
      let signal_index = completed.index - running.len()
      let request_index = signal_index - signals.len()
      continue when signal_index < 0

      if request_index >= 0 {
        return Err(MakeError.CommandFailed("waiting for a jobserver token failed")) unless completed.status.ok
        arrived[completed_index_key(request_index)] = true
        continue
      }
      let name = signals[signal_index].name
      return Err(MakeError.CommandFailed(f"waiting for the early output of make task '{name}' failed")) unless completed.status.ok
      closed = closed.add(name)
      signalled = signalled.add(name)
      rebuilt = rebuilt.add(name)
      for dependent in dependents.get(name) ?? no_names {
        if name in (early.get(dependent) ?? no_names) {
          released += [dependent]
        }
      }
    }
    held += arrived.len()
    requests = unanswered(requests, arrived)

    for completed in completed_rows {
      continue when completed.index >= running.len()
      completed_indices[completed_index_key(completed.index)] = true
      let name = running[completed.index].task.name

      if ! completed.status.ok {
        cancel_running_uncompleted(running, completed_indices)
        if pool != null {
          return_tokens(pool, held, requests)?
          held = 0
        }
        return Err(MakeError.CommandFailed(f"make task '{name}' failed"))
      }

      rebuilt = rebuilt.add(name)
      ended += [name]
      if name in signalling {
        early_signal(running[completed.index].task.stamp).remove()
        for signal in signals {
          if signal.name == name and name not in closed {
            signal.handle.cancel()
            closed = closed.add(name)
          }
        }
      }
    }
    signals = [signal for signal in signals if signal.name not in closed]
    running = remove_running_indices(running, completed_indices)

    if should_log_dynamic_progress(tasks.len(), done_count, running.len(), jobs_count) {
      emit_dynamic_state(
        "complete",
        tasks.len(),
        done_count,
        ready_count,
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
    ready_count,
    running.len(),
    jobs_count,
    peak_running,
    idle_intervals,
  )

  if pool != null {
    return_tokens(pool, held, requests)?
    held = 0
  }

  for task in pending_stamps {
    publish_stamp(task, accesses.get(task.name) ?? null)?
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
