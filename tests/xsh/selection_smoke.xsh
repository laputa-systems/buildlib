##! Check the setup action's selection receipt on a GitHub runner: `check` compares it with the lock
##! and PATH and requires a copy ahead of the locked tools to be refused; `plant-stale` adds an entry
##! that the tool cache must not carry to the cached job.
type Release = {tag: Str, version: Str}
type Selected = {tag: Str, version: Str, programs: Map[Str]}
type Receipt = {schema: Int, tools: Map[Selected]}
type Lock = {tools: Map[Release]}
type Paths = {cache: Path, receipt: Path}
type Shadow = {program: Path, origin: Str}

const STALE = "stale-cache-entry"

proc paths() -> Result[Paths, Error] {
  let cache = fp"{env.get("RUNNER_TEMP")?}/laputa-tools"
  Paths(cache:, receipt: fp"{cache}/selected.json")
}

proc inside(location: Path, directory: Path) -> Bool {
  match location.strip_prefix(directory) {
    Ok(_) => true
    Err(_) => false
  }
}

proc find_program(name: Str, directories: List[Str]) -> Path? {
  for directory in directories {
    let candidate = fp"{directory}/{name}"
    if (candidate.executable() ?? false) and (fs.access(candidate, execute: true) ?? false) { return candidate }
  }
  null
}

proc shadow_copy(names: List[Str], outside: List[Str], scratch: Path) -> Result[Shadow, Error] {
  for name in names {
    if let program = find_program(name, outside) { return Ok(Shadow(program:, origin: "runner-installed")) }
  }
  let program = fp"{scratch}/{names[0]}"
  program.write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  Ok(Shadow(program:, origin: "planted"))
}

proc check(lock: Path, selected: List[Str]) -> Result[Unit, Error] {
  let {cache, receipt} = paths()?
  let recorded = json.decode(receipt.read_text()?)?.require(Receipt)?.tools
  if (recorded.keys() |> sort |> collect()) != (selected |> sort |> collect()) {
    fail f"the receipt records {recorded.keys().join(" ")}, but setup selected {selected.join(" ")}"
  }
  let locked = json.decode(lock.read_text()?)?.require(Lock)?.tools
  let search = env.get("PATH")?
  let directories = [directory for directory in search.split(":") if directory != ""]
  var names: List[Str] = []
  for tool in selected {
    let record = recorded.get(tool)?
    let release = locked.get(tool)?
    if record.tag != release.tag or record.version != release.version {
      fail f"{tool}: the receipt records {record.tag} '{record.version}', not the lock's release"
    }
    for {key: name, value: location} in record.programs {
      let found = find_program(name, directories)?.display() ?? "nothing"
      if found != location or !inside(Path(location), cache) {
        fail f"{tool}: PATH selects {found}, the receipt records {location}"
      }
      names += [name]
    }
  }
  let scratch = fs.tempdir()?
  let outside = [directory for directory in directories if !inside(Path(directory), cache)]
  let shadow = shadow_copy(names, outside, scratch.host_path()?)?
  let ahead = shadow.program.parent().display()
  let before = receipt.read_bytes()?
  let setup = p"setup/run".resolve()?
  let refused = env ({PATH: f"{ahead}:{search}"}) {
    run.capture --text $setup tools receipt @selected --lock $lock --cache $cache --receipt $receipt
  }?
  if refused.status.shell_code()? != 1 or f"PATH selects {ahead}/" not in refused.stderr {
    fail f"setup accepted the {shadow.origin} {shadow.program} ahead of the locked tools: {refused.stdout}{refused.stderr}"
  }
  if receipt.read_bytes()? != before {
    fail "a refused selection changed the receipt"
  }
  print f"refused the {shadow.origin} {shadow.program}: {refused.stderr.trim()}"
}

proc plant_stale() -> Result[Unit, Error] {
  let receipt = paths()?.receipt
  let document = json.decode(receipt.read_text()?)?.require(Receipt)?
  let entry = Selected(tag: STALE, version: "", programs: {[STALE]: f"/{STALE}/{STALE}"})
  receipt.write(json.encode({...document, tools: document.tools.set(STALE, entry)})?)?
}

cli main(phase: Str) {
  match phase {
    "check" => check(Path(env.get("SMOKE_LOCK")?), env.get("SMOKE_TOOLS")?.words())?
    "plant-stale" => plant_stale()?
    else => {
      eprint "usage: selection_smoke.xsh check|plant-stale"
      exit 2
    }
  }
}
