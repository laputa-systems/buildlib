use safe_extract

error Refusal = Listed

# Report every member, then refuse, so the caller can run its own acceptance check.
proc report(members: List[safe_extract.Member]) -> Result[Unit, Error] {
  let described = [
    match member.kind {
      safe_extract.File => {name: member.name, kind: "file", size: member.size, mode: member.mode, link: ""}
      safe_extract.Directory => {name: member.name, kind: "directory", size: member.size, mode: member.mode, link: ""}
      safe_extract.Symlink(target) => {name: member.name, kind: "symlink", size: member.size, mode: member.mode, link: target}
      safe_extract.Hardlink(origin) => {name: member.name, kind: "hardlink", size: member.size, mode: member.mode, link: origin}
    }
    for member in members
  ]
  eprint f"members {json.encode(described)?}"
  Err(Refusal.Listed("listed"))
}

let source = Path(args[1])
let destination = Path(args[2])
let outcome = if args[0] == "list" {
  safe_extract.extract(source, destination, accept: report)
} else {
  safe_extract.extract(source, destination)
}
match outcome {
  Ok(_) => { print json.encode({value: null})? }
  Err(Refusal.Listed) => { print json.encode({value: null})? }
  Err(safe_extract.ExtractError.Unsafe {message}) => { print json.encode({unsafe: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
