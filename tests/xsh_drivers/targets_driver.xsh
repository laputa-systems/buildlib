use targets

proc described(target: targets.Target) -> Any {
  {
    triple: target.triple,
    machine: target.machine,
    os: target.os,
    family: targets.family(target),
    executable_format: targets.executable_format(target),
    linux: targets.linux_details(target),
  }
}

proc one(found: Result[targets.Target, Error]) -> Result[Any, Error] {
  Ok(described(found?))
}

let outcome: Result[Any, Error] = match args[0] {
  "triples" => Ok(targets.TRIPLES)
  "all" => Ok([described(target) for target in targets.all()])
  "target_for_triple" => one(targets.target_for_triple(args[1]))
  "target_for_host" => one(targets.target_for_host(args[1], args[2]))
  "native_target" => one(targets.native_target())
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(targets.TargetError.Unsupported {message}) => { print json.encode({unsupported: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
