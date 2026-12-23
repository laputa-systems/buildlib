use locks
use targets

const DIGEST = "ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a"
const WRONG_DIGEST = "a030a0a815032c73fc1bf393b39c27dad98ba9c174d70602db6c37dbf2ac3430"
const PAYLOAD = "upstream tarball bytes\n"

proc payload() -> Result[Bytes, Error] {
  Ok(bytes.from_text(PAYLOAD).repeat(100)?)
}

proc sample(name: Str, size: Int? = 2300, sha256: Str = DIGEST, urls: List[Str] = [],
            role: Str? = null, target: Str? = null) -> locks.Input {
  locks.Input(name:, version: "1", sha256:, urls:, size:, role:, target:, license: null, purpose: null,
              extra: {})
}

type DocCase = {document: Str, reason: Str}
type BudgetCase = {document: Str, reason: Str}
type Reply = {kind: Str, file: Str?, status: Int?, message: Str?}
type DownloadCase = {path: Str, limit: Int?, response: Bytes, expected: Str}

proc attempt_lines(directory: Path) -> Result[List[Str], Error] {
  let attempts = fp"{directory}/attempts"
  if !attempts.exists()? { return Ok([]) }
  Ok(attempts.read_lines()?)
}

proc record(url: Str) -> Result[Unit, Error] {
  let directory = env.get_or("LOCK_FIXTURE", "")?
  let attempts = fp"{directory}/attempts"
  let before = if attempts.exists()? { attempts.read_text()? } else { "" }
  attempts.write(f"{before}{url}\n")
  Ok()
}

proc scripted(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  record(url)?
  let directory = env.get_or("LOCK_FIXTURE", "")?
  let config = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in config {
    return Err(NetError.Status(message: "HTTP Error 404", status: 404))
  }
  let reply = config.get(url)?.require(Reply)?
  match reply.kind {
    "status" => Err(NetError.Status(message: "status", status: reply.status ?? 404))
    "redirect" => Err(NetError.Redirect(message: reply.message ?? "", status: null))
    "offline" => Err(NetError.Other(message: reply.message ?? "offline", status: null))
    "body" => {
      let body = fp"{directory}/{reply.file ?? ""}"
      let data = body.read_bytes()?
      if let bound = limit {
        if data.len() > bound {
          return Err(NetError.Other(message: f"response body exceeds {bound} bytes", status: null))
        }
      }
      let _ = fs.copy_file(body, dest)?
      Ok()
    }
    else => Err(NetError.Other(message: "unknown fixture", status: null))
  }
}

proc reply(kind: Str, file: Str? = null, status: Int? = null, message: Str? = null) -> Reply {
  Reply(kind:, file:, status:, message:)
}

proc server(ctx: TestContext, name: Str, files: Map[Bytes], urls: Map[Reply]) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  for file in files {
    fp"{directory}/{file.key}".write(file.value)
  }
  fp"{directory}/urls.json".write(json.encode(urls)?)
  Ok(directory)
}

