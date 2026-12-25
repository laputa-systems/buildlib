##! Find refusals in shipped XSH modules, disable each in a scratch copy, and report survivors.

const USAGE = "usage: mutate_xsh.xsh [--jobs N] [--base REV]"

type Options = {jobs: Int, base: Str?}
type Mutant = {module: Str, line: Int, condition: Str, text: Str, fallback: Str?, narrowed: Str?, narrowed_plain: Str?}
type Accepted = {module: Str, condition: Str, reason: Str}
type Outcome = {module: Str, line: Int, condition: Str, killed: Bool}
type RunResult = {code: Int, stdout: Str, stderr: Str}
type LineParts = {indent: Str, trimmed: Str}
type FilterSet = {own: Str?, rest: List[Str]}

error MutationError = Setup(message: Str)

proc usage_error(message: Str) -> Error {
  MutationError.Setup(f"{message}\n{USAGE}")
}

proc parse_options(arguments: List[Str]) -> Result[Options, Error] {
  var jobs = 4
  var base: Str? = null
  var index = 0
  while index < arguments.len() {
    let word = arguments[index]
    if word == "-h" or word == "--help" {
      print $USAGE
      exit 0
    } else if word == "--jobs" or word == "--base" {
      if index + 1 >= arguments.len() {
        return Err(usage_error(f"{word} needs a value"))
      }
      let value = arguments[index + 1]
      if word == "--jobs" {
        let parsed = match value.parse_int() {
          Ok(number) => number,
          Err(_) => { return Err(usage_error(f"invalid --jobs value: {value}")) }
        }
        if parsed < 1 {
          return Err(usage_error("--jobs must be positive"))
        }
        jobs = parsed
      } else {
        if value == "" {
          return Err(usage_error("--base needs a value"))
        }
        base = value
      }
      index += 2
    } else if word.starts_with("--jobs=") {
      let value = word.byte_slice(7)
      let parsed = match value.parse_int() {
        Ok(number) => number,
        Err(_) => { return Err(usage_error(f"invalid --jobs value: {value}")) }
      }
      if parsed < 1 {
        return Err(usage_error("--jobs must be positive"))
      }
      jobs = parsed
      index += 1
    } else if word.starts_with("--base=") {
      let value = word.byte_slice(7)
      if value == "" {
        return Err(usage_error("--base needs a value"))
      }
      base = value
      index += 1
    } else if word.starts_with("-") {
      return Err(usage_error(f"unknown option: {word}"))
    } else {
      return Err(usage_error(f"unexpected argument: {word}"))
    }
  }
  Ok(Options(jobs:, base:))
}

proc all_module_names(module_dir: Path) -> Result[List[Str], Error] {
  let entries = fs.children(module_dir, ordered: true)? |> collect()
  Ok([entry.name for entry in entries if entry.name.ends_with(".xsh") and !entry.name.ends_with("_test.xsh")] |> sort |> collect())
}

proc changed_module_names(root: Path, base: Str) -> Result[List[Str], Error] {
  let ran = run.capture --text git -C $root diff --name-only $base -- src/buildlib/xsh
  if !ran.status.ok {
    return Err(MutationError.Setup(f"git diff --name-only {base} failed: {ran.stderr.trim()}"))
  }
  var names: List[Str] = []
  for line in ran.stdout.lines() {
    let path = line.trim()
    if path.starts_with("src/buildlib/xsh/") {
      let rest = path.byte_slice(17)
      if rest.ends_with(".xsh") and !rest.ends_with("_test.xsh") and rest.find("/") == null {
        names += [rest]
      }
    }
  }
  Ok(names |> sort |> collect())
}

proc line_parts(line: Str) -> LineParts {
  let trimmed = line.trim()
  let offset = line.find(trimmed) ?? 0
  {indent: line.byte_slice(0, offset), trimmed: trimmed}
}

proc close_line(lines: List[Str], start: Int) -> Int {
  var depth = 0
  var index = start
  while index < lines.len() {
    let line = lines[index]
    var quoted = false
    var escaped = false
    var byte = 0
    while byte < line.byte_len() {
      let ch = line.byte_slice(byte, 1)
      if quoted {
        if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { quoted = false }
      } else if ch == "#" {
        break
      } else if ch == "\"" {
        quoted = true
      } else if ch == "{" {
        depth += 1
      } else if ch == "}" {
        depth -= 1
        if depth == 0 { return index }
      }
      byte += 1
    }
    index += 1
  }
  -1
}

