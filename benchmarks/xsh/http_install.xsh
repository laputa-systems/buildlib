use tool_install

let origin = args[0]

proc fetch(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let local = origin + url["https://github.com".count_chars()..]
  tool_install.fetch_release(local, size, dest)
}

match tool_install.install_command(args[1..], fetch) {
  Ok(_) => {}
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