proc fixture(ctx: TestContext, name: Str, files: Map[Bytes], urls: Map[Reply], actions: List[Str]) -> Result[Path, Error] {
  let directory = server(ctx, name: name, files: files, urls: urls)?
  Ok(directory)
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

test test_load_sources_reads_the_contract_example { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-example")?
  let path = fp"{directory}/sources.lock.json"
  path.write("""{"schema_version": 1, "comment": "kept by the repository", "inputs": [
    {"name": "cpython", "version": "3.15.1", "url": "https://example.test/Python-3.15.1.tar.xz", "sha256": "DIGEST",
     "size": 2300, "role": "source", "license": "Python-2.0", "purpose": "The distributed interpreter"},
    {"name": "mirrored", "version": "3.15.1", "urls": ["https://a.test/x", "https://b.test/x"], "sha256": "DIGEST",
     "target": "all", "extra_field": [1]}
  ]}""".replace("DIGEST", with: DIGEST))
  let lock = locks.load_sources(path)?
  let first = lock.inputs[0]
  let second = lock.inputs[1]
  assert first.name == "cpython" and first.version == "3.15.1" and first.sha256 == DIGEST and first.size == 2300
  assert first.urls == ["https://example.test/Python-3.15.1.tar.xz"]
  assert first.role == "source" and first.license == "Python-2.0" and first.purpose == "The distributed interpreter"
  assert first.target is null
  assert second.urls == ["https://a.test/x", "https://b.test/x"]
  assert second.size is null and second.role is null and second.target == "all"
  assert json.encode(second.extra)? == "{\"extra_field\":[1]}"
  assert locks.find_input(lock, "mirrored")?.name == "mirrored"
  assert lock.path == path
}

test test_load_sources_reads_utf8_independent_of_locale { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-locale")?
  let path = fp"{directory}/sources.lock.json"
  path.write("{\"schema_version\": 1, \"inputs\": [{\"name\": \"café\", \"version\": \"1\", \"url\": \"https://a.test/x\", \"sha256\": \"" + DIGEST + "\"}]}")
  env ({LC_ALL: "C"}) {
    assert locks.find_input(locks.load_sources(path)?, "café")?.name == "café"
  }?
}

test test_an_empty_input_is_a_valid_pin { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-empty")?
  let path = fp"{directory}/sources.lock.json"
  path.write("{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"1\", \"url\": \"https://a.test/x\", \"sha256\": \"" + DIGEST + "\", \"size\": 0}]}")
  assert locks.find_input(locks.load_sources(path)?, "cpython")?.size == 0
}

test test_get_reports_unknown_names { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-unknown")?
  let path = fp"{directory}/sources.lock.json"
  path.write("{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"1\", \"url\": \"https://a.test/x\", \"sha256\": \"" + DIGEST + "\"}]}")
  match locks.find_input(locks.load_sources(path)?, "nope") {
    Err(locks.LockError.Invalid {reason}) => assert reason == "no input named 'nope'", reason
    else => fail "an unknown input was found"
  }
}

test test_load_sources_rejects_invalid_documents { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-invalid")?
  let path = fp"{directory}/sources.lock.json"
  let cases: List[DocCase] = [
DocCase(document: "{not json", reason: "invalid JSON: Expecting property name enclosed in double quotes: line 1 column 2 (char 1)"),
DocCase(document: "[]", reason: "expected a JSON object"),
DocCase(document: "{\"inputs\": []}", reason: "schema_version must be 1, found None"),
DocCase(document: "{\"schema_version\": 2, \"inputs\": []}", reason: "schema_version must be 1, found 2"),
DocCase(document: "{\"schema_version\": true, \"inputs\": []}", reason: "schema_version must be 1, found True"),
DocCase(document: "{\"schema_version\": \"1\", \"inputs\": []}", reason: "schema_version must be 1, found '1'"),
DocCase(document: "{\"schema_version\": 1}", reason: "inputs must be a list"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": {}}", reason: "inputs must be a list"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [\"cpython\"]}", reason: "inputs[0]: expected an object"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "inputs[0]: name must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "input 'cpython': version must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ABC\"}]}", reason: "input 'cpython': sha256 must be 64 lowercase hex digits"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"EF93E7011EF028887C80D50F89A4F059DF1B91E62DDBD1E9756427027D250F9A\"}]}", reason: "input 'cpython': sha256 must be 64 lowercase hex digits"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "input 'cpython': exactly one of url and urls is required"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"urls\": [\"https://a.test/x\"]}]}", reason: "input 'cpython': exactly one of url and urls is required"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"urls\": []}]}", reason: "input 'cpython': urls must be a nonempty list"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"urls\": \"https://a.test/x\"}]}", reason: "input 'cpython': urls must be a nonempty list"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"urls\": [\"https://a.test/x\", \"https://a.test/x\"]}]}", reason: "input 'cpython': urls repeat a mirror"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"http://example.test/x\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "input 'cpython': every URL must be an https:// string, found 'http://example.test/x'"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": 7, \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "input 'cpython': every URL must be an https:// string, found 7"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"size\": -1}]}", reason: "input 'cpython': size must be a nonnegative integer"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"size\": true}]}", reason: "input 'cpython': size must be a nonnegative integer"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"size\": \"12\"}]}", reason: "input 'cpython': size must be a nonnegative integer"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"role\": \"\"}]}", reason: "input 'cpython': role must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"license\": 3}]}", reason: "input 'cpython': license must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"target\": 5}]}", reason: "input 'cpython': target must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\", \"purpose\": \"\"}]}", reason: "input 'cpython': purpose must be a nonempty string"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "input 'cpython': invalid URL 'https://': missing host"),
DocCase(document: "{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}, {\"name\": \"cpython\", \"version\": \"3.15.1\", \"url\": \"https://example.test/Python-3.15.1.tar.xz\", \"sha256\": \"ef93e7011ef028887c80d50f89a4f059df1b91e62ddbd1e9756427027d250f9a\"}]}", reason: "duplicate input 'cpython'"),
  ]
  for item in cases {
    path.write(item.document)
    match locks.load_sources(path) {
      Err(locks.LockError.Invalid {path: where, reason, message}) => {
        assert where == path
        assert reason == item.reason, f"{item.document}: {reason}"
        assert message == f"{path}: {reason}"
      }
      Ok(_) => fail f"{item.document} was accepted"
      Err(failure) => fail failure.message
    }
  }
}

test test_unreadable_file_names_the_path { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-missing")?
  let missing = fp"{directory}/missing.json"
  match locks.load_sources(missing) {
    Err(locks.LockError.Invalid {path, reason}) => {
      assert path == missing
      assert reason == f"cannot read: [Errno 2] No such file or directory: '{missing}'", reason
    }
    else => fail "a missing file was accepted"
  }
}

test test_load_budgets_keeps_per_target_limits { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-budgets")?
  let path = fp"{directory}/release-budgets.json"
  path.write("""{"schema_version": 1, "targets": {
    "aarch64-apple-darwin": {"archive_bytes": 100, "nested": {"a": 1}},
    "x86_64-unknown-linux-musl": {}
  }}""")
  let budgets = locks.load_budgets(path)?
  assert locks.budget_for(budgets, "aarch64-apple-darwin")?.get("archive_bytes")? == 100
  assert locks.budget_for(budgets, "x86_64-unknown-linux-musl")?.keys() == []
  match locks.budget_for(budgets, "aarch64-unknown-linux-musl") {
    Err(locks.LockError.Invalid {reason}) => assert reason == "no budget recorded for target 'aarch64-unknown-linux-musl'", reason
    else => fail "a missing budget was returned"
  }
}

test test_load_budgets_rejects_invalid_documents { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-bad-budgets")?
  let path = fp"{directory}/release-budgets.json"
  let cases: List[BudgetCase] = [
BudgetCase(document: "123e+\n", reason: "invalid JSON: Extra data: line 1 column 4 (char 3)"),
BudgetCase(document: "{\"schema_version\": 1}", reason: "targets must be an object"),
BudgetCase(document: "{\"schema_version\": 1, \"targets\": []}", reason: "targets must be an object"),
BudgetCase(document: "{\"schema_version\": 1, \"targets\": {\"x86_64-linux-musl\": {}}}", reason: "targets: unsupported target 'x86_64-linux-musl'"),
BudgetCase(document: "{\"schema_version\": 1, \"targets\": {\"aarch64-apple-darwin\": 5}}", reason: "targets.aarch64-apple-darwin: expected an object"),
BudgetCase(document: "{\"schema_version\": 2, \"targets\": {}}", reason: "schema_version must be 1, found 2"),
  ]
  for item in cases {
    path.write(item.document)
    match locks.load_budgets(path) {
      Err(locks.LockError.Invalid {path: where, reason}) => {
        assert where == path
        assert reason == item.reason, f"{item.document}: {reason}"
      }
      Ok(_) => fail f"{item.document} was accepted"
      Err(failure) => fail failure.message
    }
  }
}

test test_load_budgets_reports_first_invalid_target_by_name { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-first-budget")?
  let path = fp"{directory}/release-budgets.json"
  path.write("{\"schema_version\": 1, \"targets\": {\"z-invalid\": {}, \"a-invalid\": {}}}")
  match locks.load_budgets(path) {
    Err(locks.LockError.Invalid {message}) => assert message == f"{path}: targets: unsupported target 'a-invalid'", message
    else => fail "invalid targets were accepted"
  }
}

test test_load_bootstrap_checks_only_the_schema { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-bootstrap")?
  let path = fp"{directory}/bootstrap.lock.json"
  path.write("{\"schema_version\": 1, \"toolchain\": {\"llvm\": \"23\"}}")
  let document = locks.load_bootstrap(path)?
  assert document.get("toolchain")?.require(Map[Any])?.get("llvm")? == "23"
  let wrong = fp"{directory}/other.json"
  wrong.write("{\"schema_version\": 3}")
  match locks.load_bootstrap(wrong) {
    Err(locks.LockError.Invalid {reason}) => assert "schema_version must be 1" in reason, reason
    else => fail "schema 3 was accepted"
  }
  let list = fp"{directory}/list.json"
  list.write("[1]")
  match locks.load_bootstrap(list) {
    Err(locks.LockError.Invalid {reason}) => assert reason == "expected a JSON object", reason
    else => fail "an array was accepted"
  }
}

test test_verify_file_checks_size_and_digest { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-verify")?
  let path = fp"{directory}/f"
  path.write(payload()?)
  let good = sample("x", urls: ["https://a.test/x"])
  locks.verify_file(path, good)?
  path.write(payload()?.slice(0, 2299))
  match locks.verify_file(path, good) {
    Err(locks.FetchError.Unserved {message}) => assert "size" in message, message
    else => fail "a short file verified"
  }
  path.write(bytes.from_text("z").repeat(2300)?)
  match locks.verify_file(path, good) {
    Err(locks.FetchError.Unserved {message}) => assert "sha256" in message, message
    else => fail "a wrong digest verified"
  }
  match locks.verify_file(fp"{directory}/missing", good) {
    Err(locks.FetchError.Unserved {message}) => assert "not a regular file" in message, message
    else => fail "a missing file verified"
  }
  let linked = fp"{directory}/link"
  fs.symlink(path, linked)?
  match locks.verify_file(linked, good) {
    Err(locks.FetchError.Unserved {message}) => assert "not a regular file" in message, message
    else => fail "a symlink verified"
  }
}

test test_load_sources_rejects_malformed_urls { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-urls")?
  let path = fp"{directory}/sources.lock.json"
  for url in ["https://[broken", "https:///missing-host", "https://host:invalid/x"] {
    path.write("{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"1\", \"url\": " +
               json.encode(url)? + ", \"sha256\": \"" + DIGEST + "\"}]}")
    match locks.load_sources(path) {
      Err(locks.LockError.Invalid {reason}) => assert "URL" in reason, f"{url}: {reason}"
      else => fail f"{url} was accepted"
    }
  }
  path.write("{\"schema_version\": 1, \"inputs\": [{\"name\": \"cpython\", \"version\": \"1\", \"url\": \"https:///archive\", \"sha256\": \"" + DIGEST + "\"}]}")
  match locks.load_sources(path) {
    Err(locks.LockError.Invalid {reason}) => assert reason == "input 'cpython': invalid URL 'https:///archive': missing host", reason
    else => fail "an empty host was accepted"
  }
}

test test_xsh_documents_the_decoder_refuses_name_the_file { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-duplicate")?
  let path = fp"{directory}/sources.lock.json"
  for member in ["\"a\": 1, \"a\": 2", "\"a\": 18446744073709551616"] {
    path.write("{" + member + "}")
    match locks.load_sources(path) {
      Err(locks.LockError.Invalid {reason}) => assert reason.starts_with("invalid JSON: "), reason
      else => fail f"{member} was accepted"
    }
  }
}

test test_fetch_downloads_verifies_and_publishes { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-fetch")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-fetch-server", files: {a: payload()?},
                          urls: {[f"{base}/a"]: reply("body", file: "a")})?
  let destination = fp"{directory}/nested/inputs/tarball.tar.xz"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let item = sample("tarball", urls: [f"{base}/a"])
    assert locks.fetch_input_with(item, destination, scripted)? == destination
    assert destination.read_bytes()? == payload()?
    assert child_names(destination.parent())? == ["tarball.tar.xz"]
    assert attempt_lines(server_dir)? == [f"{base}/a"]
  }?
}

test test_fetch_tries_urls_in_order_and_stops_at_the_first_good_one { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-order")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-order-server", files: {bad: bytes.from_text("x").repeat(2300)?, good: payload()?, unused: payload()?},
    urls: {[f"{base}/bad"]: reply("body", file: "bad"), [f"{base}/good"]: reply("body", file: "good"),
           [f"{base}/unused"]: reply("body", file: "unused")})?
  let destination = fp"{directory}/out"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let item = sample("tarball", urls: [f"{base}/missing", f"{base}/bad", f"{base}/good", f"{base}/unused"])
    let _ = locks.fetch_input_with(item, destination, scripted)?
  }?
  assert attempt_lines(server_dir)? == [f"{base}/missing", f"{base}/bad", f"{base}/good"]
  assert destination.read_bytes()? == payload()?
}