proc with_assert(lines: List[Str], after: Int, indent: Str, holds: Str, replacement: Str, index: Int) -> Str {
  if after < 0 { return "" }
  var changed = lines[0..index] + [replacement] + lines[index + 1..]
  let assertion = indent + "assert " + holds
  changed = changed[0..after + 1] + [assertion] + changed[after + 1..]
  changed.join(separator: "\n")
}

# A refusal is a returned Err or a `fail`.
proc refuses(text: Str) -> Bool {
  text.starts_with("return Err") or text.starts_with("fail ")
}

# `guard CONDITION else { REFUSAL }`, on one line or with the refusal on the next one.
proc guard_condition(trimmed: Str, next: Str) -> Str? {
  if !trimmed.starts_with("guard ") or trimmed.starts_with("guard let ") {
    return null
  }
  guard let at = trimmed.find(" else {") else { return null }
  let body = trimmed.byte_slice(at + 7).trim()
  if !refuses(if body == "" { next } else { body }) {
    return null
  }
  trimmed.byte_slice(6, at - 6).trim()
}

proc mutants_for(module: Str, text: Str) -> Result[List[Mutant], Error] {
  let lines = text.split("\n")
  var found: List[Mutant] = []
  var index = 0
  while index < lines.len() {
    let line = lines[index]
    let parts = line_parts(line)
    let trimmed = parts.trimmed
    let next = if index + 1 < lines.len() { lines[index + 1].trim() } else { "" }
    if let condition = guard_condition(trimmed, next) {
      let suffix = trimmed.byte_slice(6 + condition.byte_len())
      let wrapped = parts.indent + "guard true or (" + condition + ")" + suffix
      let plain = parts.indent + "guard true or " + condition + suffix
      let copy = lines[0..index] + [wrapped] + lines[index + 1..]
      let spare = (lines[0..index] + [plain] + lines[index + 1..]).join(separator: "\n")
      let after = close_line(lines, index)
      let narrowed = with_assert(lines, after, parts.indent, condition, wrapped, index)
      let narrowed_plain = with_assert(lines, after, parts.indent, condition, plain, index)
      found += [Mutant(module:, line: index + 1, condition:, text: copy.join(separator: "\n"), fallback: spare, narrowed:, narrowed_plain:)]
    } else if trimmed.starts_with("return Err(") {
      let at = trimmed.find(" when ")
      if at != null {
        let condition = trimmed.byte_slice(at + 6).trim()
        if condition != "" {
          let head = parts.indent + trimmed.byte_slice(0, at) + " when "
          let wrapped = head + "false and (" + condition + ")"
          let plain = head + "false and " + condition
          let copy = lines[0..index] + [wrapped] + lines[index + 1..]
          let spare = (lines[0..index] + [plain] + lines[index + 1..]).join(separator: "\n")
          let narrowed = with_assert(lines, index, parts.indent, f"!({condition})", wrapped, index)
          let narrowed_plain = with_assert(lines, index, parts.indent, f"!({condition})", plain, index)
          found += [Mutant(module:, line: index + 1, condition:, text: copy.join(separator: "\n"), fallback: spare, narrowed:, narrowed_plain:)]
        }
      }
    } else if trimmed.starts_with("if ") and !trimmed.starts_with("if let ") {
      if trimmed.ends_with("{") {
        if refuses(next) {
          let condition = trimmed.byte_slice(3, trimmed.byte_len() - 5).trim()
          if condition != "" {
            let wrapped = parts.indent + "if false and (" + condition + ") {"
            let plain = parts.indent + "if false and " + condition + " {"
            let copy = lines[0..index] + [wrapped] + lines[index + 1..]
            let spare = (lines[0..index] + [plain] + lines[index + 1..]).join(separator: "\n")
            let after = close_line(lines, index)
            let narrowed = with_assert(lines, after, parts.indent, f"!({condition})", wrapped, index)
            let narrowed_plain = with_assert(lines, after, parts.indent, f"!({condition})", plain, index)
            found += [Mutant(module:, line: index + 1, condition:, text: copy.join(separator: "\n"), fallback: spare, narrowed:, narrowed_plain:)]
          }
        }
      } else {
        let returned = trimmed.find(" { return Err")
        let marker = if returned == null { trimmed.find(" { fail ") } else { returned }
        if marker != null and trimmed.ends_with("}") {
          let condition = trimmed.byte_slice(3, marker - 3).trim()
          if condition != "" {
            let suffix = trimmed.byte_slice(marker)
            let wrapped = parts.indent + "if false and (" + condition + ")" + suffix
            let plain = parts.indent + "if false and " + condition + suffix
            let copy = lines[0..index] + [wrapped] + lines[index + 1..]
            let spare = (lines[0..index] + [plain] + lines[index + 1..]).join(separator: "\n")
            let narrowed = with_assert(lines, index, parts.indent, f"!({condition})", wrapped, index)
            let narrowed_plain = with_assert(lines, index, parts.indent, f"!({condition})", plain, index)
            found += [Mutant(module:, line: index + 1, condition:, text: copy.join(separator: "\n"), fallback: spare, narrowed:, narrowed_plain:)]
          }
        }
      }
    }
    index += 1
  }
  Ok(found)
}

