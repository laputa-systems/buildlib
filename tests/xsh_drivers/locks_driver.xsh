use locks

proc parsed(text: Str) -> Result[locks.Input, Error] {
  Ok(json.decode(text)?.require(locks.Input)?)
}

proc sources(source: Path) -> Result[Any, Error] {
  Ok(locks.load_sources(source)?.inputs)
}

proc named(source: Path, name: Str) -> Result[Any, Error] {
  Ok(locks.find_input(locks.load_sources(source)?, name)?)
}

proc budgets(source: Path) -> Result[Any, Error] {
  Ok(locks.load_budgets(source)?.targets)
}

proc budget(source: Path, triple: Str) -> Result[Any, Error] {
  Ok(locks.budget_for(locks.load_budgets(source)?, triple)?)
}

proc bootstrap(source: Path) -> Result[Any, Error] {
  Ok(locks.load_bootstrap(source)?)
}

proc verified(source: Path, item: Str) -> Result[Any, Error] {
  locks.verify_file(source, parsed(item)?)?
  Ok(null)
}

proc network(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  locks.download(url, limit, dest, timeout)
}

proc fetched(item: Str, destination: Path, timeout: Str, mirror: Str) -> Result[Any, Error] {
  let pinned = parsed(item)?
  let found = if timeout == "" {
    locks.fetch_input_with(pinned, destination, network, mirror:)?
  } else {
    locks.fetch_input_with(pinned, destination, network, timeout: time.millis(timeout.parse_int()?), mirror:)?
  }
  Ok(found.display())
}

let allowed = if args[0] == "fetch_offline" { args[4] } else { "" }

# Every attempted URL is reported on stderr; only URLs under `allowed` reach the network.
proc offline_download(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  eprint f"attempt {url}"
  if allowed == "" or !url.starts_with(allowed) {
    return Err(locks.FetchError.Unserved(f"musl: {url}: offline"))
  }
  locks.download(url, limit, dest, timeout)
}

proc fetched_offline(item: Str, destination: Path, mirror: Str) -> Result[Any, Error] {
  Ok(locks.fetch_input_with(parsed(item)?, destination, offline_download, mirror:)?.display())
}

let outcome: Result[Any, Error] = match args[0] {
  "load_sources" => sources(Path(args[1]))
  "find_input" => named(Path(args[1]), args[2])
  "load_budgets" => budgets(Path(args[1]))
  "budget_for" => budget(Path(args[1]), args[2])
  "load_bootstrap" => bootstrap(Path(args[1]))
  "verify_file" => verified(Path(args[1]), args[2])
  "fetch_input" => fetched(args[1], Path(args[2]), args[3], args[4])
  "fetch_offline" => fetched_offline(args[1], Path(args[2]), args[3])
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(locks.LockError.Invalid {reason, path: source}) => {
    print json.encode({lock_error: reason, path: source.display()})?
  }
  Err(locks.FetchError.Unserved {message}) => { print json.encode({fetch_error: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