test test_fetch_failure_lists_every_url_and_leaves_nothing_behind { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-failure")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-failure-server",
    files: {short: payload()?.slice(0, 2299), long: bytes.concat([payload()?, bytes.from_text("!")]),
            wrong: bytes.from_text("y").repeat(2300)?},
    urls: {[f"{base}/short"]: reply("body", file: "short"), [f"{base}/long"]: reply("body", file: "long"),
           [f"{base}/wrong"]: reply("body", file: "wrong")})?
  let destination = fp"{directory}/out/tarball"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let item = sample("tarball", urls: [f"{base}/missing", f"{base}/short", f"{base}/long", f"{base}/wrong"])
    match locks.fetch_input_with(item, destination, scripted) {
      Err(locks.FetchError.Unserved {message}) => {
        let incidents = message.split(": no URL served the pinned bytes: ")[1].split("; ")
        assert incidents == [
          f"tarball: {base}/missing: HTTP Error 404 Not Found",
          f"tarball: {base}/short served 2299 bytes, pinned 2300",
          f"tarball: {base}/long served more than the pinned 2300 bytes",
          f"tarball: {base}/wrong served sha256 {WRONG_DIGEST}, pinned {DIGEST}",
        ], incidents.join(" | ")
      }
      else => fail "a failed fetch succeeded"
    }
  }?
  assert child_names(destination.parent())? == []
}

