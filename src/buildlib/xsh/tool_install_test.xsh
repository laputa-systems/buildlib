use archive
use binaries
use elf_file
use targets
use archives
use release_assets
use tool_cache
use tool_install

const TRIPLE = "aarch64-apple-darwin"
const LINUX = "x86_64-unknown-linux-musl"
const LINUX_ARM = "aarch64-unknown-linux-musl"

type CommandRun = {code: Int, stdout: Str, stderr: Str}

type PinRec = {name: Str, size: Int, sha256: Str}
type EntryRec = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[PinRec]}
type ArchiveSpec = {tool: Str, tag: Str, version: Str, triple: Str, archive: Path, sha256: Str?, size: Int?, name: Str?}
type Fixture = {lock: Path, directory: Path}

proc spec(tool: Str, tag: Str, version: Str, triple: Str, archive: Path, sha256: Str? = null, size: Int? = null, name: Str? = null) -> ArchiveSpec {
  ArchiveSpec(tool:, tag:, version:, triple:, archive:, sha256:, size:, name:)
}

proc fetch_fixture(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = size
  let directory = env.get_or("INSTALL_FIXTURE", "")?
  let attempts = fp"{directory}/attempts"
  let before = if attempts.exists()? { attempts.read_text()? } else { "" }
  attempts.write(f"{before}{url}\n")
  let files = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in files {
    return Err(tool_cache.CacheError.Unavailable("HTTP Error 404 Not Found"))
  }
  let name = files.get(url)?.require(Str)?
  let _ = fs.copy_file(fp"{directory}/{name}", dest)?
  Ok()
}

proc fixture_multi(ctx: TestContext, name: Str, specs: List[ArchiveSpec]) -> Result[Fixture, Error] {
  let directory = test.temp_dir(ctx, name: f"install-{name}")?
  var entries: Map[EntryRec] = {}
  var urls: Map[Str] = {}
  var index = 0
  for item in specs {
    let asset = item.name ?? tool_cache.expected_asset(item.tool, item.version, item.triple)?
    let repository = tool_cache.release_rules(item.tool)?.repository
    let data = item.archive.read_bytes()?
    let sha = item.sha256 ?? hash.sha256(data).hex()
    let sized = item.size ?? data.len()
    let local = f"asset-{index}.bin"
    fp"{directory}/{local}".write(data)
    let url = f"https://github.com/{repository}/releases/download/{item.tag}/{asset}"
    urls = urls.set(url, local)
    let assets: Map[PinRec] = {[item.triple]: PinRec(name: asset, size: sized, sha256: sha)}
    entries = entries.set(item.tool, EntryRec(repository:, product: item.tool, tag: item.tag, version: item.version, assets:))
    index += 1
  }
  fp"{directory}/urls.json".write(json.encode(urls)?)
  let lock = fp"{directory}/tools.lock.json"
  lock.write(json.encode({schema: 1, tools: entries})?)
  Ok(Fixture(lock:, directory:))
}

proc install_from(fixture: Fixture, tool: Str, cache: Path, triple: Str, max_entries: Int = 65536) -> Result[Path, Error] {
  let inner = env ({INSTALL_FIXTURE: fixture.directory.display()}) {
    tool_install.install(fixture.lock, tool, cache, triple, fetch_fixture, max_entries:)
  }?
  inner
}

proc check_from(fixture: Fixture, tools: List[Str], cache: Path, triple: Str, repair: Bool) -> Result[Bool, Error] {
  let options = tool_install.InstallOptions(lock: fixture.lock, cache: cache, target: triple, tools:)
  let inner = env ({INSTALL_FIXTURE: fixture.directory.display()}) {
    tool_install.check_selected(options, fetch_fixture, repair)
  }?
  inner
}

proc attempts(fixture: Fixture) -> Result[List[Str], Error] {
  let path = fp"{fixture.directory}/attempts"
  if !path.exists()? { return Ok([]) }
  Ok(path.read_lines()?)
}

proc mode_of(path: Path) -> Result[Int, Error] {
  Ok(fs.stat(path, follow_symlinks: false)?.mode.bit_and(0o7777))
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  if !directory.exists()? { return Ok([]) }
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

proc make_archive(ctx: TestContext, name: Str, members: List[archives.Member]) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: f"archive-{name}")?
  archives.write_xz_tar(fp"{directory}/{name}.tar.xz", members)
}

