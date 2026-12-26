##! Compare Buildlib's native tests and commands under the pinned XSH and the experimental ZXSH.
##!
##! Each runtime works in its own clone of HEAD with its own home, so neither sees the other's files and
##! no command is run again on the other runtime after a failure.

const USAGE = "usage: compare_zxsh.xsh XSH XSHT ZXSH ZXSHT"
const SUITES = ["src/buildlib/xsh", "tests/xsh"]
const LIBRARY = "src/buildlib/xsh"
const LOCK = ".github/tools.lock.json"

type Runtime = {name: Str, xsh: Path, xsht: Path}
type Program = {entry: Str, arguments: List[Str]}
# `library` puts the modules on XSH_MODULE_PATH, as the launchers of those entries do. `prepare` is a
# shell line that sets the clone up before the programs run.
type Case = {name: Str, programs: List[Program], library: Bool, prepare: Str, environment: Map[Str]}
type Ran = {code: Int, stdout: Str, stderr: Str}
type Observed = {ran: List[Ran], files: List[Str]}
type Difference = {id: Str, detail: Str}
type Compared = {total: Int, matched: Int, differences: List[Difference]}

error CompareError = Setup(message: Str)

proc start(program: Path, arguments: List[Str], cwd: Path, environment: Map[Str], logs: Path, limit: Duration) -> Result[Ran, Error] {
  let out = fs.temp_sibling(fp"{logs}/out")?
  let err = fs.temp_sibling(fp"{logs}/err")?
  let status = env (environment) {
    process.run(process.command_argv(program, [program.display(), @arguments], cwd: cwd,
                                     stdout: out, stderr: err, stdin: p"/dev/null", timeout: limit))?
  }
  let code = status.shell_code()?
  let stdout = bytes_text(out)?
  let stderr = bytes_text(err)?
  out.remove(missing_ok: true)?
  err.remove(missing_ok: true)?
  Ok(Ran(code:, stdout:, stderr:))
}

proc bytes_text(path: Path) -> Result[Str, Error] {
  if !path.exists()? { return Ok("") }
  Ok(path.read_text()?)
}

proc clone(root: Path, destination: Path) -> Result[Unit, Error] {
  let made = run.capture --text git clone --quiet $root $destination
  if !made.status.ok {
    return Err(CompareError.Setup(f"cannot clone {root}: {made.stderr.trim()}"))
  }
  Ok()
}

# The outcome of every test case of a suite, and why a file ran none.
proc outcomes(runtime: Runtime, root: Path, scratch: Path, suite: Str) -> Result[Map[Str], Error] {
  let repository = fp"{scratch}/{runtime.name}/repo"
  let directory = fp"{repository}/{suite}"
  let work = fp"{repository}/.work/tmp"
  work.mkdir(parents: true)?
  let files = fs.children(directory, ordered: true)? |> where { |entry| entry.name.ends_with("_test.xsh") } |> collect()
  let events = fp"{scratch}/{runtime.name}/{suite.replace("/", with: "-")}.jsonl"
  let filters = [f"./{file.name}" for file in files]
  let ran = start(runtime.xsht, ["test", "--events-jsonl", events.display(), @filters], directory,
                  {TMPDIR: work.display()}, scratch, 600s)?
  if !events.exists()? {
    return Err(CompareError.Setup(f"{runtime.name}: xsht wrote no events (exit {ran.code}): {ran.stderr.trim()}"))
  }
  var found: Map[Str] = {}
  for line in events.read_lines()? {
    let event = json.decode(line)?.require(Map[Any])?
    let kind = event.get("event")?.require(Str)?
    if kind == "case_finished" {
      let id = event.get("case_id")?.require(Str)?
      found = found.set(f"{suite}/{id.replace("./", with: "")}", event.get("outcome")?.require(Str)?)
    } else if kind == "file_rejected" {
      let file = event.get("file")?.require(Str)?
      found = found.set(f"{suite}/{file.replace("./", with: "")}", f"rejected as {event.get("reason")?.require(Str)?}")
    }
  }
  Ok(found)
}

pure file_of(id: Str) -> Str {
  id.split("::")[0]
}