test test_fetch_reports_standard_status_for_custom_http_reason { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-status")?
  let base = "https://tarball.test"
  for item in [{code: 404, status: "404 Not Found"}, {code: 599, status: "599"}] {
    let server_dir = server(ctx, name: f"locks-status-{item.code}", files: {},
                            urls: {[f"{base}/missing"]: reply("status", status: item.code)})?
    let destination = fp"{directory}/out-{item.code}"
    env ({LOCK_FIXTURE: server_dir.display()}) {
      let input = sample("tarball", urls: [f"{base}/missing"])
      match locks.fetch_input_with(input, destination, scripted) {
        Err(locks.FetchError.Unserved {message}) => assert message == f"tarball: no URL served the pinned bytes: tarball: {base}/missing: HTTP Error {item.status}", message
        else => fail "missing URL succeeded"
      }
    }?
    assert ! destination.exists()?
  }
}

test test_fetch_without_a_pinned_size_still_checks_the_digest { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-nosize")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-nosize-server",
    files: {a: payload()?, b: bytes.concat([payload()?, bytes.from_text("tampered")])},
    urls: {[f"{base}/a"]: reply("body", file: "a"), [f"{base}/b"]: reply("body", file: "b")})?
  let destination = fp"{directory}/out"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let _ = locks.fetch_input_with(sample("tarball", size: null, urls: [f"{base}/a"]), destination, scripted)?
    assert destination.read_bytes()? == payload()?
    match locks.fetch_input_with(sample("tarball", size: null, urls: [f"{base}/b"]), fp"{directory}/other", scripted) {
      Err(locks.FetchError.Unserved {message}) => assert "served sha256" in message, message
      else => fail "a tampered response was accepted"
    }
  }?
}

