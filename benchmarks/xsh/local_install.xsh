use tool_install

error LocalError = UnexpectedUrl

if args.len() < 2 {
  eprint "usage: local_install.xsh RELEASE_URL ARCHIVE tools install ..."
  exit 2
}
let declared = args[0]
let fixture = Path(args[1])

proc fixture_body(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  if url != declared {
    return Err(LocalError.UnexpectedUrl("unknown fixture URL"))
  }
  let _ = fs.copy_file(fixture, dest)?
  Ok()
}

match tool_install.install_command([args[i] for i in range(2, args.len())], fixture_body) {
  Ok(directory) => print $directory
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