proc accepted_entries(path: Path) -> Result[List[Accepted], Error] {
  if !path.exists()? {
    return Ok([])
  }
  var entries: List[Accepted] = []
  var line_number = 0
  for line in path.read_text()?.split("\n") {
    line_number += 1
    let trimmed = line.trim()
    if trimmed == "" or trimmed.starts_with("#") {
      continue
    }
    let parts = line.split("\t", maxsplit: 2)
    if parts.len() != 3 {
      return Err(MutationError.Setup(f"{path}: line {line_number}: expected module, condition and reason separated by tabs"))
    }
    let module = parts[0].trim()
    let condition = parts[1].trim()
    let reason = parts[2].trim()
    if module == "" or condition == "" or reason == "" {
      return Err(MutationError.Setup(f"{path}: line {line_number}: module, condition and reason must be nonempty"))
    }
    entries += [Accepted(module:, condition:, reason:)]
  }
  Ok(entries)
}

proc copy_repository(source: Path, destination: Path) -> Result[Unit, Error] {
  destination.mkdir(parents: true)?
  for entry in fs.children(source, ordered: true)? {
    if entry.name == ".work" or entry.name == "benchmarks" {
      continue
    }
    let target = fp"{destination}/{entry.name}"
    if entry.kind == "dir" {
      let _ = fs.copy_tree(entry.path, target, parents: true)?
    } else if entry.kind == "symlink" {
      fs.symlink(entry.path.readlink()?, target)?
    } else if entry.kind == "file" {
      let _ = fs.copy_file(entry.path, target)?
    }
  }
  fp"{destination}/.work/tmp".mkdir(parents: true)?
  Ok()
}

proc run_command(program: Path, arguments: List[Str], cwd: Path, environment: Map[Str], log_base: Path) -> Result[RunResult, Error] {
  let out = fs.temp_sibling(log_base)?
  let err = fs.temp_sibling(log_base)?
  let command = process.command_argv(program, arguments, cwd: cwd, stdout: out, stderr: err, stdin: p"/dev/null")
  let code = env (environment) {
    let handle = spawn command?
    let status = wait handle?
    status.shell_code()?
  }?
  let stdout = if out.exists()? { out.read_text()? } else { "" }
  let stderr = if err.exists()? { err.read_text()? } else { "" }
  out.remove(missing_ok: true)?
  err.remove(missing_ok: true)?
  Ok(RunResult(code:, stdout:, stderr:))
}

proc scratch_tmp(scratch: Path) -> Path {
  fp"{scratch}/.work/tmp"
}

proc run_tests(xsht: Path, scratch: Path, filters: List[Str]) -> Result[RunResult, Error] {
  let module_dir = fp"{scratch}/src/buildlib/xsh"
  let argv = [xsht.display(), "test", "--fail-fast", @filters]
  run_command(xsht, argv, module_dir, {TMPDIR: scratch_tmp(scratch).display()}, fp"{scratch}/.work/run")
}

proc run_check(xsht: Path, scratch: Path, module: Str) -> Result[RunResult, Error] {
  let module_dir = fp"{scratch}/src/buildlib/xsh"
  let argv = [xsht.display(), "check", module]
  run_command(xsht, argv, module_dir, {TMPDIR: scratch_tmp(scratch).display()}, fp"{scratch}/.work/check")
}

proc test_filters(root: Path) -> Result[List[Str], Error] {
  var filters: List[Str] = []
  for entry in fs.children(fp"{root}/src/buildlib/xsh", ordered: true)? {
    if entry.kind == "file" and entry.name.ends_with("_test.xsh") {
      filters += [f"./{entry.name}"]
    }
  }
  let extra = fp"{root}/tests/xsh"
  if extra.exists()? and extra.is_dir()? {
    for entry in fs.children(extra, ordered: true)? {
      if entry.kind == "file" and entry.name.ends_with("_test.xsh") {
        filters += [f"../../../tests/xsh/{entry.name}"]
      }
    }
  }
  Ok(filters)
}