test test_fetch_skips_the_network_when_the_destination_already_verifies { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-skip")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-skip-server", files: {}, urls: {})?
  let destination = fp"{directory}/out"
  destination.write(payload()?)
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let _ = locks.fetch_input_with(sample("tarball", urls: [f"{base}/a"]), destination, scripted)?
  }?
  assert attempt_lines(server_dir)? == []
}

test test_fetch_replaces_a_corrupt_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-replace")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-replace-server", files: {a: payload()?},
                          urls: {[f"{base}/a"]: reply("body", file: "a")})?
  let destination = fp"{directory}/out"
  destination.write(bytes.from_text("corrupt"))
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let _ = locks.fetch_input_with(sample("tarball", urls: [f"{base}/a"]), destination, scripted)?
  }?
  assert destination.read_bytes()? == payload()?
}

test test_failed_fetch_leaves_the_previous_file_and_no_scratch_files { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-preserve")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-preserve-server", files: {}, urls: {})?
  let destination = fp"{directory}/out"
  destination.write(bytes.from_text("old"))
  env ({LOCK_FIXTURE: server_dir.display()}) {
    match locks.fetch_input_with(sample("tarball", urls: [f"{base}/missing"]), destination, scripted) {
      Err(locks.FetchError.Unserved) => {}
      else => fail "a missing URL succeeded"
    }
  }?
  assert destination.read_text()? == "old"
  assert child_names(directory)? == ["out"]
}

