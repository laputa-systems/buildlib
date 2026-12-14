use hashing

proc digest(source: Path) -> Result[Any, Error] {
  Ok(hashing.digest_file(source)?)
}

proc sha256(source: Path) -> Result[Any, Error] {
  Ok(hashing.sha256_file(source)?)
}

let outcome: Result[Any, Error] = match args[0] {
  "digest_file" => digest(Path(args[1]))
  "sha256_file" => sha256(Path(args[1]))
  "is_sha256" => Ok(hashing.is_sha256(args[1]))
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