# Compare case by case. A file of which no case matches is one difference, named by its path.
proc compare_tests(reference: Map[Str], candidate: Map[Str]) -> Result[Compared, Error] {
  var matched: Map[Int] = {}
  var different: Map[List[Str]] = {}
  for id in reference.keys() {
    let file = file_of(id)
    if (candidate.get(id) ?? "missing") == reference.get(id)? {
      matched = matched.set(file, (matched.get(file) ?? 0) + 1)
    } else {
      different = different.set(file, (different.get(file) ?? []) + [id])
    }
  }
  var differences: List[Difference] = []
  var count = 0
  for file in [file_of(id) for id in reference.keys()].to_set().to_list() |> sort {
    let same = matched.get(file) ?? 0
    count += same
    let ids = different.get(file) ?? []
    if ids.len() > 0 and same == 0 {
      differences += [Difference(id: f"test {file}", detail: f"none of {ids.len()} cases match; {candidate.get(file) ?? "each case differs"}")]
    } else {
      for id in ids {
        differences += [Difference(id: f"test {id}", detail: f"XSH {reference.get(id)?}, ZXSH {candidate.get(id) ?? "missing"}")]
      }
    }
  }
  for id in candidate.keys() {
    if id not in reference and "::" in id {
      differences += [Difference(id: f"test {id}", detail: "only ZXSH reports it")]
    }
  }
  Ok(Compared(total: reference.keys().len(), matched: count, differences:))
}

proc cases(revision: Str) -> List[Case] {
  let catalog = "scripts/tasks.xsh"
  let table = "ci-filter/example-table.txt"
  let config = "[project]\\ntools = []\\n[profiles.dev]\\nchecks = [\"ok\", \"bad\"]\\n[checks.ok]\\ncommand = [\"true\"]\\n[checks.bad]\\ncommand = [\"false\"]\\n"
  let tools = [f"--lock", LOCK, "--cache", "../out/tools"]
  # One entry per command a launcher, an action or the Makefile starts. release-gate asks GitHub, so
  # its requests are left to its native test.
  [
    Case(name: "tasks", programs: [Program(entry: catalog, arguments: ["tasks", "--json"])], library: false, prepare: "", environment: {}),
    Case(name: "plan", programs: [Program(entry: catalog, arguments: ["plan", "lint", "--json"])], library: false, prepare: "", environment: {}),
    Case(name: "run-clean", programs: [Program(entry: catalog, arguments: ["run", "clean"])], library: false,
         prepare: "mkdir -p build/deep dist && echo x > build/deep/file", environment: {}),
    Case(name: "run-lint", programs: [Program(entry: catalog, arguments: ["run", "lint"])], library: false,
         prepare: "printf 'lint:\\n\\t@echo linted\\n' > Makefile", environment: {}),
    Case(name: "ci-filter-paths", programs: [
      Program(entry: f"{LIBRARY}/ci_filter.xsh", arguments: ["paths", table, "TODO.md"]),
      Program(entry: f"{LIBRARY}/ci_filter.xsh", arguments: ["paths", table, "src/new.xsh"]),
    ], library: true, prepare: "", environment: {}),
    Case(name: "ci-filter-aggregate", programs: [Program(entry: f"{LIBRARY}/ci_filter.xsh", arguments: ["aggregate"])], library: true, prepare: "",
         environment: {CI_NEEDS: "{\"test\":{\"result\":\"failure\",\"outputs\":{}}}"}),
    Case(name: "check", programs: [Program(entry: f"{LIBRARY}/buildlib.xsh", arguments: ["check", "dev", "--json"])], library: true,
         prepare: f"printf '{config}' > buildlib.toml", environment: {}),
    Case(name: "tools-cache-key", programs: [Program(entry: f"{LIBRARY}/tools_cache_key.xsh", arguments: ["--", "tools", "cache-key", "cpython", "--lock", LOCK])],
         library: true, prepare: "", environment: {}),
    Case(name: "tools-install", programs: [
      Program(entry: f"{LIBRARY}/tools_cached.xsh", arguments: ["--", "tools", "cached", "cpython", @tools]),
      Program(entry: f"{LIBRARY}/tools_install.xsh", arguments: ["--", "tools", "install", "cpython", @tools]),
      Program(entry: f"{LIBRARY}/tools_cached.xsh", arguments: ["--", "tools", "cached", "cpython", @tools]),
      Program(entry: f"{LIBRARY}/install.xsh", arguments: ["tools", "verify", "cpython", @tools]),
    ], library: true, prepare: "", environment: {}),
    Case(name: "stage-xsh-release", programs: [Program(entry: "scripts/stage_xsh_release.xsh", arguments: [revision, "OUT/stage"])], library: false, prepare: "", environment: {}),
  ]
}