test test_fetch_refuses_to_replace_a_symlink { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-symlink")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-symlink-server", files: {a: payload()?},
                          urls: {[f"{base}/a"]: reply("body", file: "a")})?
  let target = fp"{directory}/target"
  target.write(bytes.from_text("precious"))
  let destination = fp"{directory}/out"
  fs.symlink(target, destination)?
  env ({LOCK_FIXTURE: server_dir.display()}) {
    match locks.fetch_input_with(sample("tarball", urls: [f"{base}/a"]), destination, scripted) {
      Err(locks.FetchError.Unserved {message}) => assert "symlink" in message, message
      else => fail "a symlink was replaced"
    }
  }?
  assert target.read_text()? == "precious"
  assert attempt_lines(server_dir)? == []
}

test test_unreachable_origin_is_a_fetch_error { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-unreachable")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-unreachable-server", files: {},
                          urls: {[f"{base}/x"]: reply("offline", message: "connection refused")})?
  env ({LOCK_FIXTURE: server_dir.display()}) {
    match locks.fetch_input_with(sample("x", size: 1, urls: [f"{base}/x"]), fp"{directory}/out", scripted) {
      Err(locks.FetchError.Unserved {message}) => assert "no URL served the pinned bytes" in message, message
      else => fail "an unreachable origin succeeded"
    }
  }?
}

test test_bad_redirect_falls_back_to_verified_mirror { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-redirect")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-redirect-server", files: {good: payload()?},
    urls: {[f"{base}/bad"]: reply("redirect", message: "Invalid IPv6 URL"), [f"{base}/good"]: reply("body", file: "good")})?
  let destination = fp"{directory}/out"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let _ = locks.fetch_input_with(sample("tarball", urls: [f"{base}/bad", f"{base}/good"]), destination, scripted)?
  }?
  assert attempt_lines(server_dir)? == [f"{base}/bad", f"{base}/good"]
  assert destination.read_bytes()? == payload()?
  assert child_names(directory)? == ["out"]
}

