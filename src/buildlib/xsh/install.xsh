use tool_cache
use tool_install

type CacheKeyOptions = {lock: Path, target: Str?, tools: List[Str]}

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
