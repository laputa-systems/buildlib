use tool_cache
use tool_install
use tool_selection

type CacheKeyOptions = {lock: Path, target: Str?, tools: List[Str]}
type ReceiptOptions = {lock: Path, cache: Path?, receipt: Path, target: Str?, tools: List[Str]}

proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = net.download({url: url, dest: dest, max_body_bytes: size + 1, fail_status: true})?
  Ok()
}

proc install_or_cached(arguments: List[Str]) -> Result[Unit, Error] {
  if arguments.len() == 9 and arguments[0] == "tools" and arguments[1] == "cached" and
     arguments[3] == "--lock" and arguments[5] == "--cache" and arguments[7] == "--target" {
    let directory = tool_cache.cached_directory(fp"{arguments[4]}", arguments[2], fp"{arguments[6]}", arguments[8])?
    print $directory
    return Ok()
  }
  tool_install.install_command(arguments, fetch_release)
}

proc receipt(arguments: List[Str]) -> Result[Unit, Error] {
  let options: ReceiptOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    receipt: {kind: "Path", required: true},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, "buildlib tools receipt")?
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let target = if options.target != null { options.target } else { tool_cache.native_target()? }
  guard let triple = target else {
    return Err(tool_cache.CacheError.Invalid("no native tool target; pass --target TRIPLE"))
  }
  let records = tool_selection.record_selection(options.lock, options.tools, cache, options.receipt, triple, env.get_or("PATH", "")?)?
  for tool in records.keys() {
    let record = records.get(tool)?
    for program in record.programs.keys() {
      print f"{tool} {program} {record.programs.get(program)?}"
    }
  }
  Ok()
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
} else if args.len() >= 2 and args[0] == "tools" and args[1] == "receipt" {
  receipt(args[2..])
} else {
  install_or_cached(args)
}
match result {
  Ok(_) => {}
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