test test_all_bad_redirects_preserve_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-bad-redirect")?
  let base = "https://tarball.test"
  let server_dir = server(ctx, name: "locks-bad-redirect-server", files: {},
    urls: {[f"{base}/bad"]: reply("redirect", message: "Invalid IPv6 URL"),
           [f"{base}/also-bad"]: reply("redirect", message: "Invalid IPv6 URL")})?
  let destination = fp"{directory}/out"
  destination.write(bytes.from_text("old"))
  env ({LOCK_FIXTURE: server_dir.display()}) {
    match locks.fetch_input_with(sample("tarball", urls: [f"{base}/bad", f"{base}/also-bad"]), destination, scripted) {
      Err(locks.FetchError.Unserved {message}) => {
        assert "/bad" in message and "/also-bad" in message, message
      }
      else => fail "bad redirects succeeded"
    }
  }?
  assert attempt_lines(server_dir)? == [f"{base}/bad", f"{base}/also-bad"]
  assert destination.read_text()? == "old"
  assert child_names(directory)? == ["out"]
}

test test_a_retired_alpine_apk_falls_back_to_the_artifact_mirror_by_digest { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-apk")?
  let mirror = "https://mirror.test/"
  let retired_url = "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk"
  let server_dir = server(ctx, name: "locks-apk-server", files: {payload: payload()?},
    urls: {[f"{mirror}sha256-{DIGEST}.apk"]: reply("body", file: "payload")})?
  let destination = fp"{directory}/musl.apk"
  env ({LOCK_FIXTURE: server_dir.display()}) {
    let retired = sample("musl", urls: [retired_url])
    let _ = locks.fetch_input_with(retired, destination, scripted, mirror: mirror)?
    assert destination.read_bytes()? == payload()?
    assert attempt_lines(server_dir)? == [retired_url, f"{mirror}sha256-{DIGEST}.apk"]
    let base = "https://tarball.test"
    let tarball_dir = server(ctx, name: "locks-apk-tarball", files: {}, urls: {})?
    env ({LOCK_FIXTURE: tarball_dir.display()}) {
      match locks.fetch_input_with(sample("tarball", urls: [f"{base}/missing"]), fp"{directory}/tarball", scripted, mirror: mirror) {
        Err(locks.FetchError.Unserved {message}) => assert "mirror" not in message, message
        else => fail "a missing tarball succeeded"
      }
    }?
  }?
}

test test_only_alpine_cdn_apks_fall_back_and_the_mirror_is_tried_once { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-apk-only")?
  let mirror = "https://mirror.test/"
  let cases = [
    {urls: ["https://example.test/alpine/musl-1.2.6-r0.apk"], mirror_attempts: 0},
    {urls: ["https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/APKINDEX.tar.gz"], mirror_attempts: 0},
    {urls: ["https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk",
            f"https://mirror.test/sha256-{DIGEST}.apk"], mirror_attempts: 1},
  ]
  var index = 0
  for item in cases {
    let server_dir = server(ctx, name: f"locks-apk-only-{index}", files: {}, urls: {})?
    env ({LOCK_FIXTURE: server_dir.display()}) {
      let pinned = sample("musl", urls: item.urls)
      match locks.fetch_input_with(pinned, fp"{directory}/musl-{index}.apk", scripted, mirror: mirror) {
        Err(locks.FetchError.Unserved) => {}
        else => fail "offline alpine input succeeded"
      }
    }?
    let attempted = attempt_lines(server_dir)?
    let mirrored = [url for url in attempted if url.starts_with(mirror)].len()
    assert mirrored == item.mirror_attempts, f"{index}: {mirrored}"
    assert attempted[0..item.urls.len()] == item.urls, f"{index}: {attempted.join(" ")}"
    index += 1
  }
}

