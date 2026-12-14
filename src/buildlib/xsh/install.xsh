use tool_cache
use tool_install
use tool_lock
use tool_selection

type LockOptions = {lock: Str, tag: Str, tool: Str}
type CacheKeyOptions = {lock: Path, target: Str?, tools: List[Str]}
type CachedOptions = {lock: Path, cache: Path?, target: Str?, tool: Str}
type ReceiptOptions = {lock: Path, cache: Path?, receipt: Path, target: Str?, tools: List[Str]}

# XSH #136 rejects the imported downloader when passed directly as a callback.
proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  tool_install.fetch_release(url, size, dest)
}

proc fetch_https(url: Str) -> Result[Bytes, Error] {
  tool_lock.fetch_https(url)
}

proc lock_options(arguments: List[Str]) -> Result[LockOptions, Error] {
  let options: LockOptions = cli.parse(arguments, {
    lock: {kind: "Str", required: false, default: "tools.lock.json"},
    tag: {kind: "Str", required: true},
    tool: {kind: "Str", positional: true, required: true},
  }, "buildlib tools lock")?
  Ok(options)
}

proc lock(options: LockOptions) -> Result[Unit, Error] {
  let entry = tool_lock.lock_entry(options.tool, options.tag, fetch_https)?
  tool_lock.write_lock(Path(options.lock), options.tool, entry)?
  print f"locked {options.tool} {entry.tag} -> {options.lock}"
  Ok()
}

proc cached_options(arguments: List[Str]) -> Result[CachedOptions, Error] {
  let options: CachedOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    target: {kind: "Str", required: false},
    tool: {kind: "Str", positional: true, required: true},
  }, "buildlib tools cached")?
  Ok(options)
}

proc cached(options: CachedOptions) -> Result[Unit, Error] {
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let directory = tool_cache.cached_directory(options.lock, options.tool, cache, tool_cache.command_target(options.target)?)?
  print $directory
  Ok()
}

proc receipt_options(arguments: List[Str]) -> Result[ReceiptOptions, Error] {
  let options: ReceiptOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    receipt: {kind: "Path", required: true},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, "buildlib tools receipt")?
  Ok(options)
}

proc receipt(options: ReceiptOptions) -> Result[Unit, Error] {
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let triple = tool_cache.command_target(options.target)?
  let records = tool_selection.record_selection(options.lock, options.tools, cache, options.receipt, triple, env.get_or("PATH", "/bin:/usr/bin")?)?
  for tool in records.keys() {
    let record = records.get(tool)?
    for program in record.programs.keys() {
      print f"{tool} {program} {record.programs.get(program)?}"
    }
  }
  Ok()
}

const USAGE = "usage: tools lock|install|cached|receipt|cache-key|verify|repair ..."

if args in [[], ["-h"], ["--help"], ["tools"], ["tools", "-h"], ["tools", "--help"]] {
  print $USAGE
  exit 0
}

if args.len() >= 2 and args[0] == "tools" and args[1] in ["verify", "repair"] {
  let options = tool_install.parse_options(args[2..], args[1])?
  match tool_install.check_selected(options, fetch_release, args[1] == "repair") {
    Ok(healthy) => { exit 1 unless healthy }
    Err(failure) => {
      eprint f"buildlib: {failure.message}"
      exit 1
    }
  }
  exit 0
}

let result = if args.len() >= 2 and args[0] == "tools" and args[1] == "cache-key" {
  let options: CacheKeyOptions = cli.parse(args[2..], {
    lock: {kind: "Path", required: true},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, "buildlib tools cache-key")?
  match tool_cache.cache_key(options.lock, options.tools, options.target) {
    Ok(key) => {
      print $key
      Ok()
    }
    Err(failure) => Err(failure)
  }
} else if args.len() >= 2 and args[0] == "tools" and args[1] == "lock" {
  lock(lock_options(args[2..])?)
} else if args.len() >= 2 and args[0] == "tools" and args[1] == "receipt" {
  receipt(receipt_options(args[2..])?)
} else if args.len() >= 2 and args[0] == "tools" and args[1] == "cached" {
  cached(cached_options(args[2..])?)
} else if args.len() >= 2 and args[0] == "tools" and args[1] == "install" {
  tool_install.install_selected(tool_install.parse_install(args)?, fetch_release)
} else {
  eprint $USAGE
  exit 2
}
match result {
  Ok(_) => {}
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