# Replace what differs between any two runs: the sandbox path, times, and the names of temporary files.
pure normalized(text: Str, sandbox: Str) -> Str {
  let placed = text.replace(sandbox, with: "SANDBOX")
  let timed = rx"""observed_at": *"[^"]*""".replace(placed, with: "observed_at\":\"TIME")
  let steady = rx"""duration_seconds":[0-9.e-]+""".replace(timed, with: "duration_seconds\":0")
  rx"\.tmp[A-Za-z0-9]{6}".replace(steady, with: ".tmpXXXXXX")
}

# Every file, directory and link the case left behind, except git's own and the runtimes' caches.
proc tree(directory: Path, prefix: Str) -> Result[List[Str], Error] {
  var rows: List[Str] = []
  for entry in fs.children(directory, ordered: true)? {
    let name = if prefix == "" { entry.name } else { f"{prefix}/{entry.name}" }
    if name in ["repo/.git", "home/.cache/xsh", "home/.cache/zxsh"] { continue }
    let mode = entry.mode.bit_and(0o7777)
    if entry.kind == "dir" {
      let below = tree(entry.path, name)?
      # A runtime that keeps a cache makes this directory for it.
      if name != "home/.cache" or below.len() > 0 { rows += [f"dir {mode} {name}"] + below }
    } else if entry.kind == "symlink" {
      rows += [f"link {name} {entry.path.readlink()?}"]
    } else {
      rows += [f"file {mode} {name} {hash.sha256(entry.path.read_bytes()?).hex()}"]
    }
  }
  Ok(rows)
}

proc observe(runtime: Runtime, root: Path, scratch: Path, case: Case) -> Result[Observed, Error] {
  let sandbox = fp"{scratch}/{runtime.name}-{case.name}"
  for name in ["home", "tmp", "out"] { fp"{sandbox}/{name}".mkdir(parents: true)? }
  let repository = fp"{sandbox}/repo"
  clone(root, repository)?
  if case.prepare != "" {
    let prepared = start(p"/bin/sh", ["-c", case.prepare], repository, {}, scratch, 60s)?
    if prepared.code != 0 {
      return Err(CompareError.Setup(f"cannot prepare {case.name}: {prepared.stderr.trim()}"))
    }
  }
  var environment = case.environment.set("HOME", fp"{sandbox}/home".display()).set("TMPDIR", fp"{sandbox}/tmp".display())
    .set("XDG_CACHE_HOME", fp"{sandbox}/home/.cache".display())
    # `make compare-zxsh` starts this, and its variables would reach the make that a task runs.
    .set("MAKEFLAGS", "").set("MAKELEVEL", "")
  if case.library { environment = environment.set("XSH_MODULE_PATH", fp"{repository}/{LIBRARY}".display()) }
  var ran: List[Ran] = []
  for program in case.programs {
    let arguments = [word.replace("OUT/", with: f"{sandbox}/out/") for word in program.arguments]
    let one = start(runtime.xsh, [fp"{repository}/{program.entry}".display(), "--", @arguments], repository, environment, scratch, 300s)?
    ran += [Ran(code: one.code, stdout: normalized(one.stdout, sandbox.display()), stderr: normalized(one.stderr, sandbox.display()))]
  }
  Ok(Observed(ran:, files: tree(sandbox, "")?))
}

pure first_line(text: Str) -> Str {
  text.trim().split("\n")[0]
}

proc compare_case(case: Case, reference: Observed, candidate: Observed) -> Difference? {
  for index in range(case.programs.len()) {
    let program = case.programs[index].entry
    let expected = reference.ran[index]
    let actual = candidate.ran[index]
    if actual.code != expected.code {
      return Difference(id: f"command {case.name}", detail: f"{program}: exit {expected.code} under XSH, {actual.code} under ZXSH: {first_line(actual.stderr)}")
    }
    if actual.stdout != expected.stdout {
      return Difference(id: f"command {case.name}", detail: f"{program}: standard output differs: XSH {json.encode(expected.stdout) ?? ""}, ZXSH {json.encode(actual.stdout) ?? ""}")
    }
    if actual.stderr != expected.stderr {
      return Difference(id: f"command {case.name}", detail: f"{program}: standard error differs: XSH {json.encode(expected.stderr) ?? ""}, ZXSH {json.encode(actual.stderr) ?? ""}")
    }
  }
  let missing = [row for row in reference.files if row not in candidate.files]
  let extra = [row for row in candidate.files if row not in reference.files]
  if missing.len() > 0 or extra.len() > 0 {
    return Difference(id: f"command {case.name}", detail: f"files differ: only XSH {missing.join(separator: ", ")}; only ZXSH {extra.join(separator: ", ")}")
  }
  null
}