proc imports_of(text: Str) -> List[Str] {
  var names: List[Str] = []
  for line in text.split("\n") {
    let trimmed = line.trim()
    if trimmed.starts_with("use ") {
      let words = trimmed.byte_slice(4).split(" ")
      if words.len() > 0 and words[0] != "" {
        names += [words[0]]
      }
    }
  }
  names
}

proc vm_imports(texts: Map[Str]) -> Result[Set[Str], Error] {
  var seen: Set[Str] = set.empty()
  var pending: List[Str] = ["vm"]
  while pending.len() > 0 {
    let current = pending[pending.len() - 1]
    pending = pending[0..pending.len() - 1]
    if current in seen {
      continue
    }
    seen = seen.add(current)
    let file = f"{current}.xsh"
    if file in texts {
      for dependency in imports_of(texts.get(file)?) {
        if dependency not in seen {
          pending += [dependency]
        }
      }
    }
  }
  Ok(seen)
}

proc module_stem(module: Str) -> Str {
  module.byte_slice(0, module.byte_len() - 4)
}

proc filters_for(module: Str, all_filters: List[Str], imported_by_vm: Bool) -> FilterSet {
  let own = f"./{module_stem(module)}_test.xsh"
  let has_own = own in all_filters
  var rest: List[Str] = []
  for filter in all_filters {
    if filter == own {
      continue
    }
    if filter == "./vm_test.xsh" and !imported_by_vm {
      continue
    }
    rest += [filter]
  }
  {own: if has_own { own } else { null }, rest: rest}
}

proc chunk_list(items: List[Mutant], jobs: Int) -> List[List[Mutant]] {
  var chunks: List[List[Mutant]] = []
  for job in range(jobs) {
    var chunk: List[Mutant] = []
    var index = job
    while index < items.len() {
      chunk += [items[index]]
      index += jobs
    }
    if chunk.len() > 0 {
      chunks += [chunk]
    }
  }
  chunks
}

proc message_of(failure: Error) -> Str {
  failure.message
}

proc run_mutant(xsht: Path, source: Path, texts: Map[Str], all_filters: List[Str], vm_set: Set[Str],
                scratch: Path, mutant: Mutant) -> Result[Outcome, Error] {
  let module_dir = fp"{scratch}/src/buildlib/xsh"
  let target = fp"{module_dir}/{mutant.module}"
  target.write(mutant.text)?
  var checked = run_check(xsht, scratch, mutant.module)?
  var using_plain = false
  if checked.code != 0 and "check.redundant-parens" in checked.stderr {
    if let other = mutant.fallback {
      target.write(other)?
      using_plain = true
      checked = run_check(xsht, scratch, mutant.module)?
    }
  }
  if checked.code != 0 {
    let preferred = if using_plain { mutant.narrowed_plain } else { mutant.narrowed }
    let alternative = if using_plain { mutant.narrowed } else { mutant.narrowed_plain }
    if let candidate = preferred {
      if candidate != "" {
        target.write(candidate)?
        checked = run_check(xsht, scratch, mutant.module)?
      }
    }
    if checked.code != 0 {
      if let candidate = alternative {
        if candidate != "" {
          target.write(candidate)?
          checked = run_check(xsht, scratch, mutant.module)?
        }
      }
    }
  }
  if checked.code != 0 {
    let detail = if checked.stderr != "" { checked.stderr } else { checked.stdout }
    return Err(MutationError.Setup(f"{mutant.module}:{mutant.line} {mutant.condition}: mutant does not compile: {detail.trim()}"))
  }
  let selected = filters_for(mutant.module, all_filters, module_stem(mutant.module) in vm_set)
  var killed = false
  if let own = selected.own {
    let result = run_tests(xsht, scratch, [own])?
    if result.code == 1 {
      killed = true
    } else if result.code != 0 {
      return Err(MutationError.Setup(f"{mutant.module}:{mutant.line} {mutant.condition}: test run exited {result.code}: {(result.stderr + result.stdout).trim()}"))
    }
  }
  if !killed and selected.rest.len() > 0 {
    let result = run_tests(xsht, scratch, selected.rest)?
    if result.code == 1 {
      killed = true
    } else if result.code != 0 {
      return Err(MutationError.Setup(f"{mutant.module}:{mutant.line} {mutant.condition}: test run exited {result.code}: {(result.stderr + result.stdout).trim()}"))
    }
  }
  let original = texts.get(mutant.module)?
  target.write(original)?
  Ok(Outcome(module: mutant.module, line: mutant.line, condition: mutant.condition, killed:))
}

