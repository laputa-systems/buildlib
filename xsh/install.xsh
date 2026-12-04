use tool_install

proc fetch_release(url: Str, size: Int) -> Result[Bytes, Error] {
  let response: NetResponse = net.request({url: url, method: "GET", max_body_bytes: size + 1, fail_status: true})?
  let {body} = response
  Ok(body)
}

match tool_install.install_command(args, fetch_release) {
  Ok(directory) => print $directory
  Err(failure) => {
    eprint f"buildlib: {failure.message}"
    exit 1
  }
}