# The listed differences: `ID<TAB>REASON` lines, with `#` comments.
proc listed(text: Str) -> Result[Map[Str], Error] {
  var known: Map[Str] = {}
  for line in text.lines() {
    if line.trim() == "" or line.starts_with("#") { continue }
    let fields = line.split("\t")
    if fields.len() != 2 or fields[1].trim() == "" or fields[0] in known {
      return Err(CompareError.Setup(f"invalid or repeated difference: {line}"))
    }
    known = known.set(fields[0], fields[1])
  }
  Ok(known)
}

proc paired(runtime: Runtime, pair: Path) -> Result[Runtime, Error] {
  pair.mkdir()?
  let _ = fs.copy_file(runtime.xsh, fp"{pair}/xsh")?
  let _ = fs.copy_file(runtime.xsht, fp"{pair}/xsht")?
  if runtime.name != "xsh" { let _ = fs.copy_file(runtime.xsh, fp"{pair}/{runtime.name}")? }
  Ok(Runtime(name: runtime.name, xsh: fp"{pair}/xsh", xsht: fp"{pair}/xsht"))
}

proc compare(arguments: List[Str]) -> Result[Int, Error] {
  if arguments.len() != 4 { return Err(CompareError.Setup(USAGE)) }
  let root = process.script_path()?.resolve()?.parent().parent()
  let known = listed(fp"{root}/scripts/zxsh-differences.txt".read_text()?)?
  let head = run.capture --text git -C $root rev-parse HEAD
  if !head.status.ok { return Err(CompareError.Setup(f"cannot read HEAD: {head.stderr.trim()}")) }
  let revision = head.stdout.trim()
  let scratch_root = fs.tempdir()?
  let scratch = scratch_root.host_path()?
  # xsht expects its interpreter beside it under its own name, and a test may look for both beside the
  # interpreter that runs it.
  let runtimes = [
    paired(Runtime(name: "xsh", xsh: Path(arguments[0]), xsht: Path(arguments[1])), fp"{scratch}/xsh-pair")?,
    paired(Runtime(name: "zxsh", xsh: Path(arguments[2]), xsht: Path(arguments[3])), fp"{scratch}/zxsh-pair")?,
  ]

  var differences: List[Difference] = []
  for runtime in runtimes { clone(root, fp"{scratch}/{runtime.name}/repo")? }
  var total = 0
  var matched = 0
  for suite in SUITES {
    # One after the other: some tests measure time.
    let expected = outcomes(runtimes[0], root, scratch, suite)?
    let actual = outcomes(runtimes[1], root, scratch, suite)?
    let compared = compare_tests(expected, actual)?
    total += compared.total
    matched += compared.matched
    differences += compared.differences
  }
  var commands = 0
  let planned = cases(revision)
  for case in planned {
    let expected = observe(runtimes[0], root, scratch, case)?
    let actual = observe(runtimes[1], root, scratch, case)?
    if let found = compare_case(case, expected, actual) { differences += [found] } else { commands += 1 }
  }
  scratch_root.close()?

  print f"Buildlib {revision}: {matched} of {total} native test cases and {commands} of {planned.len()} commands match."
  let seen = [difference.id for difference in differences].to_set()
  let fresh = [difference for difference in differences if difference.id not in known]
  let gone = [id for id in known.keys() if id not in seen]
  for difference in differences {
    if let reason = known.get(difference.id) ?? null { print f"listed: {difference.id}: {reason}" }
  }
  for difference in fresh { print f"NEW: {difference.id}: {difference.detail}" }
  for id in gone { print f"GONE: {id} now matches; remove it from scripts/zxsh-differences.txt" }
  Ok(if fresh.len() + gone.len() > 0 { 1 } else { 0 })
}

match compare(args) {
  Ok(status) => { exit status }
  Err(failure) => {
    eprint f"compare-zxsh: {failure.message}"
    exit 2
  }
}
