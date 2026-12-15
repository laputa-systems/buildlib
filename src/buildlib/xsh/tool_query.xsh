##! The read-only tool commands: they answer from a lock and a cache, and install nothing.
##! Parsing is separate from running so that a caller applies `?` to it, which leaves usage and
##! help with `cli.parse`'s own output and status.
use tool_cache

## The arguments of `tools cache-key`.
export type CacheKeyOptions = {lock: Path, target: Str?, tools: List[Str]}
## The arguments of `tools cached`.
export type CachedOptions = {lock: Path, cache: Path?, target: Str?, tool: Str}

## Parse the arguments that follow `tools cache-key`.
export proc cache_key_options(arguments: List[Str]) -> Result[CacheKeyOptions, Error] {
  let options: CacheKeyOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, "buildlib tools cache-key")?
  Ok(options)
}

## Print the cache key of the named tools' pins.
export proc cache_key(options: CacheKeyOptions) -> Result[Unit, Error] {
  match tool_cache.cache_key(options.lock, options.tools, options.target) {
    Ok(key) => {
      print $key
      Ok()
    }
    Err(failure) => Err(failure)
  }
}

## Parse the arguments that follow `tools cached`.
export proc cached_options(arguments: List[Str]) -> Result[CachedOptions, Error] {
  let options: CachedOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    target: {kind: "Str", required: false},
    tool: {kind: "Str", positional: true, required: true},
  }, "buildlib tools cached")?
  Ok(options)
}

## Print the verified cache directory of one tool.
export proc cached(options: CachedOptions) -> Result[Unit, Error] {
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let directory = tool_cache.cached_directory(options.lock, options.tool, cache, tool_cache.command_target(options.target)?)?
  print $directory
  Ok()
}
