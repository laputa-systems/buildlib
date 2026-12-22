const noise = "[   12.345678] random: crng init done\r\n"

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

proc pieces(fd: Int, text: Str, size: Int) [net, process, time, error] -> Result[Unit, Error] {
  let data = bytes.from_text(text)
  var at = 0
  while at < data.len() {
    let stop = if at + size < data.len() { at + size } else { data.len() }
    send(fd, data[at..stop].utf8()?)?
    time.sleep(2ms)
    at = stop
  }
}

proc serve(fd: Int, mode: Str, line: Str) [net, process, time, error] -> Result[Unit, Error] {
  match mode {
    "lost" | "hup" => return
    "echo" => {
      send(fd, f"{line}\r\n")?
      time.sleep(5s)
      return
    }
    "trickle" => {
      send(fd, f"{line}\r\n")?
      loop {
        send(fd, "x")?
        time.sleep(20ms)
      }
    }
    "huge" => {
      send(fd, "x".repeat(9000000)?)?
      time.sleep(5s)
      return
    }
    else => {}
  }

  let ran = run.capture --text /bin/sh -c $line
  let output = ran.stdout.replace("\n", with: "\r\n")
  send(fd, f"{line}\r\n")?
  match mode {
    "split" => pieces(fd, output, 4)?
    "noisy" => {
      for part in output.split("\r\n") {
        send(fd, noise)?
        send(fd, f"{part}\r\n")?
      }

      send(fd, noise)?
    }
    else => send(fd, output)?
  }

  time.sleep(100ms)
}

proc main(socket: Path, mode: Str, record: Path) [fs, net, process, time, error] {
  let listener = linux.socket(1, 1)?
  linux.bind(listener, {family: "unix", address: socket.display(), port: 0, scope_id: 0})?
  linux.listen(listener)?
  record.write("")
  var lines: List[Str] = []
  loop {
    let peer = linux.accept(listener)?
    if mode == "drop" {
      let _ = unix.read_fd(peer.fd, 1024)
      unix.close_fd(peer.fd)
      continue
    }
    let hung_up = mode == "hup" and "hangup" in unix.poll_fd(peer.fd, [], timeout_ms: 30)?
    let line = if hung_up { "" } else { read_line(peer.fd) ?? "" }
    lines += [line]
    record.write(lines.join("\n") + "\n")
    let _ = serve(peer.fd, mode, line)
    unix.close_fd(peer.fd)
  }
}
