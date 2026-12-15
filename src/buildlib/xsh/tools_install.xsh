##! `tools install` alone, so its launch prepares only what an install needs.
##! A `cli` entry is pruned to what it reaches; it receives raw arguments after `-- --`.
use tool_install

# XSH #136 rejects the imported downloader when passed directly as a callback.
proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  tool_install.fetch_release(url, size, dest)
}

cli main(...args: List[Str]) {
  # A usage error leaves through `?` here, with `cli.parse`'s own status.
  let options = tool_install.parse_install(args)?
  match tool_install.install_selected(options, fetch_release) {
    Ok(_) => {}
    Err(failure) => {
      eprint f"buildlib: {failure.message}"
      exit 1
    }
  }
}
