use tool_cache
use tool_install

proc fetch_release(url: Str, size: Int) -> Result[Bytes, Error] {
  let response: NetResponse = net.request({url: url, method: "GET", max_body_bytes: size + 1, fail_status: true})?
  let {body} = response
  Ok(body)
}

proc dispatch(arguments: List[Str]) -> Result[Path, Error] {
  if arguments.len() == 9 and arguments[0] == "tools" and arguments[1] == "cached" and
     arguments[3] == "--lock" and arguments[5] == "--cache" and arguments[7] == "--target" {
    return tool_cache.cached_directory(Path(arguments[4]), arguments[2], Path(arguments[6]), arguments[8])
  }
  tool_install.install_command(arguments, fetch_release)
}

match dispatch(args) {
  Ok(directory) => print $directory
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