test test_fetch_large_input_sends_buildlib_user_agent { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-http-large")?
  let body = bytes.from_text("abcde").repeat(300000)?
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let digest = hash.sha256(body).hex()
  let url = f"http://127.0.0.1:{port}/large"
  let script = fp"{directory}/fetch.xsh"
  script.write("""use locks
let item = locks.Input(name: "large", version: "1", sha256: args[3], size: args[2].parse_int()?, urls: [args[0]], role: null, target: null, license: null, purpose: null, extra: {})
let destination = Path(args[1])
let path = locks.fetch_input(item, destination)?
assert path == destination
""")
  let destination = fp"{directory}/large"
  let out = fp"{directory}/out"
  let err = fp"{directory}/err"
  let handle = spawn process.command_argv(ctx.xsh_bin,
    [ctx.xsh_bin.display(), script.display(), url, destination.display(), f"{body.len()}", digest],
    cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: directory.display()},
    stdout: out, stderr: err, stdin: p"/dev/null")?
  let conn = match listener.accept(timeout: 10s) {
    Ok(value) => value,
    Err(failure) => {
      let status = wait handle?
      return test.fail(f"fetch did not connect: {failure.message}; child {status.shell_code()?}: {err.read_text()?}")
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
  let header = f"HTTP/1.1 200 OK\r\nContent-Length: {body.len()}\r\nConnection: close\r\n\r\n"
  conn.send(bytes.from_text(header))?
  var offset = 0
  while offset < body.len() {
    let end = if offset + 65536 < body.len() { offset + 65536 } else { body.len() }
    conn.send(body.slice(offset, end - offset))?
    offset = end
  }
  conn.shutdown(how: .Write)?
  conn.close()?
  listener.close()?
  let status = wait handle?
  assert status.shell_code()? == 0, f"{status.shell_code()?}: {err.read_text()?}"
  assert destination.read_bytes()? == body
  let text = request.utf8() ?? ""
  assert "GET /large HTTP/1.1" in text, text
  assert "User-Agent: laputa-buildlib/0.1" in text, text
}

test test_download_reports_real_http_failures { |ctx|
  let directory = test.temp_dir(ctx, name: "locks-http-errors")?
  let script = fp"{directory}/download.xsh"
  script.write("""use locks
let url = args[0]
let limit = if args[1] == "none" { null } else { args[1].parse_int()? }
let destination = Path(args[2])
match locks.download(url, limit, destination, 15s) {
  Ok(_) => print "ok"
  Err(NetError.Status {message, status}) => print f"status {status ?? -1} {message}"
  Err(NetError.Redirect {message}) => print f"redirect {message}"
  Err(NetError.Other {message}) => print f"other {message}"
  Err(failure) => print f"error {failure.message}"
}
""")
  let oversized = bytes.from_text("0123456789X")
  let cases: List[DownloadCase] = [
    DownloadCase(path: "/404", limit: null,
      response: bytes.from_text("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found"),
      expected: "status 404 HTTP status 404 Not Found"),
    DownloadCase(path: "/599", limit: null,
      response: bytes.from_text("HTTP/1.1 599 Unassigned\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
      expected: "status 599 HTTP status 599 Unassigned"),
    DownloadCase(path: "/big", limit: 10,
      response: bytes.concat([bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n"), oversized]),
      expected: "other response body exceeds 10 bytes"),
    DownloadCase(path: "/redirect", limit: null,
      response: bytes.from_text("HTTP/1.1 302 Found\r\nLocation: https://[broken\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
      expected: "other invalid IPv6 host"),
  ]
  var index = 0
  for item in cases {
    let listener = net.listen("127.0.0.1", 0)?
    let url = f"http://127.0.0.1:{listener.port}{item.path}"
    let destination = fp"{directory}/dest-{index}"
    let out = fp"{directory}/out-{index}"
    let err = fp"{directory}/err-{index}"
    let limit = if let bound = item.limit { f"{bound}" } else { "none" }
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script.display(), url, limit, destination.display()],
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
