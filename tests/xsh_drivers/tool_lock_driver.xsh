use tool_cache
use tool_lock

error FakeError = Missing

# Served documents by URL path, standing in for GitHub.
proc served(url: Str) -> Result[Bytes, Error] {
  let documents = json.decode(Path(env.get_or("FAKE_RELEASES", "")?).read_text()?)?.require(Map[Str])?
  let location = "/" + url.split("/")[3..].join("/")
  if location not in documents {
    return Err(FakeError.Missing(f"no such file: {location}"))
  }
  Ok(bytes.from_text(documents.get(location)?))
}

proc resolved(tool: Str, tag: Str) -> Result[Any, Error] {
  Ok(tool_lock.lock_entry(tool, tag, served)?)
}

proc written(destination: Path, tool: Str, text: Str) -> Result[Any, Error] {
  let entry = json.decode(text)?.require(tool_lock.LockedEntry)?
  tool_lock.write_lock(destination, tool, entry)?
  Ok(null)
}

let outcome: Result[Any, Error] = match args[0] {
  "lock_entry" => resolved(args[1], args[2])
  "write_lock" => written(Path(args[1]), args[2], args[3])
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(tool_cache.CacheError.Invalid {message}) => { print json.encode({lock_error: message})? }
  Err(tool_cache.CacheError.Unavailable {message}) => { print json.encode({tool_error: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