proc run_all(options: Options) -> Result[Int, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let source = fp"{root}/src/buildlib/xsh"
  let xsh_text = env.get_or("XSH", "")?
  let xsht_text = env.get_or("XSHT", "")?
  if xsh_text == "" {
    return Err(MutationError.Setup("XSH must name the pinned XSH runtime"))
  }
  let xsht = if xsht_text != "" { Path(xsht_text) } else { Path(xsh_text).parent() / "xsht" }
  let _ = Path(xsh_text)
  if !xsht.exists()? {
    return Err(MutationError.Setup(f"XSHT is not executable or missing: {xsht}"))
  }
  let shipped = all_module_names(source)?
  var changed: List[Str]? = null
  if let revision = options.base {
    changed = changed_module_names(root, revision)?
  }
  let selected_names = changed ?? shipped
  var texts: Map[Str] = {}
  for name in shipped {
    texts = texts.set(name, fp"{source}/{name}".read_text()?)
  }
  var modules: List[Str] = []
  for name in selected_names {
    if name in texts {
      modules += [name]
    }
  }
  let all_filters = test_filters(root)?
  let vm_set = vm_imports(texts)?
  let accepted = accepted_entries(fp"{root}/scripts/mutate-xsh-accepted.txt")?
  var mutants: List[Mutant] = []
  for module in modules {
    mutants += mutants_for(module, texts.get(module)?)?
  }
  let baseline_root = fs.tempdir()?
  let baseline = baseline_root.host_path()?
  copy_repository(root, baseline)?
  let baseline_run = run_tests(xsht, baseline, ["_test.xsh"])?
  baseline_root.close()?
  if baseline_run.code != 0 {
    let detail = (baseline_run.stdout + baseline_run.stderr).trim()
    return Err(MutationError.Setup(f"baseline failed before any mutation (exit {baseline_run.code}): {detail}"))
  }
  eprint f"mutate-xsh: baseline passed"
  let chunks = chunk_list(mutants, options.jobs)
  var outcomes: List[Outcome] = []
  let collected = chunks |> par-map(jobs: options.jobs) { |chunk|
    let scratch_root = fs.tempdir()?
    let scratch = scratch_root.host_path()?
    copy_repository(root, scratch)?
    var local: List[Outcome] = []
    for mutant in chunk {
      local += [run_mutant(xsht, root, texts, all_filters, vm_set, scratch, mutant)?]
    }
    scratch_root.close()?
    local
  } |> collect()?
  for chunk in collected {
    outcomes += chunk
  }
  let survivors = outcomes |> where { |item| !item.killed } |> sort-by { |item| {module: item.module, line: item.line} } |> collect()
  let accepted_keys: Map[Bool] = {}
  var accepted_map: Map[Bool] = accepted_keys
  for entry in accepted {
    accepted_map = accepted_map.set(f"{entry.module}\t{entry.condition}", true)
  }
  var survivor_keys: Map[Bool] = {}
  var unlisted: List[Outcome] = []
  for item in survivors {
    let key = f"{item.module}\t{item.condition}"
    survivor_keys = survivor_keys.set(key, true)
    print f"{item.module}:{item.line} {item.condition}"
    if key not in accepted_map {
      unlisted += [item]
    }
  }
  let selected_set = modules.to_set()
  let changed_set = changed?.to_set() ?? set.empty()
  var stale: List[Accepted] = []
  for entry in accepted {
    let key = f"{entry.module}\t{entry.condition}"
    if entry.module in selected_set {
      if key not in survivor_keys {
        stale += [entry]
      }
    } else if options.base == null {
      stale += [entry]
    } else if entry.module in changed_set {
      stale += [entry]
    }
  }
  let killed_count = outcomes.len() - survivors.len()
  let accepted_count = survivors.len() - unlisted.len()
  eprint f"mutate-xsh: {outcomes.len()} mutants, {killed_count} killed, {survivors.len()} survived ({accepted_count} accepted)"
  if unlisted.len() > 0 {
    for item in unlisted {
      eprint f"mutate-xsh: unlisted survivor {item.module}:{item.line} {item.condition}"
    }
  }
  if stale.len() > 0 {
    for entry in stale {
      eprint f"mutate-xsh: stale accepted entry {entry.module} {entry.condition}"
    }
  }
  if unlisted.len() > 0 or stale.len() > 0 {
    return Ok(1)
  }
  Ok(0)
}

let options = match parse_options(args) {
  Ok(value) => value,
  Err(failure) => {
    eprint f"mutate-xsh: {message_of(failure)}"
    exit 2
  }
}
match run_all(options) {
  Ok(code) => { exit code }
  Err(failure) => {
    eprint f"mutate-xsh: {failure.message}"
    exit 2
  }
}
