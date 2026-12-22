use hashing
use release_assets

type Run = {code: Int, stdout: Str, stderr: Str}

proc run_shell(program: Path, argv: List[Str], directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/shell-out")?
  let err = fs.temp_sibling(fp"{directory}/shell-err")?
  let result = env (extras) {
    let handle = spawn process.command_argv(program, [program.display(), @argv], cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    Run(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc run_script(script: Path, argv: List[Str], directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/script-out")?
  let err = fs.temp_sibling(fp"{directory}/script-err")?
  let result = env (extras) {
    let handle = spawn process.command_argv(p"/bin/sh", ["sh", script.display(), @argv], cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    Run(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc seeded_launcher(ctx: TestContext, name: Str, reverse: Bool = true) -> Result[Path, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let bootstrap = fp"{base}/bootstrap"
  bootstrap.mkdir(parents: true)?
  fp"{bootstrap}/buildlib-xsh".write(fp"{root}/bootstrap/buildlib-xsh".read_bytes()?, mode: 0o755)?
  fp"{bootstrap}/buildlib-tasks".write(fp"{root}/bootstrap/buildlib-tasks".read_bytes()?)
  let runtime = bytes.from_text("#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
  let digest = hash.sha256(runtime).hex()
  var rows: List[Str] = []
  for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"] {
    rows += [f"{target} https://example.invalid/xsh {runtime.len()} {digest} {["0" for _ in range(40)].join(separator: "")}"]
  }
  fp"{bootstrap}/xsh-runtime.lock".write(rows.join(separator: "\n") + "\n")
  let cached = fp"{base}/cache/buildlib-xsh"
  cached.mkdir(parents: true)?
  cached.chmod(0o700)?
  let product = fp"{cached}/{digest}"
  product.write(runtime, mode: 0o700)?
  let _ = reverse
  Ok(base)
}

proc launcher_env(base: Path) -> Result[Map[Str], Error> {
  Ok({
    PATH: env.get_or("PATH", "/usr/bin:/bin")?,
    XDG_CACHE_HOME: fp"{base}/cache".display(),
    RUNNER_TEMP: "",
  })
}

test test_launcher_runs_each_command_through_its_entry { |ctx|
  for item in [
    {arguments: ["tools", "cache-key", "rg"], entry: "tools_cache_key.xsh", separators: ["--", "--"]},
    {arguments: ["tools", "cached", "rg"], entry: "tools_cached.xsh", separators: ["--", "--"]},
    {arguments: ["tools", "install", "rg", "--lock", "a b"], entry: "tools_install.xsh", separators: ["--", "--"]},
    {arguments: ["tools", "receipt", "rg"], entry: "install.xsh", separators: ["--"]},
    {arguments: ["tools", "--help"], entry: "install.xsh", separators: ["--"]},
    {arguments: [], entry: "install.xsh", separators: ["--"]},
  ] {
    let base = seeded_launcher(ctx, "launcher-route")?
    let ran = run_shell(fp"{base}/bootstrap/buildlib-xsh", item.arguments, base, launcher_env(base)?)?
    assert ran.code == 0, ran.stderr
    assert ran.stdout.lines() == [fp"{base}/src/buildlib/xsh/{item.entry}".display(), @item.separators, @item.arguments]
  }
}

test test_launcher_creates_a_missing_tmpdir { |ctx|
  let base = seeded_launcher(ctx, "launcher-tmpdir")?
  let tmpdir = fp"{base}/work/tmp"
  let extras = launcher_env(base)?
  let with_tmp = extras.set("TMPDIR", tmpdir.display())
  let ran = run_shell(fp"{base}/bootstrap/buildlib-xsh", ["tools", "install", "rg"], base, with_tmp)?
  assert ran.code == 0, ran.stderr
  assert tmpdir.is_dir()?
}

test test_launcher_refuses_a_tampered_runtime_cache { |ctx|
  let tampers = ["symlink", "not-executable", "group-writable", "changed-bytes", "writable-cache"]
  for tamper in tampers {
    let base = seeded_launcher(ctx, f"launcher-tamper-{tamper}")?
    let cached = fp"{base}/cache/buildlib-xsh"
    let entries = fs.children(cached)? |> collect()
    let product = entries[0].path
    if tamper == "symlink" {
      let moved = fp"{product.parent()}/moved"
      product.rename(to: moved)?
      fs.symlink(moved, product)?
    } else if tamper == "not-executable" {
      product.chmod(0o600)?
    } else if tamper == "group-writable" {
      product.chmod(0o720)?
    } else if tamper == "changed-bytes" {
      let original = product.read_bytes()?
      product.write(bytes.concat([bytes.from_text("#!/bin/sh\nprintf 'X"), original.slice(19)]), mode: 0o700)?
    } else {
      cached.chmod(0o770)?
    }
    let ran = run_script(fp"{base}/bootstrap/buildlib-xsh", ["tools", "cached", "rg"], base, launcher_env(base)?)?
    assert ran.code != 0, tamper
    assert ran.stdout == "", tamper
  }
}

test test_xsh_products_matches_pinned_products { |ctx|
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: "xsh-products-ok")?
  let bootstrap = fp"{base}/bootstrap"
  bootstrap.mkdir(parents: true)?
  fp"{bootstrap}/xsh-products".write(fp"{root}/bootstrap/xsh-products".read_bytes()?, mode: 0o755)?
  fp"{bootstrap}/buildlib-tasks".write(fp"{root}/bootstrap/buildlib-tasks".read_bytes()?)
  let xsh = bytes.from_text("#!/bin/sh\nexit 0\n")
  let xsht = bytes.from_text("#!/bin/sh\nexit 0\n")
  let xsh_digest = hash.sha256(xsh).hex()
  let xsht_digest = hash.sha256(xsht).hex()
  let host = system.uname()?
  let target = if host.sysname == "Darwin" { "aarch64-apple-darwin" } else if host.machine == "x86_64" { "x86_64-unknown-linux-musl" } else { "aarch64-unknown-linux-musl" }
  let source = ["a" for _ in range(40)].join(separator: "")
  fp"{bootstrap}/xsh-runtime.lock".write(f"{target} https://example.invalid/xsh {xsh.len()} {xsh_digest} {source}\n")
  fp"{bootstrap}/xsht-runtime.lock".write(f"{target} https://example.invalid/xsht {xsht.len()} {xsht_digest} {source}\n")
  let cache = fp"{base}/cache/buildlib-xsh"
  cache.mkdir(parents: true)?
  cache.chmod(0o700)?
  fp"{cache}/{xsh_digest}".write(xsh, mode: 0o700)?
  let xsht_dir = fp"{cache}/xsht"
  xsht_dir.mkdir()
  xsht_dir.chmod(0o700)?
  fp"{xsht_dir}/{xsht_digest}".write(xsht, mode: 0o700)?
  let provenance = fp"{base}/provenance.json"
  let ran = run_script(fp"{bootstrap}/xsh-products", [provenance.display()], base, launcher_env(base)?)?
  assert ran.code == 0, ran.stderr
  let lines = ran.stdout.lines()
  assert lines[0] == f"XSH={cache}/{xsh_digest}" and lines[1] == f"XSHT={xsht_dir}/{xsht_digest}"
  assert json.decode(provenance.read_text()?)? == json.decode(f"{{\"source\":\"{source}\",\"build\":\"release\",\"target\":\"{target}\",\"linkage\":\"static\",\"patch\":\"none\",\"sha256\":{{\"xsh\":\"{xsh_digest}\",\"xsht\":\"{xsht_digest}\"}}}}")?
}

test test_launcher_routes_tasks_to_scripts_tasks_sh { |ctx|
  for command in ["tasks", "plan", "run"] {
    let base = seeded_launcher(ctx, f"launcher-tasks-{command}")?
    fp"{base}/scripts".mkdir(parents: true)?
    fp"{base}/scripts/tasks.xsh".write("")
    let ran = run_shell(fp"{base}/bootstrap/buildlib-xsh", [command, "lint"], base, launcher_env(base)?)?
    assert ran.code == 0, ran.stderr
    assert ran.stdout.lines() == [fp"{base}/scripts/tasks.xsh".display(), "--", command, "lint"]
  }
}

type BuildlibRun = {base: Path, lock: Path, data: Path, bindir: Path, cache: Path}

proc buildlib_run_fixture(ctx: TestContext, name: Str) -> Result[BuildlibRun, Error> {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let scripts = fp"{base}/scripts"
  scripts.mkdir()
  fp"{scripts}/buildlib-run".write(fp"{root}/bootstrap/buildlib-run".read_bytes()?, mode: 0o755)?
  let data = fp"{base}/data"
  data.mkdir()
  let payload = fp"{base}/payload/python/bin"
  payload.mkdir(parents: true)?
  let python = fp"{payload}/python3.15"
  python.write("#!/bin/sh\nif [ \"$2\" != \"import sys\" ]; then echo executed; fi\n", mode: 0o755)?
  let tree = fp"{base}/tree"
  fp"{tree}/bin".mkdir(parents: true)?
  fp"{tree}/bin/python3.15".write("#!/bin/sh\nif [ \"$2\" != \"import sys\" ]; then echo executed; fi\n", mode: 0o755)?
  let archive = fp"{data}/python.tar.xz"
  let _ = release_assets.create_archive(tree, archive, 0, prefix: "python")?
  let wheel = fp"{data}/wheel.whl"
  wheel.write(bytes.from_text("wheel fixture"))
  let archive_digest = hashing.sha256_file(archive)?
  let wheel_digest = hashing.sha256_file(wheel)?
  let archive_size = fs.stat(archive)?.size
  let lock = fp"{scripts}/python.lock"
  lock.write(f"release fixture\nwheel https://fixture/wheel.whl {wheel_digest}\npython aarch64-apple-darwin https://fixture/python.tar.xz {archive_size} {archive_digest}\npython x86_64-unknown-linux-musl https://fixture/python.tar.xz {archive_size} {archive_digest}\n")
  let bindir = fp"{base}/bin"
  bindir.mkdir()
  fp"{bindir}/uname".write("#!/bin/sh\ncase \"$1\" in -s) echo Darwin;; -m) echo arm64;; esac\n", mode: 0o755)?
  let sw_vers = fp"{bindir}/sw_vers"
  set_sw_vers(sw_vers, "echo 27.0")?
  let curl = fp"{bindir}/curl"
  curl.write(r"""#!/bin/sh
out=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    https://fixture/*) name=${1#https://fixture/}; shift ;;
    --proto|--proto-redir|--retry) shift 2 ;;
    *) shift ;;
  esac
done
cp "$FIXTURE_DATA/$name" "$out"
""", mode: 0o755)
  Ok(BuildlibRun(base:, lock:, data:, bindir:, cache: fp"{base}/cache"))
}

proc set_sw_vers(path: Path, body: Str) -> Result[Unit, Error] {
  path.write(f"#!/bin/sh\necho called >> \"{path.parent()}/sw_vers.calls\"\n[ \"$1\" = -productVersion ] || exit 2\n{body}\n", mode: 0o755)
}

proc run_buildlib_run(fixture: BuildlibRun, extras: Map[Str] = {}) -> Result[Run, Error] {
  var environment: Map[Str] = {
    PATH: f"{fixture.bindir.display()}:{env.get_or("PATH", "/usr/bin:/bin")?}",
    BUILDLIB_CACHE: fixture.cache.display(),
    FIXTURE_DATA: fixture.data.display(),
  }
  for extra in extras { environment = environment.set(extra.key, extra.value) }
  run_shell(fp"{fixture.base}/scripts/buildlib-run", ["--", "-c", "pass"], fixture.base, environment)
}

test test_buildlib_run_accepts_a_pinned_python_and_caches_it { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-ok")?
  let ran = run_buildlib_run(fixture)?
  assert ran.code == 0, ran.stderr
  assert "executed" in ran.stdout
}

test test_buildlib_run_rejects_digest_and_size { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-digest")?
  let original = fixture.lock.read_text()?
  let lines = original.trim().lines()
  var target_line = 0
  for index, line in lines {
    if line.starts_with("python aarch64-apple-darwin") { target_line = index }
  }
  let fields = lines[target_line].split(" ")
  var bad = fields[0..fields.len() - 1] + [["0" for _ in range(64)].join(separator: "")]
  var updated = lines
  updated[target_line] = bad.join(separator: " ")
  fixture.lock.write(updated.join(separator: "\n") + "\n")
  let digest_run = run_buildlib_run(fixture)?
  assert digest_run.code != 0
  assert "sha256 mismatch" in digest_run.stderr, digest_run.stderr
  assert "executed" not in digest_run.stdout
  var size_fields = fields[0..fields.len() - 2] + ["1", fields[fields.len() - 1]]
  updated[target_line] = size_fields.join(separator: " ")
  fixture.lock.write(updated.join(separator: "\n") + "\n")
  let size_run = run_buildlib_run(fixture)?
  assert size_run.code != 0
  assert "size mismatch" in size_run.stderr, size_run.stderr
  assert "executed" not in size_run.stdout
}

test test_buildlib_run_macos_version_floor { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-macos")?
  let sw_vers = fp"{fixture.bindir}/sw_vers"
  for version in ["26.4", "26.99.9", "15.6.1", "10.16", "9"] {
    set_sw_vers(sw_vers, f"echo {version}")?
    let ran = run_buildlib_run(fixture)?
    assert ran.code == 1, version
    assert ran.stderr.starts_with("buildlib-run: "), version
    assert f"macOS {version}" in ran.stderr and "requires macOS 27" in ran.stderr, ran.stderr
    assert ran.stdout == ""
    assert ! fixture.cache.exists()?
  }
  for version in ["27", "27.0", "27.2.1", "28.0", "100.1"] {
    let fresh = buildlib_run_fixture(ctx, f"run-macos-{version.replace(".", with: "_")}")?
    let stub = fp"{fresh.bindir}/sw_vers"
    set_sw_vers(stub, f"echo {version}")?
    let ran = run_buildlib_run(fresh)?
    assert ran.code == 0, ran.stderr
    assert "executed" in ran.stdout, version
  }
  for stubBody in ["exit 1", "echo", "echo beta", "echo .5"] {
    let fresh = buildlib_run_fixture(ctx, f"run-macos-bad-{stubBody.replace(" ", with: "_")}")?
    let stub = fp"{fresh.bindir}/sw_vers"
    set_sw_vers(stub, stubBody)?
    let ran = run_buildlib_run(fresh)?
    assert ran.code == 1
    assert "macOS version" in ran.stderr, ran.stderr
    assert "executed" not in ran.stdout
    assert ! fresh.cache.exists()?
  }
}

test test_buildlib_run_linux_ignores_macos_floor_and_refuses_unknown_hosts { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-linux")?
  fp"{fixture.bindir}/uname".write("#!/bin/sh\ncase \"$1\" in -s) echo Linux;; -m) echo x86_64;; esac\n", mode: 0o755)?
  set_sw_vers(fp"{fixture.bindir}/sw_vers", "echo 1")?
  let ran = run_buildlib_run(fixture)?
  assert "macOS" not in ran.stderr
  assert ! fp"{fixture.bindir}/sw_vers.calls".exists()?
  let other = buildlib_run_fixture(ctx, "run-unknown")?
  fp"{other.bindir}/uname".write("#!/bin/sh\necho unsupported\n", mode: 0o755)?
  let refused = run_buildlib_run(other)?
  assert refused.code != 0
  assert "unsupported host" in refused.stderr, refused.stderr
}

test test_buildlib_run_rejects_uv_and_names_musl_floor { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-uv")?
  fixture.lock.write(fixture.lock.read_text()? + f"uv aarch64-apple-darwin https://fixture/uv.tar.gz 1 {["0" for _ in range(64)].join(separator: "")}\n")
  let ran = run_buildlib_run(fixture)?
  assert ran.code != 0
  assert "invalid lock record: uv" in ran.stderr, ran.stderr
  assert "executed" not in ran.stdout
  let old = buildlib_run_fixture(ctx, "run-musl")?
  let failed_python = fp"{old.base}/failed/python/bin"
  failed_python.mkdir(parents: true)?
  fp"{failed_python}/python3.15".write("#!/bin/sh\necho \"Error relocating: symbol not found\" >&2\nexit 1\n", mode: 0o755)?
  let tree = fp"{old.base}/failed-tree"
  fp"{tree}/bin".mkdir(parents: true)?
  fp"{tree}/bin/python3.15".write("#!/bin/sh\necho \"Error relocating: symbol not found\" >&2\nexit 1\n", mode: 0o755)?
  let archive = fp"{old.data}/python.tar.xz"
  archive.remove()?
  let _ = release_assets.create_archive(tree, archive, 0, prefix: "python")?
  let digest = hashing.sha256_file(archive)?
  let records = old.lock.read_text()?.trim().lines()
  var target_line = 0
  for index, line in records {
    if line.starts_with("python aarch64-apple-darwin") { target_line = index }
  }
  let fields = records[target_line].split(" ")
  var updated = records
  updated[target_line] = (fields[0..fields.len() - 2] + [f"{fs.stat(archive)?.size}", digest]).join(separator: " ")
  old.lock.write(updated.join(separator: "\n") + "\n")
  let failed = run_buildlib_run(old)?
  assert failed.code != 0
  assert "system musl too old: need >= 1.2.5" in failed.stderr, failed.stderr
  assert "executed" not in failed.stdout
  assert ! fp"{old.cache}/{digest}/.smoke-ok".exists()?
}

test test_buildlib_run_requires_sha256sum_and_reuses_cache_offline { |ctx|
  let fixture = buildlib_run_fixture(ctx, "run-cache")?
  let first = run_buildlib_run(fixture)?
  assert first.code == 0, first.stderr
  let curl = fp"{fixture.bindir}/curl"
  curl.write("#!/bin/sh\nexit 1\n", mode: 0o755)?
  let offline = run_buildlib_run(fixture)?
  assert offline.code == 0, offline.stderr
  assert "executed" in offline.stdout
  let expected_cache = [
    hashing.sha256_file(fp"{fixture.data}/python.tar.xz")?,
    hashing.sha256_file(fp"{fixture.data}/wheel.whl")?,
  ] |> sort |> collect()
  assert child_names(fixture.cache)? == expected_cache
  let isolated = fp"{fixture.base}/isolated-bin"
  isolated.mkdir()?
  for directory in [fixture.bindir, p"/usr/bin", p"/bin"] {
    if directory.is_dir()? {
      for entry in fs.children(directory)? {
        if entry.name == "sha256sum" { continue }
        let target = fp"{isolated}/{entry.name}"
        if !(target.exists()? ?? false) and (fs.access(entry.path, execute: true) ?? false) {
          fs.symlink(entry.path, target)?
        }
      }
    }
  }
  let shasum = fp"{isolated}/shasum"
  if !(shasum.exists()? ?? false) {
    shasum.write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  }
  let no_sum = run_buildlib_run(fixture, {PATH: isolated.display()})?
  assert no_sum.code == 1, no_sum.stderr
  assert no_sum.stderr == "buildlib-run: install sha256sum\n", no_sum.stderr
  assert "executed" not in no_sum.stdout
}

proc child_names(directory: Path) -> Result[List[Str], Error> {
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

type Consumer = {root: Path, base: Path, archive: Path, archive_digest: Str, runtime_digest: Str,
                 module_digests: Map[Str], cache: Path, fakebin: Path, log: Path, home: Path}

proc consumer(ctx: TestContext, name: Str) -> Result[Consumer, Error] {
  let repo = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let root = fp"{base}/consumer"
  let _ = fs.copy_tree(fp"{repo}/tests/fixtures/tasks-consumer", root, parents: true)?
  fp"{root}/bootstrap".mkdir(parents: true)?
  fp"{root}/bootstrap/buildlib-tasks".write(fp"{repo}/bootstrap/buildlib-tasks".read_bytes()?, mode: 0o755)?
  let archive = fp"{base}/assets/buildlib-xsh.zip"
  fp"{base}/assets".mkdir(parents: true)?
  let url = "https://example.invalid/release-consumer/buildlib-xsh.zip"
  let packaged = run.capture --text $ctx.xsh_bin fp"{repo}/scripts/package_xsh.xsh" -- --url $url $archive
  assert packaged.status.ok, packaged.stderr
  let rows = packaged.stdout.lines()
  let archive_fields = rows[0].split(" ")
  assert archive_fields[0] == "archive" and archive_fields[1] == url
  let archive_digest = archive_fields[3]
  var module_digests: Map[Str] = {}
  for line in rows[1..] {
    let parts = line.split(" ")
    if parts.len() == 3 and parts[0] == "module" {
      module_digests = module_digests.set(parts[1], parts[2])
    }
  }
  let runtime_size = fs.stat(ctx.xsh_bin)?.size
  let runtime_digest = hashing.sha256_file(ctx.xsh_bin)?
  var lock_rows: List[Str] = []
  for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"] {
    lock_rows += [f"{target} https://example.invalid/xsh {runtime_size} {runtime_digest} {["0" for _ in range(40)].join(separator: "")}"]
  }
  lock_rows += rows
  fp"{root}/bootstrap/buildlib-tasks.lock".write(lock_rows.join(separator: "\n") + "\n")
  let cache = fp"{base}/cache"
  let fakebin = fp"{base}/bin"
  fakebin.mkdir()
  let log = fp"{base}/shim.log"
  for item in [{name: "curl", code: "97"}, {name: "python", code: "98"}, {name: "python3", code: "98"}] {
    fp"{fakebin}/{item.name}".write(f"#!/bin/sh\necho \"{item.name} $*\" >> \"$BUILDLIB_TEST_LOG\"\nexit {item.code}\n", mode: 0o755)?
  }
  let home = fp"{base}/home"
  home.mkdir()
  Ok(Consumer(root:, base:, archive:, archive_digest:, runtime_digest:, module_digests:, cache:, fakebin:, log:, home:))
}

proc consumer_env(ctx: TestContext, consumer: Consumer, cold: Bool = false, extras: Map[Str] = {}) -> Result[Map[Str], Error> {
  var environment: Map[Str] = {
    PATH: f"{consumer.fakebin.display()}:{env.get_or("PATH", "/usr/bin:/bin")?}",
    XDG_CACHE_HOME: consumer.cache.display(),
    RUNNER_TEMP: "",
    HOME: consumer.home.display(),
    TMPDIR: consumer.base.display(),
    BUILDLIB_TEST_LOG: consumer.log.display(),
  }
  if cold {
    environment = environment.set("BUILDLIB_XSH_LIBRARY_ASSET", consumer.archive.display())
    environment = environment.set("BUILDLIB_XSH_RUNTIME_ASSET", ctx.xsh_bin.display())
  }
  for extra in extras { environment = environment.set(extra.key, extra.value) }
  Ok(environment)
}

proc ctx_xsh_bin() -> Str {
  "/tmp/unused"
}

proc run_consumer(ctx: TestContext, consumer: Consumer, arguments: List[Str], cold: Bool = false, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{consumer.base}/c-out")?
  let err = fs.temp_sibling(fp"{consumer.base}/c-err")?
  var environment = consumer_env(ctx, consumer, cold:, extras:)?
  let result = env (environment) {
    let handle = spawn process.command_argv(fp"{consumer.root}/bootstrap/buildlib-tasks",
      [fp"{consumer.root}/bootstrap/buildlib-tasks".display(), "tasks.xsh", @arguments],
      cwd: consumer.root, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    Run(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc assert_consumer_commands(ctx: TestContext, consumer: Consumer, cold: Bool = false) -> Result[Unit, Error] {
  let listed = run_consumer(ctx, consumer, ["tasks", "--json"], cold)?
  assert listed.code == 0 and listed.stderr == "", listed.stderr
  let data = json.decode(listed.stdout)?.require(Map[Any])?
  let tasks = data.get("tasks")?.require(List[Any])?
  assert tasks.len() == 2
  assert json.encode(tasks[0])? == "{\"arguments\":[{\"default\":1,\"maximum\":64,\"minimum\":1,\"name\":\"jobs\",\"type\":\"int\"}],\"effects\":[\"write\"],\"name\":\"hello\",\"resources\":[\"work\"],\"summary\":\"write a call marker\"}"
  assert json.encode(tasks[1])? == "{\"arguments\":[{\"default\":1,\"maximum\":64,\"minimum\":1,\"name\":\"jobs\",\"type\":\"int\"}],\"effects\":[],\"name\":\"broken\",\"resources\":[],\"summary\":\"exit 7\"}"
  let planned = run_consumer(ctx, consumer, ["plan", "hello", "--json"], cold)?
  assert planned.code == 0 and planned.stderr == ""
  assert planned.stdout.trim() == "{\"arguments\":{\"jobs\":1},\"steps\":[{\"argv\":[\"/bin/sh\",\"-c\",\"echo ran >> calls\"],\"effects\":[\"write\"],\"name\":\"mark\",\"needs\":[],\"removes\":[],\"resources\":[\"work\"]}],\"task\":\"hello\"}", planned.stdout
  let ran = run_consumer(ctx, consumer, ["run", "hello"], cold)?
  assert ran.code == 0 and ran.stderr == ""
  assert ran.stdout == "/bin/sh -c echo ran >> calls\n"
  assert fp"{consumer.root}/calls".read_text()? == "ran\n"
  let failed = run_consumer(ctx, consumer, ["run", "broken"], cold)?
  assert failed.code == 7 and failed.stderr == ""
  assert failed.stdout == "/bin/sh -c exit 7\n"
  let unknown = run_consumer(ctx, consumer, ["run", "nope"], cold)?
  assert unknown.code == 2 and unknown.stdout == ""
  assert "unknown task 'nope'" in unknown.stderr
  Ok()
}

proc seed_consumer_cache(consumer: Consumer, xsh: Path) -> Result[Unit, Error] {
  consumer.cache.mkdir(parents: true)?
  consumer.cache.chmod(0o700)?
  let directory = fp"{consumer.cache}/buildlib-xsh"
  directory.mkdir()
  directory.chmod(0o700)?
  let runtime = fp"{directory}/{consumer.runtime_digest}"
  let _ = fs.copy_file(xsh, runtime)?
  runtime.chmod(0o700)?
  let library = fp"{directory}/buildlib-{consumer.archive_digest}"
  library.mkdir()
  library.chmod(0o700)?
  archive.extract(consumer.archive, library, .Zip)?
  for entry in fs.children(library)? {
    entry.path.chmod(0o644)?
  }
  Ok()
}

proc bytes_from_single(value: Int) -> Bytes {
  bytes.from_ints([value]) ?? bytes.from_text("")
}

test test_consumer_entry_installs_from_a_local_archive_cold { |ctx|
  let consumer = consumer(ctx, "consumer-cold")?
  assert_consumer_commands(ctx, consumer, true)?
  let library = fp"{consumer.cache}/buildlib-xsh/buildlib-{consumer.archive_digest}"
  let names = [entry.name for entry in fs.children(library)?]
  assert names.to_set() == consumer.module_digests.keys().to_set()
  for entry in consumer.module_digests {
    assert hashing.sha256_file(fp"{library}/{entry.key}")? == entry.value
  }
  let cache_names = [entry.name for entry in fs.children(fp"{consumer.cache}/buildlib-xsh")?] |> sort |> collect()
  let expected_names = [consumer.runtime_digest, f"buildlib-{consumer.archive_digest}"] |> sort |> collect()
  assert cache_names == expected_names
  assert ! consumer.log.exists()?
}

test test_consumer_entry_refuses_an_unmatched_archive { |ctx|
  let consumer = consumer(ctx, "consumer-bad-archive")?
  let damaged = fp"{consumer.base}/damaged.zip"
  let body = consumer.archive.read_bytes()?
  let last = body.byte_at(body.len() - 1) ?? 0
  let changed = if last < 128 { last + 128 } else { last - 128 }
  damaged.write(bytes.concat([body.slice(0, body.len() - 1), bytes.from_ints([changed])?]))
  let refused = run_consumer(ctx, consumer, ["tasks", "--json"], false,
    {BUILDLIB_XSH_LIBRARY_ASSET: damaged.display(), BUILDLIB_XSH_RUNTIME_ASSET: ctx.xsh_bin.display()})?
  assert refused.code != 0 and refused.stdout == ""
  assert "archive size or SHA-256 mismatch" in refused.stderr, refused.stderr
  assert ! fp"{consumer.cache}/buildlib-xsh/buildlib-{consumer.archive_digest}".exists()?
  assert ! consumer.log.exists()?
}

test test_consumer_entry_warms_a_preseeded_cache_offline { |ctx|
  let consumer = consumer(ctx, "consumer-warm")?
  seed_consumer_cache(consumer, ctx.xsh_bin)?
  assert_consumer_commands(ctx, consumer, false)?
  assert ! consumer.log.exists()?
}

test test_consumer_entry_rejects_and_reacquires_a_damaged_cache { |ctx|
  for damage in ["changed", "missing", "runtime"] {
    let consumer = consumer(ctx, f"consumer-damage-{damage}")?
    seed_consumer_cache(consumer, ctx.xsh_bin)?
    let library = fp"{consumer.cache}/buildlib-xsh/buildlib-{consumer.archive_digest}"
    let runtime = fp"{consumer.cache}/buildlib-xsh/{consumer.runtime_digest}"
    if damage == "changed" {
      let module = fp"{library}/task_runner.xsh"
      module.write(module.read_text()? + "\n# tampered\n")
    } else if damage == "missing" {
      fp"{library}/task_runner.xsh".remove()?
    } else {
      runtime.write("#!/bin/sh\nexit 0\n", mode: 0o700)?
    }
    let refused = run_consumer(ctx, consumer, ["run", "hello"])?
    assert refused.code != 0 and refused.stdout == ""
    assert "rejecting corrupt or partial cached" in refused.stderr, refused.stderr
    assert ! fp"{consumer.root}/calls".exists()?
    if damage == "runtime" {
      assert ! runtime.exists()?
    } else {
      assert ! library.exists()?
    }
    let log_before = if consumer.log.exists()? { consumer.log.read_text()? } else { "" }
    let repaired = run_consumer(ctx, consumer, ["run", "hello"], true)?
    assert repaired.code == 0 and repaired.stderr == "", repaired.stderr
    assert fp"{consumer.root}/calls".read_text()? == "ran\n"
    let module_digest = consumer.module_digests.get("task_runner.xsh") ?? ""
    assert hashing.sha256_file(fp"{library}/task_runner.xsh")? == module_digest
    assert fs.stat(runtime)?.mode.bit_and(0o777) == 448
    let log_after = if consumer.log.exists()? { consumer.log.read_text()? } else { "" }
    assert log_after == log_before, log_after
    for line in log_after.lines() {
      assert !(line.starts_with("python ") or line.starts_with("python3 ")), line
    }
  }
}
