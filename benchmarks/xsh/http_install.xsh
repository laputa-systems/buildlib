use tool_install

let origin = args[0]

proc fetch(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let local = origin + url["https://github.com".count_chars()..]
  tool_install.fetch_release(local, size, dest)
}

proc repair(arguments: List[Str]) -> Result[Unit, Error] {
  let options = tool_install.parse_options(arguments, "repair")?
  let _ = tool_install.check_selected(options, fetch, true)?
  Ok()
}

let result = if args[2] == "repair" {
  repair(args[3..])
} else {
  tool_install.install_command(args[1..], fetch)
}
match result {
  Ok(_) => {}
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