proc verify_cli(ctx: TestContext, fixture: Fixture, tools: List[Str], cache: Path, triple: Str) -> Result[CommandRun, Error] {
  let directory = fp"{fixture.directory}/cli"
  directory.mkdir(parents: true)?
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  let environment: Map[Str] = {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: fixture.directory.display()}
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{ctx.core_dir}/install.xsh".display(), "--", "tools", "verify", @tools,
       "--lock", fixture.lock.display(), "--cache", cache.display(), "--target", triple],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    CommandRun(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc exceed_fetch(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = url
  let _ = dest
  Err(NetError.Other(message: f"response body exceeds {size} bytes", status: null))
}

proc run_cli(ctx: TestContext, arguments: List[Str], directory: Path, environment: Map[Str]) -> Result[CommandRun, Error] {
  let out = fs.temp_sibling(fp"{directory}/cli-out")?
  let err = fs.temp_sibling(fp"{directory}/cli-err")?
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{ctx.core_dir}/install.xsh".display(), "--", @arguments],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    CommandRun(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc fixture_install_script(ctx: TestContext, directory: Path) -> Result[Path, Error] {
  let modules = fp"{directory}/fixture-modules"
  modules.mkdir(parents: true)?
  let original = fp"{ctx.core_dir}/install.xsh".read_text()?
  let old_fetch = "proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {\n  tool_install.fetch_release(url, size, dest)\n}"
  let new_fetch = r"""proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = size
  let directory = env.get_or("INSTALL_FIXTURE", "")?
  let attempts = fp"{directory}/attempts"
  let before = if attempts.exists()? { attempts.read_text()? } else { "" }
  attempts.write(f"{before}{url}\n")
  let files = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in files {
    return Err(tool_cache.CacheError.Unavailable("HTTP Error 404 Not Found"))
  }
  let _ = fs.copy_file(fp"{directory}/{files.get(url)?.require(Str)?}", dest)?
  Ok()
}"""
  let old_https = "proc fetch_https(url: Str) -> Result[Bytes, Error] {\n  tool_lock.fetch_https(url)\n}"
  let new_https = r"""proc fetch_https(url: Str) -> Result[Bytes, Error] {
  let directory = env.get_or("LOCK_FIXTURE", "")?
  let documents = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in documents {
    return Err(NetError.Status(message: "missing", status: 404))
  }
  Ok(bytes.from_text(documents.get(url)?.require(Str)?))
}"""
  assert old_fetch in original and old_https in original
  let modified = original.replace(old_fetch, with: new_fetch).replace(old_https, with: new_https)
  fp"{modules}/install.xsh".write(modified)
  Ok(fp"{modules}/install.xsh")
}

proc run_cli_fixture(ctx: TestContext, fixture: Fixture, arguments: List[Str], directory: Path,
                     extras: Map[Str] = {}) -> Result[CommandRun, Error] {
  directory.mkdir(parents: true)?
  let script = fixture_install_script(ctx, directory)?
  let out = fs.temp_sibling(fp"{directory}/cli-out")?
  let err = fs.temp_sibling(fp"{directory}/cli-err")?
  var environment: Map[Str] = {
    XSH_MODULE_PATH: f"{script.parent().display()}:{ctx.core_dir.display()}",
    TMPDIR: fixture.directory.display(), INSTALL_FIXTURE: fixture.directory.display(),
    LOCK_FIXTURE: fixture.directory.display(),
  }
  for item in extras { environment = environment.set(item.key, item.value) }
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script.display(), "--", @arguments],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    CommandRun(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc rg_release_fixture(ctx: TestContext, name: Str, tag: Str = "t9") -> Result[Fixture, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let triples = [TRIPLE, LINUX, LINUX_ARM]
  var urls: Map[Str] = {}
  var sums = ""
  var api_assets: List[Str] = []
  for triple in triples {
    let archive = make_archive(ctx, f"{name}-{triple}", [
      archives.file(f"rg-{triple}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
    let data = archive.read_bytes()?
    let sha = hash.sha256(data).hex()
    let asset_name = tool_cache.expected_asset("rg", "", triple)?
    fp"{directory}/{triple}.bin".write(data)
    urls = urls.set(f"https://github.com/laputa-systems/rg/releases/download/{tag}/{asset_name}", f"{triple}.bin")
    sums += f"{sha}  {asset_name}\n"
    api_assets += [f"{{\"name\":\"{asset_name}\",\"size\":{data.len()}}}"]
  }
  let sums_url = f"https://github.com/laputa-systems/rg/releases/download/{tag}/SHA256SUMS"
  let api_url = f"https://api.github.com/repos/laputa-systems/rg/releases/tags/{tag}"
  urls = urls.set(sums_url, sums).set(api_url, "{\"assets\":[" + api_assets.join(separator: ",") + "]}")
  fp"{directory}/urls.json".write(json.encode(urls)?)
  Ok(Fixture(lock: fp"{directory}/tools.lock.json", directory:))
}

proc fetch_partial(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = url
  let _ = size
  dest.write(bytes.from_text("partial download"))
  Err(tool_cache.CacheError.Unavailable("connection interrupted"))
}

proc fetch_appearing(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  fetch_fixture(url, size, dest)?
  let final = env.get_or("APPEAR_FINAL", "")?
  let mode = env.get_or("APPEAR_MODE", "")?
  if final != "" {
    let root = Path(final)
    if mode == "stale" {
      fp"{root}/bin".mkdir(parents: true)?
      fp"{root}/bin/cmake".write("stale", mode: 0o755)?
    } else if mode == "invalid" {
      fp"{root}/bin".mkdir(parents: true)?
    } else if mode == "swap" {
      let parent = root.parent()
      let base = parent.parent()
      let moved = fp"{base}/moved"
      let outside = fp"{base}/outside"
      parent.rename(to: moved)?
      if !outside.exists()? { outside.mkdir(parents: true)? }
      for entry in fs.children(moved)? {
        let unrelated = fp"{outside}/{entry.name}"
        unrelated.mkdir(parents: true)?
        fp"{unrelated}/sentinel".write("untouched")
      }
      fp"{outside}/sentinel".write("outside")
      fs.symlink(outside, parent)?
    }
  }
  Ok()
}

proc check_action(ctx: TestContext, fixture: Fixture, action: Str, tools: List[Str], cache: Path, triple: Str) -> Result[CommandRun, Error] {
  let directory = fp"{fixture.directory}/cli-{action}-{tools.join(separator: "_")}"
  directory.mkdir(parents: true)?
  let arguments = ["tools", action, @tools, "--lock", fixture.lock.display(), "--cache", cache.display(),
                   "--target", triple]
  run_cli_fixture(ctx, fixture, arguments, directory)
}

proc file_row(escaped: Str, data: Bytes, mode: Str = "0755") -> Result[Str, Error] {
  Ok(f"f {mode} {data.len()} {hash.sha256(data).hex()} {escaped}")
}

proc tree_snapshot(directory: Path, prefix: Str = "") -> Result[List[Str], Error] {
  var rows: List[Str] = []
  for entry in fs.children(directory)? |> sort-by { |item| item.name } |> collect() {
    let relative = if prefix == "" { entry.name } else { f"{prefix}/{entry.name}" }
    let info = fs.stat(entry.path, follow_symlinks: false)?
    if info.kind == "dir" {
      rows += [f"d {relative}"]
      rows += tree_snapshot(entry.path, relative)?
    } else if info.kind == "symlink" {
      rows += [f"l {relative} {entry.path.readlink()?.display()}"]
    } else {
      rows += [f"f {relative} {hash.sha256(entry.path.read_bytes()?).hex()}"]
    }
  }
  Ok(rows)
}

const CONCURRENT_INSTALL = r"""use tool_cache
use tool_install

proc blocking_fetch(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = size
  let directory = env.get_or("INSTALL_FIXTURE", "")?
  let id = env.get_or("CONCURRENT_CHILD", "")?
  fp"{directory}/fetch-{id}".write(url)
  var waited = 0
  while !fp"{directory}/release".exists()? {
    waited += 1
    if waited > 3000 { return Err(tool_cache.CacheError.Unavailable("release marker never appeared")) }
    time.sleep(10ms)?
  }
  let files = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in files {
    return Err(tool_cache.CacheError.Unavailable("HTTP Error 404 Not Found"))
  }
  let _ = fs.copy_file(fp"{directory}/{files.get(url)?.require(Str)?}", dest)?
  Ok()
}

let selected = tool_install.install(Path(args[0]), "rg", Path(args[1]), args[2], blocking_fetch)?
print $selected
"""

proc spawn_concurrent(ctx: TestContext, fixture: Fixture, script: Path, cache: Path, id: Str,
                      directory: Path) -> Result[ProcessHandle, Error] {
  let out = fp"{directory}/out-{id}"
  let err = fp"{directory}/err-{id}"
  let handle = spawn process.command_argv(ctx.xsh_bin,
    [ctx.xsh_bin.display(), script.display(), fixture.lock.display(), cache.display(), TRIPLE],
    cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: fixture.directory.display(),
                          INSTALL_FIXTURE: fixture.directory.display(), CONCURRENT_CHILD: id},
    stdout: out, stderr: err, stdin: p"/dev/null")?
  Ok(handle)
}



test test_install_rejects_an_invalid_manifest_escape { |ctx|
  let archive = make_archive(ctx, "escape", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("a/b", bytes.from_text("payload"), 0o644),
  ])?
  let fixture = fixture_multi(ctx, "escape", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let digest = hash.sha256(bytes.from_text("payload")).hex()
  fp"{bindir}/.buildlib-manifest".write(f"buildlib-manifest 1\nf 0644 7 {digest} a%2Fb\nend 1\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let ran = verify_cli(ctx, fixture, ["rg"], cache, TRIPLE)?
  assert ran.code == 1, ran.stderr
  assert ran.stdout == f"rg failed {bindir}: .buildlib-manifest: not a buildlib manifest\n", ran.stdout
  assert ran.stderr == "", ran.stderr
}

test test_install_rejects_a_malformed_manifest_row { |ctx|
  let archive = make_archive(ctx, "row", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "row", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let program = fp"{bindir}/rg"
  let data = program.read_bytes()?
  let digest = hash.sha256(data).hex()
  fp"{bindir}/.buildlib-manifest".write(f"buildlib-manifest 1\nx 0755 {data.len()} {digest} rg\nend 1\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let ran = verify_cli(ctx, fixture, ["rg"], cache, TRIPLE)?
  assert ran.code == 1, ran.stderr
  assert ran.stdout == f"rg failed {bindir}: .buildlib-manifest: not a buildlib manifest\n", ran.stdout
  assert ran.stderr == "", ran.stderr
}

test test_install_rejects_a_duplicate_manifest_name { |ctx|
  let archive = make_archive(ctx, "duplicate-name", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "duplicate-name", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let data = fp"{bindir}/rg".read_bytes()?
  let digest = hash.sha256(data).hex()
  let row = f"f 0755 {data.len()} {digest} rg"
  fp"{bindir}/.buildlib-manifest".write(f"buildlib-manifest 1\n{row}\n{row}\nend 2\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let ran = verify_cli(ctx, fixture, ["rg"], cache, TRIPLE)?
  assert ran.code == 1, ran.stderr
  assert ran.stdout == f"rg failed {bindir}: .buildlib-manifest: not a buildlib manifest\n", ran.stdout
  assert ran.stderr == "", ran.stderr
}

test test_install_refuses_a_fetched_body_over_the_pinned_size { |ctx|
  let archive = make_archive(ctx, "fetch-over", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let suite = fixture_multi(ctx, "fetch-over", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{suite.directory}/cache"
  let asset = tool_cache.expected_asset("rg", "", TRIPLE)?
  let url = f"https://github.com/laputa-systems/rg/releases/download/t1/{asset}"
  let pinned = archive.read_bytes()?.len()
  match tool_install.install(suite.lock, "rg", cache, TRIPLE, exceed_fetch) {
    Err(tool_cache.CacheError.Invalid {message}) => {
      assert message == f"{asset}: no URL served the pinned bytes: {asset}: {url} served more than the pinned {pinned} bytes", message
    }
    else => fail "a body over the pinned size was accepted"
  }
  assert child_names(fp"{cache}/rg")? == []
}

test test_install_refuses_a_served_archive_larger_than_pinned { |ctx|
  let archive = make_archive(ctx, "served-over", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let actual = archive.read_bytes()?.len()
  let pinned = actual - 1
  let fixture = fixture_multi(ctx, "served-over", [spec("rg", "t1", "", TRIPLE, archive, size: pinned)])?
  let cache = fp"{fixture.directory}/cache"
  let asset = tool_cache.expected_asset("rg", "", TRIPLE)?
  let url = f"https://github.com/laputa-systems/rg/releases/download/t1/{asset}"
  match install_from(fixture, "rg", cache, TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => {
      assert message == f"{asset}: no URL served the pinned bytes: {asset}: {url} served more than the pinned {pinned} bytes", message
    }
    else => fail "a served archive larger than pinned was accepted"
  }
  assert child_names(fp"{cache}/rg")? == []
}

test test_fetch_release_reports_real_http_failures { |ctx|
  let directory = test.temp_dir(ctx, name: "fetch-release-http")?
  let script = fp"{directory}/release.xsh"
  script.write("""use tool_cache
use tool_install
let url = args[0]
let size = args[1].parse_int()?
let dest = Path(args[2])
match tool_install.fetch_release(url, size, dest) {
  Ok(_) => print "ok"
  Err(tool_cache.CacheError.Unavailable {message}) => print f"unavailable {message}"
  Err(NetError.Status {message, status}) => print f"status {status ?? -1} {message}"
  Err(NetError.Redirect {message}) => print f"redirect {message}"
  Err(NetError.Other {message}) => print f"other {message}"
  Err(failure) => print f"error {failure.message}"
}
""")
  let cases = [
    {path: "/404",
     response: bytes.from_text("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
     expected: "unavailable HTTP Error 404 Not Found"},
    {path: "/big",
     response: bytes.concat([bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n"), bytes.from_text("0123456789X")]),
     expected: "other response body exceeds 10 bytes"},
  ]
  var index = 0
  for item in cases {
    let listener = net.listen("127.0.0.1", 0)?
    let url = f"http://127.0.0.1:{listener.port}{item.path}"
    let destination = fp"{directory}/dest-{index}"
    let out = fp"{directory}/out-{index}"
    let err = fp"{directory}/err-{index}"
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script.display(), url, "10", destination.display()],
      cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: directory.display()},
      stdout: out, stderr: err, stdin: p"/dev/null")?
    let conn = match listener.accept(timeout: 10s) {
      Ok(value) => value,
      Err(failure) => {
        let status = wait handle?
        return test.fail(f"{item.path} did not connect: {failure.message}; child {status.shell_code()?}: {err.read_text()?}")
      }
    }
    var request = bytes.from_text("")
    var headers_done = false
    while !headers_done {
      let chunk = conn.recv(4096, timeout: 2s)?
      if chunk.len() == 0 { break }
      request = bytes.concat([request, chunk])
      headers_done = "\r\n\r\n" in (request.utf8() ?? "")
    }
    conn.send(item.response)?
    conn.shutdown(how: .Write)?
    conn.close()?
    listener.close()?
    let status = wait handle?
    assert status.shell_code()? == 0, f"{item.path}: {err.read_text()?}"
    assert out.read_text()?.trim() == item.expected, f"{item.path}: {out.read_text()?}"
    index += 1
  }
}

test test_install_refuses_a_non_directory_cache_path_before_fetching { |ctx|
  let archive = make_archive(ctx, "cache-file", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "cache-file", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let key = hash.sha256(archive.read_bytes()?).hex()
  let final = fp"{cache}/rg/{key}"
  final.parent().mkdir(parents: true)?
  final.write("not a directory")
  fp"{fixture.directory}/urls.json".write("{}")
  match install_from(fixture, "rg", cache, TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"rg: cache path {final} is not a directory", message
    else => fail "a file at the cache path was accepted"
  }
}

test test_install_rejects_an_archive_manifest_member { |ctx|
  let archive = make_archive(ctx, "manifest-member", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file(".buildlib-manifest", bytes.from_text("forged"), 0o644),
  ])?
  let fixture = fixture_multi(ctx, "manifest-member", [spec("rg", "t1", "", TRIPLE, archive)])?
  match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "archive already has .buildlib-manifest", message
    else => fail "an archive manifest was installed"
  }
}

test test_parse_install_rejects_other_commands { |ctx|
  let _ = ctx
  match tool_install.parse_install(["bogus"]) {
    Err(tool_cache.CacheError.Invalid {message}) => {
      assert message == "usage: tools install TOOL... --lock PATH [--cache PATH] [--target TRIPLE]", message
    }
    else => fail "a non-install command was parsed"
  }
}

test test_install_refuses_a_manifest_over_the_size_limit { |ctx|
  let directory = test.temp_dir(ctx, name: "install-large-manifest")?
  let tree = fp"{directory}/tree"
  tree.mkdir()?
  fp"{tree}/rg-{TRIPLE}".write("#!/bin/sh\n", mode: 0o700)?
  let target = " ".repeat(1000)?
  for index in range(5700) {
    fs.symlink(Path(target), fp"{tree}/l{index}")?
  }
  let archive = release_assets.create_archive(tree, fp"{directory}/large.tar.xz", 0)?
  let fixture = fixture_multi(ctx, "large-manifest", [spec("rg", "t1", "", TRIPLE, archive)])?
  match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == ".buildlib-manifest: manifest too large", message
    else => fail "an oversized manifest was written"
  }
}

test test_cache_stage_enumeration_truncation_is_reported { |ctx|
  let archive = make_archive(ctx, "truncated-stage", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "truncated-stage", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let parent = fp"{cache}/rg"
  parent.mkdir(parents: true)?
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  let name = f".buildlib-stage-{host}-2147483647-{["a" for _ in range(32)].join(separator: "")}"
  let stage = fp"{parent}/{name}"
  stage.mkdir()?
  stage.chmod(0o700)?
  for index in range(9) {
    fp"{stage}/f{index}".write("")?
  }
  let _ = install_from(fixture, "rg", cache, TRIPLE, max_entries: 8)?
  assert child_names(stage)?.len() == 9, child_names(stage)?.join(separator: " ")
}

test test_cache_stage_listing_truncation_leaves_stale_stages { |ctx|
  let archive = make_archive(ctx, "truncated-listing", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "truncated-listing", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let parent = fp"{cache}/rg"
  parent.mkdir(parents: true)?
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  let name = f".buildlib-stage-{host}-2147483647-{["b" for _ in range(32)].join(separator: "")}"
  let stage = fp"{parent}/{name}"
  stage.mkdir()?
  stage.chmod(0o700)?
  for index in range(8) {
    fp"{parent}/f{index}".write("")?
  }
  let _ = install_from(fixture, "rg", cache, TRIPLE, max_entries: 8)?
  assert stage.exists()?, "a truncated cache listing still reaped the stale stage"
}

test test_install_refuses_a_payload_with_truncated_enumeration { |ctx|
  let directory = test.temp_dir(ctx, name: "install-many-payload")?
  let tree = fp"{directory}/tree"
  tree.mkdir()?
  fp"{tree}/rg-{TRIPLE}".write("#!/bin/sh\n", mode: 0o700)?
  for index in range(8) {
    fs.symlink(Path("."), fp"{tree}/s{index}")?
  }
  let archive_path = fp"{directory}/many.tar.xz"
  archive.create(dest: archive_path, root: tree, entries: [Path(".")], format: .Tar, compression: .Xz)?
  let fixture = fixture_multi(ctx, "many-payload", [spec("rg", "t1", "", TRIPLE, archive_path)])?
  match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE, max_entries: 8) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "could not enumerate the staged cache payload", message
    else => fail "a payload with truncated enumeration was accepted"
  }
}

test test_install_downloads_extracts_and_caches { |ctx|
  let archive = make_archive(ctx, "rg", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "flat-rg", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  assert bindir == fp"{cache}/rg/{sha}"
  assert fp"{bindir}/rg".read_bytes()? == bytes.from_text("#!/bin/sh\necho hi\n")
  assert mode_of(fp"{bindir}/rg")? == 493
  assert ! fp"{bindir}/rg-{TRIPLE}".exists()?
  assert child_names(bindir)? == [".buildlib-manifest", "rg"]
  assert attempts(fixture)? == [f"https://github.com/laputa-systems/rg/releases/download/t1/rg-{TRIPLE}.tar.xz"]
  assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == bindir
}

test test_install_bare_archives_publish_command_names { |ctx|
  for tool in ["rg", "fd", "jaq", "ast-grep"] {
    let archive = make_archive(ctx, tool, [archives.file(f"{tool}-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
    let fixture = fixture_multi(ctx, f"bare-{tool}", [spec(tool, "t1", "", TRIPLE, archive)])?
    let cache = fp"{fixture.directory}/cache"
    let bindir = install_from(fixture, tool, cache, TRIPLE)?
    assert fp"{bindir}/{tool}".is_file()?
    assert mode_of(fp"{bindir}/{tool}")? == 493
    assert ! fp"{bindir}/{tool}-{TRIPLE}".exists()?
  }
}

test test_install_kache_pairs_locked_binaries { |ctx|
  let frontend = make_archive(ctx, "kache", [archives.file(f"kache-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache\n"), 0o700)])?
  let engine = make_archive(ctx, "kache-engine", [archives.file(f"kache-engine-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache-engine\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "kache", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "release-kache", "", TRIPLE, engine),
  ])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "kache", cache, TRIPLE)?
  assert fp"{bindir}/kache".read_bytes()? == bytes.from_text("#!/bin/sh\necho kache\n")
  assert fp"{bindir}/kache-engine".read_bytes()? == bytes.from_text("#!/bin/sh\necho kache-engine\n")
  assert child_names(bindir)? == [".buildlib-manifest", "kache", "kache-engine"]
  assert attempts(fixture)?.len() == 2
  assert install_from(fixture, "kache", cache, TRIPLE)? == bindir
  assert attempts(fixture)?.len() == 2
  let mismatched = fixture_multi(ctx, "kache-mismatch", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "other-release", "", TRIPLE, engine),
  ])?
  match install_from(mismatched, "kache", cache, TRIPLE) {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message == "kache and kache-engine must pin the same release tag", message
    else => fail "mismatched kache tags were installed"
  }
  let missing = make_archive(ctx, "kache-engine-missing", [archives.file("unrelated-program", bytes.from_text("no"), 0o700)])?
  let bad = fixture_multi(ctx, "kache-missing", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "release-kache", "", TRIPLE, missing),
  ])?
  match install_from(bad, "kache", fp"{bad.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"kache-engine-{TRIPLE}.tar.xz: missing executable kache-engine-{TRIPLE}", message
    else => fail "an engine archive without its binary was installed"
  }
}

test test_install_shuck_alias_and_refusal { |ctx|
  let archive = make_archive(ctx, "shuck", [archives.file(f"shuck-{TRIPLE}", bytes.from_text("#!/bin/sh\necho shellcheck\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "shuck", [spec("shuck", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "shuck", cache, TRIPLE)?
  assert child_names(bindir)? == [".buildlib-manifest", "shellcheck", "shuck"]
  assert fp"{bindir}/shellcheck".readlink()?.display() == "shuck"
  assert tool_cache.cached_directory(fixture.lock, "shuck", cache, TRIPLE)? == bindir
  let conflicting = make_archive(ctx, "shuck-alias", [
    archives.file(f"shuck-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("shellcheck", bytes.from_text("#!/bin/sh\n"), 0o700),
  ])?
  let bad = fixture_multi(ctx, "shuck-conflict", [spec("shuck", "t1", "", TRIPLE, conflicting)])?
  match install_from(bad, "shuck", fp"{bad.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"shuck-{TRIPLE}.tar.xz: archive already has shellcheck", message
    else => fail "an archive shipping shellcheck was installed"
  }
  assert child_names(fp"{bad.directory}/cache/shuck")? == []
}

test test_install_wrapped_mold_and_git_layouts { |ctx|
  let cmake = make_archive(ctx, "cmake", [
    archives.directory("cmake-4.4.5-x/"), archives.directory("cmake-4.4.5-x/bin/"),
    archives.file("cmake-4.4.5-x/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("cmake-4.4.5-x/README", bytes.from_text("readme\n")),
  ])?
  let fixture = fixture_multi(ctx, "cmake", [spec("cmake", "t1", "4.4.5", LINUX_ARM, cmake)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, LINUX_ARM)?
  assert fp"{bindir}/cmake".is_file()?
  assert bindir.parent().name() == hash.sha256(cmake.read_bytes()?).hex()
  assert ! fp"{bindir.parent().parent()}/cmake-4.4.5-x".exists()?
  let members = [
    archives.directory("mold-3.0.0-aarch64-linux-musl/"),
    archives.directory("mold-3.0.0-aarch64-linux-musl/bin/"),
    archives.file("mold-3.0.0-aarch64-linux-musl/bin/mold", bytes.from_text("#!/bin/sh\n"), 0o700),
  ]
  let mold = make_archive(ctx, "mold", members)?
  let mold_fixture = fixture_multi(ctx, "mold", [spec("mold", "mold-musl-3.0.0", "3.0.0", LINUX_ARM, mold)])?
  let mold_bindir = install_from(mold_fixture, "mold", fp"{mold_fixture.directory}/cache", LINUX_ARM)?
  assert fp"{mold_bindir}/mold".is_file()?
  let name = "mold-3.0.0-aarch64-linux-musl.tar.gz"
  let old = archives.write_tar(fp"{ctx.temp_root}/{name}", members)?
  let gzip = fixture_multi(ctx, "gzip", [spec("mold", "mold-musl-3.0.0", "3.0.0", LINUX_ARM, old, name:)])?
  let legacy = install_from(gzip, "mold", fp"{gzip.directory}/cache", LINUX_ARM)?
  assert fp"{legacy}/mold".read_text()? == "#!/bin/sh\n"
  assert attempts(gzip)? == [f"https://github.com/joshuarli/mold/releases/download/mold-musl-3.0.0/{name}"]
  let git_flat = make_archive(ctx, "git-flat", [
    archives.file("git", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.hardlink("git-shell", "git"),
  ])?
  let git_fixture = fixture_multi(ctx, "git-flat", [spec("git", "t1", "2.50.0", TRIPLE, git_flat)])?
  let git_cache = fp"{git_fixture.directory}/cache"
  let git_root = install_from(git_fixture, "git", git_cache, TRIPLE)?
  assert git_root == fp"{git_cache}/git/{hash.sha256(git_flat.read_bytes()?).hex()}"
  assert fp"{git_root}/git".is_file()? and fp"{git_root}/git-shell".is_file()?
  let git_bin = make_archive(ctx, "git-bin", [
    archives.directory("bin/"), archives.file("bin/git", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.directory("libexec/"), archives.directory("libexec/git-core/"),
    archives.symlink("libexec/git-core/git-upload-pack", "../../bin/git"),
  ])?
  let bin_fixture = fixture_multi(ctx, "git-bin", [spec("git", "t1", "2.51.0", TRIPLE, git_bin)])?
  let bin_cache = fp"{bin_fixture.directory}/cache"
  let bin_dir = install_from(bin_fixture, "git", bin_cache, TRIPLE)?
  assert fp"{bin_dir}/git".is_file()?
  assert fp"{bin_dir}/git".parent().name() == "bin"
}

test test_install_rejects_unsafe_archive_members_and_link_targets { |ctx|
  let path_cases = ["../evil", "/abs/evil", "a/../../evil", "..", "a/../b", ".", "./"]
  var index = 0
  for name in path_cases {
    let archive = make_archive(ctx, f"badpath-{index}", [archives.file(name, bytes.from_text("x"))])?
    let fixture = fixture_multi(ctx, f"badpath-{index}", [spec("rg", "t1", "", TRIPLE, archive)])?
    let outcome = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)
    let message = match outcome {
      Err(failure) => failure.message
      Ok(_) => {
        assert false, f"{name} was installed"
        ""
      }
    }
    assert "Unsafe" in message or "Corrupt" in message or "verified archive lacks a usable declared executable" in message, f"{name}: {message}"
    assert child_names(fp"{fixture.directory}/cache/rg")? == []
    index += 1
  }
  let link_cases = [
    {target: "", message: "unsafe archive link target: ''"},
    {target: "..", message: "archive link escapes the root: '..'"},
    {target: "../x", message: "archive link escapes the root: '../x'"},
    {target: "../../x", message: "archive link escapes the root: '../../x'"},
  ]
  var link_index = 0
  for item in link_cases {
    let entries = if item.target == "../../x" {
      [archives.symlink("sub/l", item.target), archives.directory("sub/")]
    } else {
      [archives.symlink("l", item.target)]
    }
    let archive = make_archive(ctx, f"badlink-{link_index}", entries)?
    let fixture = fixture_multi(ctx, f"badlink-{link_index}", [spec("rg", "t1", "", TRIPLE, archive)])?
    let message = match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
      Err(failure) => failure.message
      Ok(_) => {
        assert false, f"{item.target} was installed"
        ""
      }
    }
    assert "Unsafe" in message or "Corrupt" in message, f"{item.target}: {message}"
    link_index += 1
  }
}

test test_install_refuses_writes_through_escaping_links_and_rolls_back { |ctx|
  let archive = make_archive(ctx, "through", [
    archives.symlink("s", "."), archives.symlink("a", "s/.."), archives.file("a/evil", bytes.from_text("x"))])?
  let fixture = fixture_multi(ctx, "through", [spec("rg", "t1", "", TRIPLE, archive)])?
  let message = match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
    Err(failure) => failure.message
    Ok(_) => {
      assert false, "an archive writing through a link was installed"
      ""
    }
  }
  assert "Unsafe" in message or "member path escapes the root: 'a/evil'" in message, message
  assert ! (fs.children(fixture.directory)? |> any { |entry| entry.name == "evil" })
  let rollback = make_archive(ctx, "rollback", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("../outside", bytes.from_text("wrong"))])?
  let second = fixture_multi(ctx, "rollback", [spec("rg", "t1", "", TRIPLE, rollback)])?
  assert install_from(second, "rg", fp"{second.directory}/cache", TRIPLE) is Err(_)
  assert child_names(fp"{second.directory}/cache/rg")? == []
  assert ! fp"{second.directory.parent()}/outside".exists()?
}

test test_install_accepts_inside_symlinks_and_replaces_names { |ctx|
  let archive = make_archive(ctx, "inside", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.directory("lib/"), archives.file("lib/libfoo.so.1", bytes.from_text("elf\n")),
    archives.symlink("lib/libfoo.so", "libfoo.so.1"),
    archives.symlink("dup", "first"), archives.symlink("dup", "second"),
    archives.directory("sub/"), archives.symlink("sub/up", "../ok"), archives.file("ok", bytes.from_text("target\n")),
    archives.symlink("alias", "ok"), archives.file("alias", bytes.from_text("updated\n")),
  ])?
  let fixture = fixture_multi(ctx, "inside", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  let link = fp"{bindir}/lib/libfoo.so"
  assert link.is_symlink()?
  assert link.readlink()?.display() == "libfoo.so.1"
  assert fp"{bindir}/lib/libfoo.so.1".is_file()?
  assert fp"{bindir}/dup".readlink()?.display() == "second"
  assert fp"{bindir}/sub/up".readlink()?.display() == "../ok"
  assert fp"{bindir}/ok".is_file()?
  assert fp"{bindir}/alias".is_symlink()? or fp"{bindir}/alias".is_file()?
  assert fp"{bindir}/ok".read_bytes()? == bytes.from_text("updated\n") or fp"{bindir}/alias".read_bytes()? == bytes.from_text("updated\n")
}

test test_install_nested_out_of_order_members { |ctx|
  let archive = make_archive(ctx, "nested", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o755),
    archives.file("deep/nested/dir/tool", bytes.from_text("data\n")),
    archives.file("deep/nested/dir/tool2", bytes.from_text("more\n")),
    archives.directory("deep/nested/dir/"), archives.directory("deep/nested/"),
    archives.directory("deep/"), archives.directory("deep/"),
    archives.directory("lonely/a/b/c/"),
  ])?
  let fixture = fixture_multi(ctx, "nested", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert fp"{bindir}/deep/nested/dir/tool".is_file()?
  assert fp"{bindir}/lonely/a/b/c".is_dir()?
}

test test_install_member_mode_defaults_and_preserves { |ctx|
  let archive = make_archive(ctx, "modes", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.file("plain", bytes.from_text("x\n"), 0),
    archives.file("exec", bytes.from_text("x\n"), 0o755),
    archives.file("odd", bytes.from_text("x\n"), 0o640),
  ])?
  let fixture = fixture_multi(ctx, "modes", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert mode_of(fp"{bindir}/plain")? == 0o644
  assert mode_of(fp"{bindir}/exec")? == 0o755
  assert mode_of(fp"{bindir}/odd")? == 0o640
}

test test_install_rejects_missing_bin_and_symlink_top { |ctx|
  let missing_bin = make_archive(ctx, "cmake-missing", [
    archives.directory("cmake-4.4.5-x/"), archives.file("cmake-4.4.5-x/README", bytes.from_text("x\n"))])?
  let fixture = fixture_multi(ctx, "missing-bin", [spec("cmake", "t1", "4.4.5", TRIPLE, missing_bin)])?
  match install_from(fixture, "cmake", fp"{fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive has no bin directory", message
    else => fail "a wrapped archive without bin was installed"
  }
  let flat = make_archive(ctx, "cmake-flat", [archives.file("README", bytes.from_text("x"))])?
  let flat_fixture = fixture_multi(ctx, "flat-cmake", [spec("cmake", "t1", "4.4.5", TRIPLE, flat)])?
  match install_from(flat_fixture, "cmake", fp"{flat_fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive lacks a single top-level directory", message
    else => fail "a flat wrapped archive was installed"
  }
  let symlink_top = make_archive(ctx, "cmake-symlink", [archives.symlink("only", "target")])?
  let link_fixture = fixture_multi(ctx, "link-cmake", [spec("cmake", "t1", "4.4.5", TRIPLE, symlink_top)])?
  match install_from(link_fixture, "cmake", fp"{link_fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive lacks a single top-level directory", message
    else => fail "a single symlink top was installed"
  }
}

test test_install_rejects_digest_size_and_missing_archives { |ctx|
  let archive = make_archive(ctx, "digest", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let bad_sha = fixture_multi(ctx, "bad-sha", [spec("rg", "t1", "", TRIPLE, archive, sha256: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")])?
  match install_from(bad_sha, "rg", fp"{bad_sha.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "served sha256" in message and "pinned ffffffffffff" in message, message
    else => fail "a wrong digest was accepted"
  }
  assert child_names(fp"{bad_sha.directory}/cache/rg")? == []
  let bad_size = fixture_multi(ctx, "bad-size", [spec("rg", "t1", "", TRIPLE, archive, size: archive.read_bytes()?.len() + 1)])?
  match install_from(bad_size, "rg", fp"{bad_size.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "served" in message and "pinned" in message, message
    else => fail "a wrong size was accepted"
  }
  assert child_names(fp"{bad_size.directory}/cache/rg")? == []
  let missing = fixture_multi(ctx, "missing-url", [spec("rg", "t1", "", TRIPLE, archive)])?
  let urls = fp"{missing.directory}/urls.json"
  urls.write("{}")
  match install_from(missing, "rg", fp"{missing.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "no URL served the pinned bytes" in message, message
    else => fail "a missing archive was installed"
  }
  let notice = make_archive(ctx, "notice", [archives.file("NOTICE", bytes.from_text("notice"))])?
  let no_program = fixture_multi(ctx, "no-program", [spec("rg", "t1", "", TRIPLE, notice)])?
  match install_from(no_program, "rg", fp"{no_program.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "rg: verified archive lacks a usable declared executable", message
    else => fail "an archive without its declared program was installed"
  }
  assert child_names(fp"{no_program.directory}/cache/rg")? == []
}

test test_install_cache_hit_makes_no_request_and_caches_pair { |ctx|
  let archive = make_archive(ctx, "hit", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "cache-hit", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let first = install_from(fixture, "rg", cache, TRIPLE)?
  let before = attempts(fixture)?.len()
  let second = install_from(fixture, "rg", cache, TRIPLE)?
  assert second == first
  assert attempts(fixture)?.len() == before
  let not_dir = fp"{cache}/fd"
  not_dir.write("not a directory")
  let fd_archive = make_archive(ctx, "fd", [archives.file(f"fd-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fd_fixture = fixture_multi(ctx, "fd-lock", [spec("fd", "t1", "", TRIPLE, fd_archive)])?
  let fd_cache = fp"{fd_fixture.directory}/cache"
  let fd_key = hash.sha256(fd_archive.read_bytes()?).hex()
  fp"{fd_cache}/fd".mkdir(parents: true)?
  fp"{fd_cache}/fd/{fd_key}".write("not a directory")
  match install_from(fd_fixture, "fd", fd_cache, TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"fd: cache path {fd_cache}/fd/{fd_key} is not a directory", message
    else => fail "a file at the cache path was accepted"
  }
}

test test_verify_and_repair_manifests { |ctx|
  let archive = make_archive(ctx, "verify", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o700),
    archives.file("README", bytes.from_text("readme\n"), 0o644),
  ])?
  let fixture = fixture_multi(ctx, "verify", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let manifest = bindir / ".buildlib-manifest"
  assert manifest.read_text()?.starts_with("buildlib-manifest 1\n")
  assert "README" in manifest.read_text()?
  let fetches = attempts(fixture)?.len()
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert attempts(fixture)?.len() == fetches
  let program = fp"{bindir}/rg"
  program.write("#!/bin/sh\nexit 9\n", mode: 0o700)
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let before_repair = program.read_bytes()?
  assert ! (before_repair == bytes.from_text("#!/bin/sh\nexit 0\n"))
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert program.read_bytes()? == bytes.from_text("#!/bin/sh\nexit 0\n")
  fp"{bindir}/README".write("changed\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert fp"{bindir}/README".read_text()? == "readme\n"
  manifest.remove()?
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert manifest.exists()?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
}

test test_verify_reports_unusable_or_malformed_entries { |ctx|
  let archive = make_archive(ctx, "badverify", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "badverify", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  fp"{bindir}/.buildlib-manifest".write("not a manifest\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  fp"{bindir}/rg".chmod(0o644)
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  fp"{bindir}/rg".remove()?
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
}

test test_install_rejects_unreadable_archive { |ctx|
  let directory = test.temp_dir(ctx, name: "install-unreadable")?
  let archive = fp"{directory}/bad.tar.xz"
  archive.write(bytes.from_text("this is not a tar archive"))
  let fixture = fixture_multi(ctx, "unreadable", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  match install_from(fixture, "rg", cache, TRIPLE) {
    Err(failure) => assert failure.message == "Corrupt: stream/file format not recognized", failure.message
    Ok(_) => fail "an unreadable archive was installed"
  }
  assert child_names(fp"{cache}/rg")? == []
}

test test_install_rejects_device_members { |ctx|
  let archive = make_archive(ctx, "device", [archives.char_device("null")])?
  let fixture = fixture_multi(ctx, "device", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  match install_from(fixture, "rg", cache, TRIPLE) {
    Err(failure) => assert failure.message == "Unsafe: special files are refused by the extraction policy", failure.message
    Ok(_) => fail "a device member was installed"
  }
  assert child_names(fp"{cache}/rg")? == []
}

test test_install_rejects_links_that_leave_the_unwrapped_payload { |ctx|
  for target in ["../..", "../../cmake-4.4.5/bin/cmake", "x/./../../..", "x//../../.."] {
    let archive = make_archive(ctx, f"payload-link-{target.byte_len()}", [
      archives.directory("cmake-4.4.5/"), archives.directory("cmake-4.4.5/bin/"),
      archives.directory("cmake-4.4.5/bin/x/"),
      archives.file("cmake-4.4.5/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o700),
      archives.symlink("cmake-4.4.5/bin/up", target),
    ])?
    let fixture = fixture_multi(ctx, "payload-link", [spec("cmake", "t1", "4.4.5", TRIPLE, archive)])?
    let cache = fp"{fixture.directory}/cache"
    match install_from(fixture, "cmake", cache, TRIPLE) {
      Err(failure) => assert failure.message == "cmake: link bin/up leaves the payload", f"{target}: {failure.message}"
      Ok(_) => fail f"{target} was installed"
    }
    assert child_names(fp"{cache}/cmake")? == []
  }
}

test test_install_follows_link_chains_when_checking_containment { |ctx|
  let escape = make_archive(ctx, "chain-escape", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700), archives.directory("sub/"),
    archives.symlink("sub/root", ".."), archives.symlink("sub/out", "root/../outside"),
  ])?
  let bad = fixture_multi(ctx, "chain-escape", [spec("rg", "t1", "", TRIPLE, escape)])?
  match install_from(bad, "rg", fp"{bad.directory}/cache", TRIPLE) {
    Err(failure) => assert failure.message == "Unsafe: symbolic link target escapes the extraction root through another link", failure.message
    Ok(_) => fail "a chain leaving the payload was installed"
  }
  assert child_names(fp"{bad.directory}/cache/rg")? == []
  let inside = make_archive(ctx, "chain-inside", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700), archives.directory("lib/"),
    archives.directory("sub/"), archives.symlink("sub/root", ".."), archives.symlink("sub/lib", "root/lib"),
  ])?
  let good = fixture_multi(ctx, "chain-inside", [spec("rg", "t1", "", TRIPLE, inside)])?
  let installed = install_from(good, "rg", fp"{good.directory}/cache", TRIPLE)?
  assert fp"{installed}/sub/lib".resolve()? == fp"{installed}/lib".resolve()?, installed.display()
}

test test_install_follows_at_most_41_links_when_checking_containment { |ctx|
  var length = 41
  while length <= 42 {
    var entries: List[archives.Member] = [
      archives.directory("cmake-4.4.5/"), archives.directory("cmake-4.4.5/bin/"),
      archives.directory("cmake-4.4.5/lib/"),
      archives.file("cmake-4.4.5/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o700),
      archives.file("cmake-4.4.5/lib/real", bytes.from_text("real\n")),
    ]
    for index in range(length - 1) {
      entries += [archives.symlink(f"cmake-4.4.5/bin/l{index}", f"l{index + 1}")]
    }
    entries += [archives.symlink(f"cmake-4.4.5/bin/l{length - 1}", "../lib/real")]
    let archive = make_archive(ctx, f"link-limit-{length}", entries)?
    let fixture = fixture_multi(ctx, f"link-limit-{length}", [spec("cmake", f"t{length}", "4.4.5", TRIPLE, archive)])?
    let outcome = install_from(fixture, "cmake", fp"{fixture.directory}/cache", TRIPLE)
    if length == 41 {
      let bindir = outcome?
      assert fp"{bindir}/l0".readlink()?.display() == "l1"
      assert fp"{bindir}/l40".readlink()?.display() == "../lib/real"
    } else {
      match outcome {
        Err(failure) => assert failure.message == "cmake: link bin/l0 leaves the payload", failure.message
        Ok(_) => fail "a link chain longer than 41 links was accepted"
      }
    }
    length += 1
  }
}

test test_install_copies_hardlinked_members_apart { |ctx|
  let archive = make_archive(ctx, "hardlink", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.hardlink("alias", f"rg-{TRIPLE}"),
  ])?
  let fixture = fixture_multi(ctx, "hardlink", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert fp"{bindir}/alias".read_bytes()? == fp"{bindir}/rg".read_bytes()?
  assert fs.stat(fp"{bindir}/alias")?.ino != fs.stat(fp"{bindir}/rg")?.ino
}

test test_install_flat_archive_keeps_payload_names { |ctx|
  let archive = make_archive(ctx, "gluon-flat", [
    archives.file("gluon-build", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("meson", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("ninja", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("LICENSE-MIT", bytes.from_text("mit\n")),
  ])?
  let fixture = fixture_multi(ctx, "gluon-flat", [spec("gluon", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "gluon", fp"{fixture.directory}/cache", TRIPLE)?
  for name in ["gluon-build", "meson", "ninja", "LICENSE-MIT"] {
    assert fp"{bindir}/{name}".is_file()?, name
  }
  assert ! fp"{bindir}/gluon".exists()?
  assert ! fp"{bindir}/gluon-{TRIPLE}".exists()?
}

test test_install_selects_target_asset { |ctx|
  let darwin = make_archive(ctx, "target-darwin", [archives.file(f"rg-{TRIPLE}", bytes.from_text("darwin"), 0o700)])?
  let linux = make_archive(ctx, "target-linux", [archives.file(f"rg-{LINUX}", bytes.from_text("linux"), 0o700)])?
  let darwin_bytes = darwin.read_bytes()?
  let linux_bytes = linux.read_bytes()?
  let darwin_sha = hash.sha256(darwin_bytes).hex()
  let linux_sha = hash.sha256(linux_bytes).hex()
  let darwin_name = tool_cache.expected_asset("rg", "", TRIPLE)?
  let linux_name = tool_cache.expected_asset("rg", "", LINUX)?
  let directory = test.temp_dir(ctx, name: "install-targets")?
  fp"{directory}/darwin.bin".write(darwin_bytes)
  fp"{directory}/linux.bin".write(linux_bytes)
  let urls: Map[Str] = {
    [f"https://github.com/laputa-systems/rg/releases/download/t1/{darwin_name}"]: "darwin.bin",
    [f"https://github.com/laputa-systems/rg/releases/download/t1/{linux_name}"]: "linux.bin",
  }
  fp"{directory}/urls.json".write(json.encode(urls)?)
  let lock = fp"{directory}/tools.lock.json"
  lock.write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"" + TRIPLE + "\":{\"name\":\"" + darwin_name + "\",\"size\":" + f"{darwin_bytes.len()}" + ",\"sha256\":\"" + darwin_sha + "\"},\"" + LINUX + "\":{\"name\":\"" + linux_name + "\",\"size\":" + f"{linux_bytes.len()}" + ",\"sha256\":\"" + linux_sha + "\"}}}}}")
  let fixture = Fixture(lock:, directory:)
  let cache = fp"{directory}/cache"
  let installed_darwin = install_from(fixture, "rg", cache, TRIPLE)?
  assert installed_darwin.name() == darwin_sha
  let installed_linux = install_from(fixture, "rg", cache, LINUX)?
  assert installed_linux.name() == linux_sha
  assert installed_darwin != installed_linux
  let partial = fp"{directory}/partial.json"
  partial.write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"" + TRIPLE + "\":{\"name\":\"" + darwin_name + "\",\"size\":" + f"{darwin_bytes.len()}" + ",\"sha256\":\"" + darwin_sha + "\"}}}}}")
  let partial_fixture = Fixture(lock: partial, directory:)
  match install_from(partial_fixture, "rg", cache, LINUX) {
    Err(failure) => assert failure.message == f"rg t1: no asset for target '{LINUX}'", failure.message
    Ok(_) => fail "a missing target asset was installed"
  }
  match install_from(fixture, "rg", cache, "riscv64-linux") {
    Err(failure) => assert failure.message.starts_with("target not supported:") and "riscv64-linux" in failure.message, failure.message
    Ok(_) => fail "an unsupported target was installed"
  }
}

test test_install_partial_download_leaves_no_staging { |ctx|
  let archive = make_archive(ctx, "partial", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "partial", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  match tool_install.install(fixture.lock, "rg", cache, TRIPLE, fetch_partial) {
    Err(_) => {}
    Ok(_) => fail "a partial download was installed"
  }
  assert child_names(fp"{cache}/rg")? == []
  let all = fs.children(cache)? |> where { |entry| entry.name.starts_with(".") } |> collect()
  assert all.len() == 0
}

test test_install_repairs_partial_cache_without_program_directory { |ctx|
  let archive = make_archive(ctx, "cmake-partial", [
    archives.directory("cmake-4.4.5/"), archives.directory("cmake-4.4.5/bin/"),
    archives.file("cmake-4.4.5/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o700),
  ])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "cmake-partial", [spec("cmake", "t1", "4.4.5", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let stale = fp"{cache}/cmake/{sha}"
  stale.mkdir(parents: true)?
  fp"{stale}/junk".write("x")
  assert tool_cache.cached_directory(fixture.lock, "cmake", cache, TRIPLE) is Err(_)
  let bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  assert bindir == fp"{stale}/bin"
  assert fp"{stale}/bin/cmake".is_file()?
  assert ! fp"{stale}/junk".exists()?
  assert attempts(fixture)?.len() == 1
}

test test_install_repairs_invalid_warm_cache { |ctx|
  let archive = make_archive(ctx, "invalid-warm", [archives.file(f"rg-{TRIPLE}", bytes.from_text("program"), 0o700)])?
  let fixture = fixture_multi(ctx, "invalid-warm", [spec("rg", "t1", "", TRIPLE, archive)])?
  for damage in ["missing", "non-executable", "escaping", "read-only directory"] {
    let cache = fp"{fixture.directory}/cache-{damage.replace(" ", with: "_")}"
    let sha = hash.sha256(archive.read_bytes()?).hex()
    let root = fp"{cache}/rg/{sha}"
    let program = fp"{root}/rg"
    let outside = fp"{fixture.directory}/outside"
    if damage == "non-executable" {
      root.mkdir(parents: true)?
      program.write("program")
      program.chmod(0o644)?
    } else if damage == "escaping" {
      root.mkdir(parents: true)?
      outside.write("program")
      outside.chmod(0o755)?
      fs.symlink(outside, program)?
    } else if damage == "read-only directory" {
      fp"{root}/lib".mkdir(parents: true)?
      fp"{root}/lib/data".write("invalid")
      fp"{root}/lib".chmod(0o555)?
    } else {
      root.mkdir(parents: true)?
    }
    match tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE) {
      Err(_) => {}
      Ok(_) => fail f"{damage} was cached"
    }
    let installed = install_from(fixture, "rg", cache, TRIPLE)?
    assert installed == root
    assert ! (program.is_symlink() ?? false)
    assert fs.access(program, execute: true) ?? false
    assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == root
    let before = attempts(fixture)?.len()
    assert install_from(fixture, "rg", cache, TRIPLE)? == root
    assert attempts(fixture)?.len() == before
    assert child_names(root.parent())? == [root.name()]
    if damage == "escaping" {
      assert outside.read_text()? == "program"
    }
  }
}

test test_install_reuses_absolute_program_link_inside_entry { |ctx|
  let archive = make_archive(ctx, "absolute-link", [archives.file(f"rg-{TRIPLE}", bytes.from_text("program"), 0o700)])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "absolute-link", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let root = fp"{cache}/rg/{sha}"
  root.mkdir(parents: true)?
  let executable = fp"{root}/real-rg"
  executable.write("program", mode: 0o755)?
  let program = fp"{root}/rg"
  fs.symlink(executable.resolve()?, program)?
  let inode = fs.stat(program, follow_symlinks: false)?.ino
  assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == root
  assert install_from(fixture, "rg", cache, TRIPLE)? == root
  assert program.readlink()?.display() == executable.resolve()?.display()
  assert fs.stat(program, follow_symlinks: false)?.ino == inode
  assert attempts(fixture)?.len() == 0
}

test test_install_publishes_execute_only_bare_archive { |ctx|
  let archive = make_archive(ctx, "execute-only", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o111)])?
  let fixture = fixture_multi(ctx, "execute-only", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  assert mode_of(fp"{bindir}/rg")? == 0o755
  assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == bindir
}

test test_install_bare_symlink_payload_not_renamed { |ctx|
  let archive = make_archive(ctx, "bare-symlink", [
    archives.symlink(f"rg-{TRIPLE}", "rg"),
    archives.file("rg", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o700),
  ])?
  let fixture = fixture_multi(ctx, "bare-symlink", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert fp"{bindir}/rg".is_file()? and !(fp"{bindir}/rg".is_symlink() ?? false)
  assert fp"{bindir}/rg-{TRIPLE}".is_symlink()?
}

test test_install_rejects_verified_archive_with_untraversable_program_link { |ctx|
  for target in ["missing/../real", "real/"] {
    let archive = make_archive(ctx, "untraversable", [
      archives.file("real", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o700),
      archives.symlink("rg", target),
    ])?
    let fixture = fixture_multi(ctx, "untraversable", [spec("rg", "t1", "", TRIPLE, archive)])?
    let cache = fp"{fixture.directory}/cache"
    let expected = if target == "missing/../real" {
      "Unsafe: symbolic link target has `..` after a name that is not a directory"
    } else {
      "rg: verified archive lacks a usable declared executable"
    }
    match install_from(fixture, "rg", cache, TRIPLE) {
      Err(failure) => assert failure.message == expected, failure.message
      Ok(_) => fail f"{target} was installed"
    }
    assert child_names(fp"{cache}/rg")? == []
  }
}

test test_install_publishes_a_manifest_of_every_file_and_link { |ctx|
  let program = bytes.from_text("#!/bin/sh\n")
  let pyc = bytes.from_text("regenerated")
  let spaced = bytes.from_text("spaced")
  let archive = make_archive(ctx, "manifest-files", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", program, 0o755),
    archives.directory("cmake/share/"), archives.file("cmake/share/a b%.txt", spaced, 0o755),
    archives.file("cmake/share/é", bytes.from_text(""), 0o755),
    archives.symlink("cmake/share/link", "a b%.txt"),
    archives.directory("cmake/lib/"), archives.directory("cmake/lib/__pycache__/"),
    archives.file("cmake/lib/__pycache__/x.pyc", pyc, 0o755),
    archives.file("cmake/lib/a.b", bytes.from_text("a"), 0o755),
    archives.directory("cmake/lib/a/"), archives.file("cmake/lib/a/z", bytes.from_text("z"), 0o755),
  ])?
  let fixture = fixture_multi(ctx, "manifest-files", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  let root = bindir.parent()
  let manifest = fp"{root}/.buildlib-manifest"
  let lines = manifest.read_text()?.split("\n")
  let expected = [
    file_row("bin/cmake", program, "0755")?,
    file_row("lib/__pycache__/x.pyc", pyc, "0755")?,
    file_row("lib/a/z", bytes.from_text("z"), "0755")?,
    file_row("lib/a.b", bytes.from_text("a"), "0755")?,
    file_row("share/a%20b%25.txt", spaced, "0755")?,
    "l - - a%20b%25.txt share/link",
    file_row("share/é", bytes.from_text(""), "0755")?,
  ]
  assert lines[0] == "buildlib-manifest 1"
  assert lines[lines.len() - 1] == ""
  assert lines[lines.len() - 2] == f"end {expected.len()}", lines[lines.len() - 2]
  assert lines.len() == expected.len() + 3, f"{lines.len()}"
  let actual = lines[1..lines.len() - 2] |> sort |> collect()
  assert actual == (expected |> sort |> collect()), actual.join(separator: "\n")
  assert fs.stat(manifest, follow_symlinks: false)?.mode.bit_and(0o777) == 420
  assert check_from(fixture, ["cmake"], cache, TRIPLE, false)?
}

test test_manifest_escapes_special_names_and_reads_them_back { |ctx|
  let archive = make_archive(ctx, "manifest-special", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"), archives.directory("cmake/share/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.file("cmake/share/X!", bytes.from_text("1"), 0o755),
    archives.file("cmake/share/a\x7fb", bytes.from_text("22"), 0o755),
    archives.file("cmake/share/c\nd", bytes.from_text("333"), 0o755),
    archives.file("cmake/share/e%f", bytes.from_text("4444"), 0o755),
    archives.file("cmake/share/g h", bytes.from_text("55555"), 0o755),
    archives.symlink("cmake/share/link", "c\nd"),
  ])?
  let fixture = fixture_multi(ctx, "manifest-special", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  let root = bindir.parent()
  let manifest = fp"{root}/.buildlib-manifest"
  let lines = manifest.read_text()?.split("\n")
  let rows = lines[1..lines.len() - 2] |> sort |> collect()
  let expected = [
    file_row("bin/cmake", bytes.from_text("#!/bin/sh\n"))?,
    file_row("share/X!", bytes.from_text("1"))?,
    file_row("share/a%7Fb", bytes.from_text("22"))?,
    file_row("share/c%0Ad", bytes.from_text("333"))?,
    file_row("share/e%25f", bytes.from_text("4444"))?,
    file_row("share/g%20h", bytes.from_text("55555"))?,
    "l - - c%0Ad share/link",
  ] |> sort |> collect()
  assert rows == expected, rows.join(separator: "\n")
  assert check_from(fixture, ["cmake"], cache, TRIPLE, false)?
  fp"{root}/share/c\nd".write(bytes.from_text("334"))
  let verified = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert verified.code == 1
  assert "sha256 mismatch" in verified.stdout, verified.stdout
}

test test_verify_reports_each_kind_of_damage_and_repair_fixes_it { |ctx|
  let archive = make_archive(ctx, "verify-damage", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o755),
  ])?
  let fixture = fixture_multi(ctx, "verify-damage", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  let program = fp"{bindir}/cmake"
  let original = program.read_bytes()?
  for item in [
    {damage: "truncate", problem: "size 0"},
    {damage: "chmod", problem: "mode 0700"},
    {damage: "same-size", problem: "sha256 mismatch"},
    {damage: "delete", problem: "locked executable"},
    {damage: "symlink", problem: "locked executable"},
    {damage: "directory", problem: "locked executable"},
  ] {
    if item.damage == "truncate" {
      program.write(bytes.from_text(""))
    } else if item.damage == "chmod" {
      program.chmod(0o700)?
    } else if item.damage == "same-size" {
      program.write(bytes.from_text("#!/bin/sh\nexit 9\n"))
    } else if item.damage == "symlink" {
      program.remove()?
      fs.symlink(fp"{fixture.directory}/elsewhere", program)?
    } else if item.damage == "directory" {
      program.remove()?
      program.mkdir()?
    } else {
      program.remove()?
    }
    let damaged = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
    assert damaged.code == 1, item.damage
    assert item.problem in damaged.stdout, f"{item.damage}: {damaged.stdout}"
    let repaired = check_action(ctx, fixture, "repair", ["cmake"], cache, TRIPLE)?
    assert repaired.code == 0, repaired.stderr
    assert repaired.stdout == f"cmake repaired {bindir.parent()}\n", repaired.stdout
    assert program.read_bytes()? == original
    assert mode_of(program)? == 0o755
    let healthy = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
    assert healthy.code == 0 and healthy.stdout == f"cmake verified {bindir.parent()}\n", healthy.stdout
  }
}

test test_verify_checks_files_the_manifest_records_beyond_the_programs { |ctx|
  let archive = make_archive(ctx, "verify-extra", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.directory("cmake/share/"), archives.file("cmake/share/data", bytes.from_text("data"), 0o755),
    archives.directory("cmake/share/inner/"), archives.file("cmake/share/inner/leaf", bytes.from_text("leaf"), 0o755),
    archives.symlink("cmake/share/link", "data"),
  ])?
  let fixture = fixture_multi(ctx, "verify-extra", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  let root = bindir.parent()
  fp"{root}/share/extra".write("not recorded")
  fp"{root}/share/__pycache__".mkdir()?
  assert check_from(fixture, ["cmake"], cache, TRIPLE, false)?
  let link = fp"{root}/share/link"
  link.remove()?
  fs.symlink(p"other", link)?
  let changed = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert "share/link: link target changed" in changed.stdout, changed.stdout
  link.remove()?
  link.write("data")
  let not_link = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert "share/link: not a symlink" in not_link.stdout, not_link.stdout
  link.remove()?
  let missing = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert "share/link: missing" in missing.stdout, missing.stdout
  fs.symlink(p"data", link)?
  assert check_from(fixture, ["cmake"], cache, TRIPLE, false)?
  fp"{root}/share/data".write(bytes.from_text("DATA"))
  fp"{root}/share/inner/leaf".remove()?
  let multiple = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert "(and 1 more)" in multiple.stdout, multiple.stdout
  assert "sha256 mismatch" in multiple.stdout, multiple.stdout
  fp"{root}/share/data".write(bytes.from_text("data"))
  fp"{root}/share/inner/leaf".write(bytes.from_text("leaf"), mode: 0o755)?
  assert check_from(fixture, ["cmake"], cache, TRIPLE, false)?
  let moved = fp"{root}/share/moved"
  fp"{root}/share/inner".rename(to: moved)?
  fs.symlink(moved, fp"{root}/share/inner")?
  let through_link = check_action(ctx, fixture, "verify", ["cmake"], cache, TRIPLE)?
  assert "share/inner/leaf: missing" in through_link.stdout, through_link.stdout
}

test test_entry_without_a_manifest_is_unverifiable_until_repaired { |ctx|
  let archive = make_archive(ctx, "no-manifest", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "no-manifest", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let manifest = fp"{bindir}/.buildlib-manifest"
  manifest.remove()?
  let fetches = attempts(fixture)?.len()
  let verified = check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?
  assert verified.code == 1
  assert verified.stdout == f"rg unverifiable {bindir}: no .buildlib-manifest\n", verified.stdout
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert install_from(fixture, "rg", cache, TRIPLE)? == bindir
  assert ! manifest.exists()?
  assert attempts(fixture)?.len() == fetches
  let repaired = check_action(ctx, fixture, "repair", ["rg"], cache, TRIPLE)?
  assert repaired.code == 0 and repaired.stdout == f"rg repaired {bindir}\n", repaired.stdout
  assert attempts(fixture)?.len() == fetches + 1
  assert manifest.exists()?
  let healthy = check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?
  assert healthy.code == 0 and healthy.stdout == f"rg verified {bindir}\n", healthy.stdout
}

test test_verify_fails_an_unusable_or_missing_entry_and_a_malformed_manifest { |ctx|
  let archive = make_archive(ctx, "malformed-manifest", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "malformed-manifest", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let manifest = fp"{bindir}/.buildlib-manifest"
  let good = manifest.read_text()?
  let zeros = "0".repeat(64)?
  let row = f"f 0755 1 {zeros}"
  var cases: List[Str] = ["", "buildlib-manifest 2\n", good.trim(), good + "\n",
    "buildlib-manifest 1\nend 0\n", f"buildlib-manifest 2\n{row} rg\nend 1\n",
    f"buildlib-manifest 1\n{row} rg\nend 2\n", f"buildlib-manifest 1\n{row} rg\n{row} rg\nend 2\n",
    "buildlib-manifest 1\nf 0755 1 x rg\nend 1\n"]
  for name in ["../x", "a//b", "a%2Fb", "a\tb", "a%00b", "./rg", "a/./b", ".buildlib-manifest"] {
    cases += [f"buildlib-manifest 1\n{row} {name}\nend 1\n"]
  }
  for text in cases {
    manifest.write(text)
    let verified = check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?
    assert verified.code == 1, text
    assert verified.stdout == f"rg failed {bindir}: .buildlib-manifest: not a buildlib manifest\n", text
  }
  manifest.write(bytes.from_ints([255])?)
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.code == 1
  manifest.remove()?
  fs.symlink(p"rg", manifest)?
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.code == 1
  manifest.remove()?
  fs.symlink(p"nowhere", manifest)?
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.stdout == f"rg failed {bindir}: .buildlib-manifest: not a buildlib manifest\n"
  manifest.remove()?
  fs.mkfifo(manifest, 0o600)?
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.code == 1
  manifest.remove()?
  manifest.write(good)
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.code == 0
  let empty_cache = fp"{fixture.directory}/empty-cache"
  let absent = check_action(ctx, fixture, "verify", ["rg"], empty_cache, TRIPLE)?
  let entry = fp"{empty_cache}/rg/{hash.sha256(archive.read_bytes()?).hex()}"
  assert absent.code == 1
  assert absent.stdout == f"rg failed {entry}: rg: locked tool is not installed at {entry}\n", absent.stdout
  assert ! empty_cache.exists()?
  let unknown = check_action(ctx, fixture, "verify", ["gluon"], cache, TRIPLE)?
  assert unknown.code == 1 and unknown.stdout == ""
  assert unknown.stderr == f"buildlib: {fixture.lock}: no entry for tool 'gluon'\n", unknown.stderr
}

test test_repair_refuses_to_replace_a_symlink_at_the_entry { |ctx|
  let archive = make_archive(ctx, "repair-symlink", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "repair-symlink", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let kept = fp"{bindir.parent()}/kept"
  bindir.rename(to: kept)?
  fs.symlink(kept, bindir)?
  let repaired = check_action(ctx, fixture, "repair", ["rg"], cache, TRIPLE)?
  assert repaired.code == 1
  assert "is not a directory" in repaired.stderr, repaired.stderr
  assert bindir.is_symlink()?
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.code == 1
}

test test_repair_covers_the_kache_pair { |ctx|
  let frontend = make_archive(ctx, "repair-kache", [archives.file(f"kache-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache\n"), 0o700)])?
  let engine = make_archive(ctx, "repair-engine", [archives.file(f"kache-engine-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache-engine\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "repair-kache", [
    spec("kache", "t1", "", TRIPLE, frontend), spec("kache-engine", "t1", "", TRIPLE, engine)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "kache", cache, TRIPLE)?
  assert check_action(ctx, fixture, "verify", ["kache"], cache, TRIPLE)?.stdout == f"kache verified {bindir}\n"
  fp"{bindir}/kache-engine".write(bytes.from_text("#!/bin/sh\necho kache-enginX\n"))
  let damaged = check_action(ctx, fixture, "verify", ["kache"], cache, TRIPLE)?
  assert damaged.code == 1 and "kache-engine: sha256 mismatch" in damaged.stdout, damaged.stdout
  let repaired = check_action(ctx, fixture, "repair", ["kache"], cache, TRIPLE)?
  assert repaired.code == 0 and repaired.stdout == f"kache repaired {bindir}\n", repaired.stdout
  assert fp"{bindir}/kache-engine".read_text()? == "#!/bin/sh\necho kache-engine\n"
}

test test_cli_verify_and_repair_report_each_tool_and_exit_by_the_worst { |ctx|
  let archive = make_archive(ctx, "cli-worst", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "cli-worst", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  assert check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?.stdout == f"rg verified {bindir}\n"
  fp"{bindir}/rg".write(bytes.from_text("#!/bin/sh\necho ho\n"))
  let failed = check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?
  assert failed.code == 1 and failed.stdout == f"rg failed {bindir}: rg: sha256 mismatch\n", failed.stdout
  assert failed.stderr == ""
  let repaired = check_action(ctx, fixture, "repair", ["rg"], cache, TRIPLE)?
  assert repaired.code == 0 and repaired.stdout == f"rg repaired {bindir}\n", repaired.stdout
  let again = check_action(ctx, fixture, "repair", ["rg"], cache, TRIPLE)?
  assert again.code == 0 and again.stdout == f"rg verified {bindir}\n", again.stdout
  fp"{bindir}/.buildlib-manifest".remove()?
  let unverifiable = check_action(ctx, fixture, "verify", ["rg"], cache, TRIPLE)?
  assert unverifiable.code == 1 and unverifiable.stdout == f"rg unverifiable {bindir}: no .buildlib-manifest\n", unverifiable.stdout
  let unknown = check_action(ctx, fixture, "verify", ["gluon"], cache, TRIPLE)?
  assert unknown.code == 1 and unknown.stdout == "" and unknown.stderr == f"buildlib: {fixture.lock}: no entry for tool 'gluon'\n", unknown.stderr
}

test test_cli_verify_and_repair_check_every_tool_for_the_requested_target_and_cache { |ctx|
  let rg_archive = make_archive(ctx, "cli-rg", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let cmake_archive = make_archive(ctx, "cli-cmake", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\necho cmake\n"), 0o755),
  ])?
  let fixture = fixture_multi(ctx, "cli-multi", [
    spec("rg", "t1", "", TRIPLE, rg_archive), spec("cmake", "t1", "3.0", TRIPLE, cmake_archive)])?
  let cache = fp"{fixture.directory}/cache"
  let rg = install_from(fixture, "rg", cache, TRIPLE)?
  let cmake_bindir = install_from(fixture, "cmake", cache, TRIPLE)?
  let cmake = cmake_bindir.parent()
  let both = check_action(ctx, fixture, "verify", ["rg", "cmake"], cache, TRIPLE)?
  assert both.code == 0 and both.stdout == f"rg verified {rg}\ncmake verified {cmake}\n", both.stdout
  fp"{rg}/rg".write(bytes.from_text("#!/bin/sh\necho ho\n"))
  for order in [["rg", "cmake"], ["cmake", "rg"]] {
    let verified = check_action(ctx, fixture, "verify", order, cache, TRIPLE)?
    assert verified.code == 1
    let lines: Map[Str] = {rg: f"rg failed {rg}: rg: sha256 mismatch\n", cmake: f"cmake verified {cmake}\n"}
    assert verified.stdout == lines.get(order[0])? + lines.get(order[1])?, verified.stdout
    assert verified.stderr == ""
  }
  fp"{cmake_bindir}/cmake".write(bytes.from_text("#!/bin/sh\necho ho\n"))
  let repaired = check_action(ctx, fixture, "repair", ["rg", "cmake"], cache, TRIPLE)?
  assert repaired.code == 0 and repaired.stdout == f"rg repaired {rg}\ncmake repaired {cmake}\n", repaired.stdout
  assert fp"{rg}/rg".read_text()? == "#!/bin/sh\necho hi\n"
  assert fp"{cmake_bindir}/cmake".read_text()? == "#!/bin/sh\necho cmake\n"
  let again = check_action(ctx, fixture, "repair", ["rg", "cmake"], cache, TRIPLE)?
  assert again.code == 0 and again.stdout == f"rg verified {rg}\ncmake verified {cmake}\n", again.stdout
}

test test_install_reaps_stages_checks_owner_kind_mode_and_liveness { |ctx|
  let archive = make_archive(ctx, "reap", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "reap", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let selected = install_from(fixture, "rg", cache, TRIPLE)?
  let parent = selected.parent()
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  let foreign = hash.sha256(bytes.from_text("another host")).hex()
  let a = "a".repeat(32)?
  let b = "b".repeat(32)?
  let c = "c".repeat(32)?
  let d = "d".repeat(32)?
  let e = "e".repeat(32)?
  let f = "f".repeat(32)?
  let one = "1".repeat(32)?
  let gone = fp"{parent}/.buildlib-stage-{host}-2147483647-{a}"
  let gone_readonly = fp"{parent}/.buildlib-stage-{host}-2147483646-{a}"
  let live = fp"{parent}/.buildlib-stage-{host}-{process.current_pid()?}-{b}"
  let remote = fp"{parent}/.buildlib-stage-{foreign}-2147483647-{c}"
  let public = fp"{parent}/.buildlib-stage-{host}-2147483647-{d}"
  let linked = fp"{parent}/.buildlib-stage-{host}-2147483647-{e}"
  let zero = fp"{parent}/.buildlib-stage-{host}-0-{f}"
  let huge = fp"{parent}/.buildlib-stage-{host}-2147483648-{one}"
  let unrelated = fp"{parent}/preserve"
  for path in [gone, gone_readonly, live, remote, public, zero, huge, unrelated] {
    path.mkdir()?
    path.chmod(0o700)?
  }
  let readonly = fp"{gone_readonly}/ro"
  readonly.mkdir()?
  fp"{readonly}/file".write("x")
  readonly.chmod(0o550)?
  public.chmod(0o755)?
  fs.symlink(unrelated, linked)?
  let fetches = attempts(fixture)?.len()
  assert install_from(fixture, "rg", cache, TRIPLE)? == selected
  assert ! gone.exists()?, "a dead owner stage was left behind"
  assert ! gone_readonly.exists()?, "a read-only stale stage was left behind"
  for path in [live, remote, public, linked, zero, huge, unrelated] {
    assert path.exists()? or path.is_symlink()?, path.display()
  }
  assert attempts(fixture)?.len() == fetches
}

test test_install_reclaims_staging_left_by_a_killed_install { |ctx|
  let archive = make_archive(ctx, "killed-stage", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "killed-stage", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let selected = install_from(fixture, "rg", cache, TRIPLE)?
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  let nine = "9".repeat(32)?
  let stranded = fp"{selected.parent()}/.buildlib-stage-{host}-2147483647-{nine}"
  stranded.mkdir()?
  stranded.chmod(0o700)?
  fp"{stranded}/partial".write("in progress")
  assert install_from(fixture, "rg", cache, TRIPLE)? == selected
  assert ! stranded.exists()?
  assert child_names(selected.parent())? == [selected.name()]
}

test test_concurrent_installs_share_one_fetch_and_stage { |ctx|
  let archive = make_archive(ctx, "concurrent-install", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "concurrent-install", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let script = fp"{fixture.directory}/concurrent.xsh"
  script.write(CONCURRENT_INSTALL)
  let parent = fp"{cache}/rg"
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let first = spawn_concurrent(ctx, fixture, script, cache, "0", fixture.directory)?
  let started = fp"{fixture.directory}/fetch-0"
  var waited = 0
  while !started.exists()? {
    waited += 1
    assert waited < 2000, "the first install did not reach its fetch"
    time.sleep(5ms)?
  }
  let second = spawn_concurrent(ctx, fixture, script, cache, "1", fixture.directory)?
  let early = process.wait_timeout([second], time.millis(500))?
  if let finished = early {
    return test.fail(f"the second install finished before the first published: {finished.status.shell_code()?}")
  }
  let stage_names = child_names(parent)? |> where { |name| name.starts_with(".buildlib-stage-") } |> collect()
  assert stage_names.len() == 1, stage_names.join(separator: " ")
  let fetches = child_names(fixture.directory)? |> where { |name| name.starts_with("fetch-") } |> collect()
  assert fetches == ["fetch-0"], fetches.join(separator: " ")
  fp"{fixture.directory}/release".write("release")
  let first_status = wait first?
  let second_status = wait second?
  assert first_status.shell_code()? == 0, fp"{fixture.directory}/err-0".read_text()?
  assert second_status.shell_code()? == 0, fp"{fixture.directory}/err-1".read_text()?
  let expected = f"{parent}/{sha}\n"
  let first_out = fp"{fixture.directory}/out-0".read_text()?
  let second_out = fp"{fixture.directory}/out-1".read_text()?
  assert first_out == expected and second_out == expected, f"{first_out} | {second_out}"
  assert (child_names(fixture.directory)? |> where { |name| name.starts_with("fetch-") } |> collect()) == ["fetch-0"]
  assert child_names(parent)? == [sha]
}

test test_interrupted_publication_leaves_a_complete_or_absent_entry { |ctx|
  let archive = make_archive(ctx, "publication-kill", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "publication-kill", [spec("rg", "t1", "", TRIPLE, archive)])?
  let key = hash.sha256(archive.read_bytes()?).hex()
  let reference_cache = fp"{fixture.directory}/reference"
  let reference_bin = install_from(fixture, "rg", reference_cache, TRIPLE)?
  let reference_snapshot = tree_snapshot(reference_bin)?
  let source = fp"{ctx.core_dir}/tool_install.xsh".read_text()?
  let quarantine = r"""      owned.rename(from: key, to: fp"{name}/invalid".require(RelPath)?)?"""
  let publish = r"""  owned.rename(from: fp"{name}/payload".require(RelPath)?, to: key)?"""
  assert source.split(quarantine).len() == 2, "the quarantine rename was not unique"
  assert source.split(publish).len() == 2, "the publish rename was not unique"
  for boundary in ["before-quarantine", "after-quarantine", "before-publish", "after-publish"] {
    let parts = boundary.split("-", maxsplit: 1)
    let timing = parts[0]
    let step = parts[1]
    let selected = if step == "quarantine" { quarantine } else { publish }
    let indent = if step == "quarantine" { "      " } else { "  " }
    let kill = indent + "process.kill(process.current_pid()?, signal: \"KILL\")?"
    let mutated = if timing == "before" {
      source.replace(selected, with: kill + "\n" + selected)
    } else {
      source.replace(selected, with: selected + "\n" + kill)
    }
    let cache = fp"{fixture.directory}/cache-{boundary}"
    let entry = fp"{cache}/rg/{key}"
    fp"{entry}/lib".mkdir(parents: true)?
    fp"{entry}/lib/data".write("old entry")
    let old_snapshot = tree_snapshot(entry)?
    let run_dir = fp"{fixture.directory}/run-{boundary}"
    run_dir.mkdir(parents: true)?
    let script = fixture_install_script(ctx, run_dir)?
    fp"{script.parent()}/tool_install.xsh".write(mutated)
    let arguments = ["tools", "install", "rg", "--lock", fixture.lock.display(), "--cache", cache.display(),
                     "--target", TRIPLE]
    let killed = run_cli_fixture(ctx, fixture, arguments, run_dir)?
    assert killed.code == 137, f"{boundary}: {killed.code} {killed.stderr}"
    let stages = child_names(fp"{cache}/rg")? |> where { |name| name.starts_with(".buildlib-stage-") } |> collect()
    assert stages.len() == 1, f"{boundary}: {stages.join(separator: " ")}"
    if boundary == "before-quarantine" {
      assert tree_snapshot(entry)? == old_snapshot, boundary
    } else if boundary == "after-quarantine" or boundary == "before-publish" {
      assert ! entry.exists()?, boundary
    } else {
      assert tree_snapshot(entry)? == reference_snapshot, boundary
    }
    let selected_dir = install_from(fixture, "rg", cache, TRIPLE)?
    assert selected_dir == entry, boundary
    assert child_names(fp"{cache}/rg")? == [key], boundary
    assert tree_snapshot(entry)? == reference_snapshot, boundary
  }
}

test test_failed_stage_cleanup_reports_path_and_preserves_warm_hit { |ctx|
  if (unix.id()?).euid == 0 {
    test.skip("root ignores file permission bits, so cleanup cannot fail this way")?
  }
  let archive = make_archive(ctx, "stage-warning", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "stage-warning", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let selected = install_from(fixture, "rg", cache, TRIPLE)?
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  let seven = "7".repeat(32)?
  let stranded = fp"{selected.parent()}/.buildlib-stage-{host}-2147483647-{seven}"
  stranded.mkdir()?
  stranded.chmod(0o700)?
  let locked = fp"{stranded}/locked"
  locked.mkdir()?
  locked.chmod(0o000)?
  let ran = run_cli(ctx,
    ["tools", "install", "rg", "--lock", fixture.lock.display(), "--cache", cache.display(), "--target", TRIPLE],
    fixture.directory, {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: fixture.directory.display()})?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == f"{selected}\n", ran.stdout
  assert ran.stderr.starts_with(f"buildlib: could not clean cache staging at {stranded}: "), ran.stderr
  assert stranded.exists()?
  assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == selected
}

test test_install_refuses_a_symlinked_cache_parent { |ctx|
  let archive = make_archive(ctx, "replaced-parent", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "replaced-parent", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  cache.mkdir(parents: true)?
  let outside = fp"{fixture.directory}/outside"
  outside.mkdir()?
  fs.symlink(outside, fp"{cache}/rg")?
  match install_from(fixture, "rg", cache, TRIPLE) {
    Err(failure) => assert "cache directory" in failure.message, failure.message
    Ok(_) => fail "a symlinked cache parent was followed"
  }
  assert child_names(outside)? == []
}

test test_install_cleanup_does_not_follow_a_replaced_cache_parent { |ctx|
  let archive = make_archive(ctx, "swapped-parent", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o755),
  ])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "swapped-parent", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let parent = fp"{cache}/cmake"
  let final = fp"{parent}/{sha}"
  let moved = fp"{cache}/moved"
  let outside = fp"{cache}/outside"
  let outcome = env ({INSTALL_FIXTURE: fixture.directory.display(), APPEAR_FINAL: final.display(),
                      APPEAR_MODE: "swap"}) {
    tool_install.install(fixture.lock, "cmake", cache, TRIPLE, fetch_appearing)
  }?
  match outcome {
    Err(failure) => assert failure.message == f"cache directory {parent} changed during install", failure.message
    Ok(_) => fail "a swapped cache parent was followed"
  }
  assert fp"{outside}/sentinel".read_text()? == "outside"
  let children = child_names(outside)?
  let stages = [name for name in children if name.starts_with(".buildlib-stage-")]
  assert children.len() == 2 and stages.len() == 1, children.join(separator: " ")
  assert fp"{outside}/{stages[0]}/sentinel".read_text()? == "untouched"
  assert moved.exists()? and child_names(moved)? == []
  assert parent.is_symlink()?
  assert attempts(fixture)?.len() == 1
}

test test_install_cache_appears_during_install { |ctx|
  let archive = make_archive(ctx, "appear-stale", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o755),
  ])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "appear-stale", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let final = fp"{cache}/cmake/{sha}"
  let installed = env ({INSTALL_FIXTURE: fixture.directory.display(), APPEAR_FINAL: final.display(),
                        APPEAR_MODE: "stale"}) {
    tool_install.install(fixture.lock, "cmake", cache, TRIPLE, fetch_appearing)
  }?
  let bindir = installed?
  assert bindir == fp"{final}/bin"
  assert fp"{bindir}/cmake".read_text()? == "stale"
}

test test_install_cache_appears_invalid_during_install { |ctx|
  let archive = make_archive(ctx, "appear-invalid", [
    archives.directory("cmake/"), archives.directory("cmake/bin/"),
    archives.file("cmake/bin/cmake", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o755),
  ])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "appear-invalid", [spec("cmake", "t1", "3.0", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let final = fp"{cache}/cmake/{sha}"
  let installed = env ({INSTALL_FIXTURE: fixture.directory.display(), APPEAR_FINAL: final.display(),
                        APPEAR_MODE: "invalid"}) {
    tool_install.install(fixture.lock, "cmake", cache, TRIPLE, fetch_appearing)
  }?
  let bindir = installed?
  assert bindir == fp"{final}/bin"
  assert tool_cache.cached_directory(fixture.lock, "cmake", cache, TRIPLE)? == bindir
  assert fp"{bindir}/cmake".read_text()? == "#!/bin/sh\nexit 0\n"
  assert child_names(final.parent())? == [final.name()]
  assert attempts(fixture)?.len() == 1
}

test test_install_zig_keeps_its_library_beside_the_executable { |ctx|
  let version = "0.17.1"
  let name = tool_cache.expected_asset("zig", version, TRIPLE)?
  assert name == f"zig-{version}-{TRIPLE}.tar.xz"
  let top = f"zig-{version}-{TRIPLE}"
  let archive = make_archive(ctx, "zig", [
    archives.directory(f"{top}/"), archives.directory(f"{top}/bin/"),
    archives.file(f"{top}/bin/zig", bytes.from_text("#!/bin/sh\necho 0.17.1\n"), 0o755),
    archives.directory(f"{top}/lib/"), archives.directory(f"{top}/lib/std/"),
    archives.file(f"{top}/lib/std/std.zig", bytes.from_text("pub const x = 1;\n")),
    archives.directory(f"{top}/share/"), archives.directory(f"{top}/share/zig-build/"),
    archives.file(f"{top}/share/zig-build/identity.json", bytes.from_text("{}\n")),
  ])?
  let fixture = fixture_multi(ctx, "zig", [spec("zig", "t1", version, TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "zig", cache, TRIPLE)?
  assert fp"{bindir}/zig".is_file()?
  assert fp"{bindir.parent()}/lib/std/std.zig".read_text()? == "pub const x = 1;\n"
  assert fp"{bindir.parent()}/share/zig-build/identity.json".is_file()?
}

test test_forge_locks_its_archives_and_installs_the_backend_beside_the_executable { |ctx|
  let version = "0.2.0.nightly20261109"
  for triple in [TRIPLE, LINUX] {
    let name = tool_cache.expected_asset("forge", version, triple)?
    assert name == f"forge-{version}-{triple}.tar.xz"
    let backend = if triple.ends_with("-apple-darwin") { "librustc_codegen_forge.dylib" } else { "librustc_codegen_forge.so" }
    let top = f"forge-{version}-{triple}"
    let archive = make_archive(ctx, f"forge-{triple}", [
      archives.directory(f"{top}/"), archives.directory(f"{top}/bin/"), archives.directory(f"{top}/lib/"),
      archives.file(f"{top}/bin/forge", bytes.from_text("#!/bin/sh\necho forge\n"), 0o755),
      archives.file(f"{top}/lib/{backend}", bytes.from_text(f"backend {triple}\n")),
      archives.file(f"{top}/LICENSE-APACHE", bytes.from_text("apache\n")),
      archives.file(f"{top}/LICENSE-MIT", bytes.from_text("mit\n")),
      archives.file(f"{top}/README.md", bytes.from_text("forge\n")),
    ])?
    let fixture = fixture_multi(ctx, f"forge-{triple}", [spec("forge", "t1", version, triple, archive)])?
    let cache = fp"{fixture.directory}/cache"
    let bindir = install_from(fixture, "forge", cache, triple)?
    assert fp"{bindir}/forge".is_file()?
    assert fp"{bindir.parent()}/lib/{backend}".read_text()? == f"backend {triple}\n"
    assert fp"{bindir.parent()}/LICENSE-MIT".is_file()?
    assert tool_cache.cached_directory(fixture.lock, "forge", cache, triple)? == bindir
  }
}

test test_install_bun_keeps_its_license_beside_the_executable { |ctx|
  let version = "1.4.6-dev.eb788fcf"
  let name = tool_cache.expected_asset("bun", version, TRIPLE)?
  assert name == f"bun-{version}-{TRIPLE}.tar.xz"
  let archive = make_archive(ctx, "bun", [
    archives.directory("bun/"), archives.directory("bun/bin/"),
    archives.file("bun/bin/bun", bytes.from_text("#!/bin/sh\necho bun\n"), 0o755),
    archives.file("bun/LICENSE.md", bytes.from_text("license\n")),
  ])?
  let fixture = fixture_multi(ctx, "bun", [spec("bun", "t1", version, TRIPLE, archive)])?
  let bindir = install_from(fixture, "bun", fp"{fixture.directory}/cache", TRIPLE)?
  assert fp"{bindir}/bun".is_file()?
  assert fp"{bindir.parent()}/LICENSE.md".read_text()? == "license\n"
}

test test_install_gh_locks_installs_and_records_the_floor_targets { |ctx|
  let directory = test.temp_dir(ctx, name: "install-gh")?
  var assets = ""
  var urls: Map[Str] = {}
  let triples = [TRIPLE, LINUX, LINUX_ARM]
  for triple in triples {
    let archive = make_archive(ctx, f"gh-{triple}", [archives.file(f"gh-{triple}", bytes.from_text(f"#!/bin/sh\necho {triple}\n"), 0o700)])?
    let data = archive.read_bytes()?
    let sha = hash.sha256(data).hex()
    let name = tool_cache.expected_asset("gh", "", triple)?
    assert name == f"gh-{triple}.tar.xz"
    fp"{directory}/{triple}.bin".write(data)
    urls = urls.set(f"https://github.com/joshuarli/gh/releases/download/release-gh/{name}", f"{triple}.bin")
    if assets != "" { assets += "," }
    assets += f"\"{triple}\":{{\"name\":\"{name}\",\"size\":{data.len()},\"sha256\":\"{sha}\"}}"
  }
  fp"{directory}/urls.json".write(json.encode(urls)?)
  let lock = fp"{directory}/tools.lock.json"
  lock.write("{\"schema\":1,\"tools\":{\"gh\":{\"repository\":\"joshuarli/gh\",\"product\":\"gh\",\"tag\":\"release-gh\",\"version\":\"\",\"assets\":{" + assets + "}}}}")
  let fixture = Fixture(lock:, directory:)
  for triple in triples {
    let cache = fp"{directory}/cache-{triple}"
    let bindir = install_from(fixture, "gh", cache, triple)?
    assert child_names(bindir)? == [".buildlib-manifest", "gh"]
    assert mode_of(fp"{bindir}/gh")? == 0o755
    let receipt = fp"{directory}/{triple}.json"
    let ran = run_cli(ctx,
      ["tools", "receipt", "gh", "--lock", lock.display(), "--cache", cache.display(), "--target", triple, "--receipt", receipt.display()],
      directory, {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: directory.display(), PATH: bindir.display()})?
    assert ran.code == 0, ran.stderr
    assert ran.stdout == f"gh gh {bindir}/gh\n", ran.stdout
    let document = json.decode(receipt.read_text()?)?.require(Map[Any])?
    let record = document.get("tools")?.require(Map[Any])?.get("gh")?.require(Map[Any])?
    assert record.get("tag")? == "release-gh" and record.get("version")? == ""
    assert record.get("programs")?.require(Map[Any])?.get("gh")? == f"{bindir}/gh"
  }
}

test test_cli_lock_install_cache_key { |ctx|
  let fixture = rg_release_fixture(ctx, "cli-lock-flow")?
  let directory = fixture.directory
  let lock = fp"{directory}/tools.lock.json"
  let locked = run_cli_fixture(ctx, fixture, ["tools", "lock", "rg", "--tag", "t9", "--lock", lock.display()],
    fp"{directory}/cli-lock")?
  assert locked.code == 0, locked.stderr
  assert locked.stdout == f"locked rg t9 -> {lock}\n", locked.stdout
  assert locked.stderr == ""
  let entries = tool_cache.validated_entries(lock)?
  assert entries.get("rg")?.require(Map[Any])?.get("tag")? == "t9"
  let native = tool_cache.native_target()? ?? TRIPLE
  let foreign = if native == TRIPLE { LINUX } else { TRIPLE }
  let cache = fp"{directory}/cache"
  let installed = run_cli_fixture(ctx, fixture,
    ["tools", "install", "rg", "--lock", lock.display(), "--cache", cache.display(), "--target", foreign],
    fp"{directory}/cli-install")?
  assert installed.code == 0, installed.stderr
  let bindir = Path(installed.stdout.trim())
  assert bindir.parent().display() == f"{cache}/rg"
  assert fp"{bindir}/rg".is_file()?
  let pinned = tool_cache.installation_asset(lock, "rg", foreign)?
  assert bindir.name() == pinned.sha256
  assert installed.stdout == f"{bindir}\n", installed.stdout
  let keyed = run_cli_fixture(ctx, fixture,
    ["tools", "cache-key", "rg", "--lock", lock.display(), "--target", foreign], fp"{directory}/cli-key")?
  assert keyed.code == 0, keyed.stderr
  assert keyed.stdout == tool_cache.cache_key(lock, ["rg"], foreign)? + "\n", keyed.stdout
  assert keyed.stderr == ""
}

test test_cli_lock_uses_default_lock_path { |ctx|
  let fixture = rg_release_fixture(ctx, "cli-lock-default")?
  let ran = run_cli_fixture(ctx, fixture, ["tools", "lock", "rg", "--tag", "t9"], fixture.directory)?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == "locked rg t9 -> tools.lock.json\n", ran.stdout
  assert ran.stderr == ""
  assert fp"{fixture.directory}/tools.lock.json".exists()?
}

test test_cli_install_default_cache_home { |ctx|
  let fixture = rg_release_fixture(ctx, "cli-cache-home")?
  let lock = fp"{fixture.directory}/tools.lock.json"
  let _ = run_cli_fixture(ctx, fixture, ["tools", "lock", "rg", "--tag", "t9", "--lock", lock.display()],
    fp"{fixture.directory}/cli-lock")?
  let native = tool_cache.native_target()? ?? TRIPLE
  let home = fp"{fixture.directory}/home"
  let installed = run_cli_fixture(ctx, fixture,
    ["tools", "install", "rg", "--lock", lock.display(), "--target", native],
    fp"{fixture.directory}/cli-home", {HOME: home.display(), XDG_CACHE_HOME: ""})?
  assert installed.code == 0, installed.stderr
  let pinned = tool_cache.installation_asset(lock, "rg", native)?
  let expected = fp"{home}/.cache/laputa-tools/rg/{pinned.sha256}"
  assert installed.stdout == f"{expected}\n", installed.stdout
  assert fp"{expected}/rg".is_file()?
}

test test_cli_install_native_target_default { |ctx|
  let native = tool_cache.native_target()?
  if native == null { test.skip("this host has no tool target")? }
  let fixture = rg_release_fixture(ctx, "cli-native-target")?
  let lock = fp"{fixture.directory}/tools.lock.json"
  let _ = run_cli_fixture(ctx, fixture, ["tools", "lock", "rg", "--tag", "t9", "--lock", lock.display()],
    fp"{fixture.directory}/cli-lock")?
  let cache = fp"{fixture.directory}/cache"
  let installed = run_cli_fixture(ctx, fixture,
    ["tools", "install", "rg", "--lock", lock.display(), "--cache", cache.display()],
    fp"{fixture.directory}/cli-native")?
  assert installed.code == 0, installed.stderr
  let pinned = tool_cache.installation_asset(lock, "rg", native ?? "")?
  let expected = fp"{cache}/rg/{pinned.sha256}"
  assert installed.stdout == f"{expected}\n", installed.stdout
  assert fp"{expected}/rg".is_file()?
}

test test_install_kache_pairs_locked_binaries_linux_static { |ctx|
  let frontend = make_archive(ctx, "kache-linux", [archives.file(f"kache-{LINUX}-static", bytes.from_text("#!/bin/sh\necho kache\n"), 0o700)])?
  let engine = make_archive(ctx, "engine-linux", [archives.file(f"kache-engine-{LINUX}-static", bytes.from_text("#!/bin/sh\necho kache-engine\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "kache-linux", [
    spec("kache", "release-kache", "", LINUX, frontend), spec("kache-engine", "release-kache", "", LINUX, engine)])?
  let cache = fp"{fixture.directory}/cache"
  let first = install_from(fixture, "kache", cache, LINUX)?
  assert fp"{first}/kache".is_file()? and fp"{first}/kache-engine".is_file()?, first.display()
  assert mode_of(fp"{first}/kache")? == 0o755 and mode_of(fp"{first}/kache-engine")? == 0o755
  let updated_engine = make_archive(ctx, "engine-updated", [archives.file(f"kache-engine-{LINUX}-static", bytes.from_text("#!/bin/sh\necho updated engine\n"), 0o700)])?
  let second_fixture = fixture_multi(ctx, "kache-updated", [
    spec("kache", "release-kache", "", LINUX, frontend), spec("kache-engine", "release-kache", "", LINUX, updated_engine)])?
  let second = install_from(second_fixture, "kache", cache, LINUX)?
  assert second != first
  assert fp"{second}/kache-engine".read_text()? == "#!/bin/sh\necho updated engine\n"
}

test test_install_kache_keeps_each_products_notices_apart { |ctx|
  var specs: List[ArchiveSpec] = []
  for product in ["kache", "kache-engine"] {
    let name = f"{product}-{LINUX}-static"
    let archive = make_archive(ctx, f"{product}-notices", [
      archives.file("LICENSE", bytes.from_text(f"{product} license\n"), 0o644),
      archives.file("THIRD-PARTY-NOTICES.txt", bytes.from_text(f"{product} notices\n"), 0o644),
      archives.file(name, bytes.from_text(f"#!/bin/sh\necho {product}\n"), 0o755),
      archives.file(f"{name}.spdx.json", bytes.from_text(f"{product} sbom\n"), 0o644),
    ])?
    specs += [spec(product, "release-kache", "", LINUX, archive)]
  }
  let fixture = fixture_multi(ctx, "kache-notices", specs)?
  let bindir = install_from(fixture, "kache", fp"{fixture.directory}/cache", LINUX)?
  assert (child_names(bindir)? |> sort |> collect()) == [".buildlib-manifest", "kache", "kache-engine", "share"]
  let manifest = fp"{bindir}/.buildlib-manifest".read_text()?
  for product in ["kache", "kache-engine"] {
    let kept = f"share/licenses/{product}"
    assert fp"{bindir}/{kept}/LICENSE".read_text()? == f"{product} license\n"
    assert fp"{bindir}/{kept}/THIRD-PARTY-NOTICES.txt".read_text()? == f"{product} notices\n"
    assert fp"{bindir}/{kept}/{product}-{LINUX}-static.spdx.json".read_text()? == f"{product} sbom\n"
    assert mode_of(fp"{bindir}/{kept}/LICENSE")? == 0o644
    assert f"{kept}/LICENSE" in manifest
  }
}

test test_install_repairs_untraversable_cached_links { |ctx|
  let archive = make_archive(ctx, "untraversable-link", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  let fixture = fixture_multi(ctx, "untraversable-link", [spec("rg", "t1", "", TRIPLE, archive)])?
  for target in ["missing/../real", "real/"] {
    for absolute in [false, true] {
      let cache = fp"{fixture.directory}/cache-{target.replace("/", with: "_")}-{absolute}"
      let root = fp"{cache}/rg/{sha}"
      root.mkdir(parents: true)?
      let real = fp"{root}/real"
      real.write("program", mode: 0o755)?
      let program = fp"{root}/rg"
      let link_target = if absolute { fp"{root}/{target}" } else { Path(target) }
      fs.symlink(link_target, program)?
      match tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE) {
        Err(failure) => assert "missing or not executable" in failure.message, failure.message
        Ok(_) => fail f"{target} was cached"
      }
      let before = attempts(fixture)?.len()
      assert install_from(fixture, "rg", cache, TRIPLE)? == root
      assert ! (program.is_symlink() ?? false)
      assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == root
      assert attempts(fixture)?.len() == before + 1
    }
  }
}

test test_capture_static_executes_only_declared_cached_programs { |ctx|
  let host = targets.native_target()?
  if targets.linux_details(host) != null {
    let output = if host.triple == LINUX { LINUX_ARM } else { LINUX }
    let sdk = make_archive(ctx, "sdk", [
      archives.directory("sdk/"), archives.file("sdk/header.h", bytes.from_text("int api(void);\n")),
    ])?
    let fixture = fixture_multi(ctx, "offline", [
      spec("rg", "t1", "", host.triple, ctx.xsh_bin),
      spec("ffmpeg-play-sdk", "t1", "1.0", host.triple, sdk),
    ])?
    let cache = fp"{fixture.directory}/cache"
    let asset = tool_cache.installation_asset(fixture.lock, "rg", host.triple)?
    let directory = fp"{cache}/rg/{asset.sha256}"
    directory.mkdir(parents: true)?
    let binary = fp"{directory}/rg"
    let _ = fs.copy_file(ctx.xsh_bin, binary)?
    binary.chmod(0o755)?
    let manifest = fp"{directory}/.buildlib-manifest"
    manifest.write(f"buildlib-manifest 1\nf 0755 {asset.size} {asset.sha256} rg\nend 1\n")
    let probe = fp"{fixture.directory}/probe.xsh"
    probe.write("""
let bin = env.get_or("PATH", "")?
assert bin != "" and ":" not in bin
assert fp"{bin}/rg".resolve()?.is_file()?
assert process.capture(process.command_argv("rg", ["rg", "--version"]))?.status.ok
assert process.capture(process.command_argv("sh", ["sh", "-c", "exit 0"])) is Err(_)
assert !fp"{bin}/sh".exists()?
assert env.get("LEAK") is Err(_)
print (env.get_or("BUILDLIB_COMPILE_TARGET", "")?)
print (args[0])
""")
    let request = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg"], execution: host.triple, compile_target: output)
    let arguments = [probe.display(), "--", "two words"]
    let outcome = env ({LEAK: "parent", PATH: "/bin"}) {
      tool_install.capture_static(request, "rg", arguments)?
    }?
    if !outcome.status.ok { eprint (outcome.stderr.utf8()?) }
    assert outcome.status.ok
    assert outcome.stdout.utf8()? == f"{output}\ntwo words\n"
    assert tool_install.capture_static(request, "sh", []) is Err(tool_cache.CacheError.Invalid {message: _})
    let unsupported = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg"], execution: host.triple, compile_target: TRIPLE)
    assert tool_install.capture_static(unsupported, "rg", arguments) is Err(tool_cache.CacheError.Invalid {message: _})
    let split = fp"{fixture.directory}/split:path"
    split.mkdir()?
    env ({TMPDIR: split.display()}) {
      assert tool_install.capture_static(request, "rg", arguments) is Err(tool_cache.CacheError.Invalid {message: _})
    }
    let foreign = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg"], execution: output, compile_target: output)
    assert tool_install.capture_static(foreign, "rg", arguments) is Err(tool_cache.CacheError.Invalid {message: _})
    let duplicate = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg", "rg"], execution: host.triple, compile_target: output)
    assert tool_install.capture_static(duplicate, "rg", arguments) is Err(tool_cache.CacheError.Invalid {message: _})
    let _ = install_from(fixture, "ffmpeg-play-sdk", cache, host.triple)?
    let mixed = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg", "ffmpeg-play-sdk"], execution: host.triple, compile_target: output)
    assert tool_install.capture_static(mixed, "rg", arguments) is Err(tool_cache.CacheError.Invalid {message: _})
    binary.chmod(0o700)?
    assert tool_install.capture_static(request, "rg", arguments) is Err(_)
    manifest.remove()?
    assert tool_install.capture_static(request, "rg", arguments) is Err(_)
    binary.remove()?
    assert tool_install.capture_static(request, "rg", arguments) is Err(_)
  }
}

test test_capture_static_refuses_runtime_dependencies_and_wrong_architecture { |ctx|
  let host = targets.native_target()?
  if let linux = targets.linux_details(host) {
    let other = if host.triple == LINUX { elf_file.EM_AARCH64 } else { elf_file.EM_X86_64 }
    let images = [
      binaries.elf_image(machine: linux.elf_machine)?,
      binaries.elf_image(machine: linux.elf_machine, etype: elf_file.ET_EXEC, interp: null, needed: ["libc.so"])?,
      binaries.elf_image(machine: other, etype: elf_file.ET_EXEC, interp: null)?,
    ]
    for index in range(images.len()) {
      let name = f"runtime-{index}"
      let archive = make_archive(ctx, name, [archives.file("rg", images[index], 0o755)])?
      let fixture = fixture_multi(ctx, name, [spec("rg", "t1", "", host.triple, archive)])?
      let cache = fp"{fixture.directory}/cache"
      let _ = install_from(fixture, "rg", cache, host.triple)?
      let request = tool_install.StaticEnvironment(lock: fixture.lock, cache:, tools: ["rg"], execution: host.triple, compile_target: host.triple)
      assert tool_install.capture_static(request, "rg", []) is Err(tool_cache.CacheError.Invalid {message: _})
    }
  }
}
