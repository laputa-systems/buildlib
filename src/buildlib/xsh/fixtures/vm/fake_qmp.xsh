use json

proc read_line(fd: Int) [net, process, time, error] -> Result[Str, Error] {
  var seen = b""
  loop {
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 10000)?
    return Err(error.failure("no command arrived")) when ready.is_empty()
    let part = unix.read_fd(fd, 4096)?
    return Err(error.failure("peer closed before a command")) when part.is_empty()
    seen = bytes.concat([seen, part])
    let ends = regex.find_bytes("\n", seen)?
    return seen.slice(0, ends[0].start).utf8()? when ! ends.is_empty()
  }
}

proc send(fd: Int, text: Str) [net, process, error] -> Result[Unit, Error] {
  let data = bytes.from_text(text)
  var sent = 0
  while sent < data.len() {
    sent += unix.write_fd(fd, data.slice(sent))?
  }
}

proc serve(fd: Int, mode: Str, record: Path) [fs, net, process, time, error] -> Result[Unit, Error] {
  send(fd, "{\"QMP\": {\"version\": {\"qemu\": {\"major\": 11, \"minor\": 1, \"micro\": 4}, \"package\": \"fake-qmp\"}, \"capabilities\": []}}\n")?
  var seen: List[Str] = []
  let capabilities = read_line(fd)?
  seen += [capabilities]
  record.write(seen.join("\n") + "\n")
  let caps = json.decode(capabilities)?
  send(fd, json.encode({id: json.get(caps, ["id"], 0), return: {}})? + "\n")?
  let query = read_line(fd)?
  seen += [query]
  record.write(seen.join("\n") + "\n")
  let request = json.decode(query)?
  let id = json.get(request, ["id"], 0)
  match mode {
    "ok" => send(
      fd,
      json.encode({id: id, return: {device: "disk0", stats: {rd_bytes: 4096, wr_bytes: 8192}}})? + "\n",
    )?,
    "error" => send(
      fd,
      json.encode({id: id, error: {class: "GenericError", desc: "no such block device: missing"}})? + "\n",
    )?,
    "events" => {
      send(fd, json.encode({event: "BLOCK_IO_ERROR", data: {device: "disk0", operation: "write"}})? + "\n")?
      time.sleep(20ms)
      send(fd, json.encode({event: "STOP"})? + "\n")?
      time.sleep(20ms)
      send(fd, json.encode({id: id, return: {events_skipped: true, value: 7}})? + "\n")?
    }
    "close" => { return }
    "wrong-id" => send(fd, json.encode({id: json.get(request, ["id"], 0).require(Int)? + 1, return: {}})? + "\n")?
    "huge" => {
      send(fd, "x".repeat(1048577)? + "\n")?
      return
    }
    "flood" => {
      send(fd, "x".repeat(1048577)?)?
      time.sleep(100ms)
      return
    }
    "stall" => loop { time.sleep(50ms) },
    else => {},
  }

  time.sleep(50ms)
}

proc main(socket: Path, mode: Str, record: Path) [fs, net, process, time, error] {
  let listener = linux.socket(1, 1)?
  linux.bind(listener, {family: "unix", address: socket.display(), port: 0, scope_id: 0})?
  linux.listen(listener)?
  record.write("")
  loop {
    let peer = linux.accept(listener)?
    let _ = serve(peer.fd, mode, record)
    unix.close_fd(peer.fd)
  }
}
