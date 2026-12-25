use archives
use crates
use locks
use safe_extract

const CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
const FLEET = "sparse+https://crates.17166969.xyz/current/registry/"

type Packed = {crate: crates.Crate, archive: Path}

proc packed(directory: Path, name: Str, members: List[archives.Member], source: Str = CRATES_IO) -> Result[Packed, Error] {
  let archive = archives.write_tar(directory / f"{name}.tar.gz", members)?
  let sha256 = hash.digest_file(archive, "sha256")?.hex()
  Ok(Packed(crate: crates.Crate(name:, version: "1.0.0", source:, sha256:), archive:))
}

proc library(name: Str) -> List[archives.Member] {
  [
    archives.file(f"{name}-1.0.0/Cargo.toml", bytes.from_text("[package]\n")),
    archives.file(f"{name}-1.0.0/src/lib.rs", bytes.from_text(f"// {name}\n")),
  ]
}

# Serves CRATES_DIR/<last part of the URL that names a file>, and records every URL.
proc served(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  let _ = timeout
  let directory = Path(env.get("CRATES_DIR")?)
  (directory / "requests" / hash.sha256(bytes.from_text(url)).hex()).write(url)
  let body = directory / hash.sha256(bytes.from_text(url)).hex()
  if !body.exists()? { return Err(NetError.Status(message: "HTTP Error 404", status: 404)) }
  let size = fs.stat(body, follow_symlinks: true)?.size
  if let bound = limit {
    if size > bound { return Err(NetError.Other(message: f"response body exceeds {bound} bytes", status: null)) }
  }
  let _ = fs.copy_file(body, dest)?
  Ok()
}

proc site(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name:)?
  (directory / "requests").mkdir()?
  Ok(directory)
}

proc serve(directory: Path, url: Str, body: Path) -> Result[Unit, Error] {
  let _ = fs.copy_file(body, directory / hash.sha256(bytes.from_text(url)).hex())?
  Ok()
}

proc requests(directory: Path) -> Result[List[Str], Error] {
  Ok([entry.path.read_text()? for entry in fs.children(directory / "requests")?] |> sort |> collect())
}

pure blob(crate: crates.Crate) -> Str {
  f"https://crates-blobs.17166969.xyz/blobs/{crate.sha256}.crate"
}

pure upstream(crate: crates.Crate) -> Str {
  f"https://static.crates.io/crates/{crate.name}/{crate.version}/download"
}

proc fetched(directory: Path, wanted: List[crates.Crate], offline: Bool = false) -> Result[Map[Path], Error] {
  env ({CRATES_DIR: directory.display()}) {
    crates.unpacked_with(wanted, directory / "cache", served, offline:)?
  }
}

# Puts the archive where a finished download leaves it.
proc seeded(cache: Path, packed: Packed) -> Result[Unit, Error] {
  (cache / packed.crate.sha256).mkdir(parents: true)?
  let _ = fs.copy_file(packed.archive, cache / packed.crate.sha256 / "crate")?
  Ok()
}

proc names(directory: Path) -> Result[List[Str], Error] {
  Ok([entry.name for entry in fs.children(directory)?] |> sort |> collect())
}

proc refusal(outcome: Result[Map[Path], Error]) -> Result[Str, Error] {
  match outcome {
    Err(crates.CrateError.Unavailable {message}) => Ok(message)
    Err(crates.CrateError.Unsupported {message}) => Ok(f"unsupported: {message}")
    Err(failure) => Err(failure)
    Ok(_) => Err(error.failure("the crate was accepted"))
  }
}

test test_crates_are_fetched_by_checksum_and_unpacked_once { |ctx|
  let here = site(ctx, "crates-fetch")?
  let public = packed(here, "public", library("public"))?
  let fleet = packed(here, "fleet", library("fleet"), source: FLEET)?
  serve(here, blob(fleet.crate), fleet.archive)?
  serve(here, upstream(public.crate), public.archive)?
  let wanted = [public.crate, fleet.crate]
  let found = fetched(here, wanted)?
  let root = found.get(public.crate.sha256)?
  assert root == here / "cache" / public.crate.sha256 / "public-1.0.0"
  assert (root / "src/lib.rs").read_text()? == "// public\n"
  assert (found.get(fleet.crate.sha256)? / "src/lib.rs").read_text()? == "// fleet\n"
  assert names(root.parent())? == ["crate", "public-1.0.0"]
  assert requests(here)? == ([blob(public.crate), blob(fleet.crate), upstream(public.crate)] |> sort |> collect())
  for entry in fs.children(here / "requests")? { entry.path.remove()? }
  assert fetched(here, wanted)? == found
  assert fetched(here, wanted, offline: true)? == found
  assert requests(here)? == []
}

test test_a_fleet_crate_is_never_asked_from_crates_io { |ctx|
  let here = site(ctx, "crates-fleet")?
  let fleet = packed(here, "fleet", library("fleet"), source: FLEET)?
  serve(here, upstream(fleet.crate), fleet.archive)?
  let message = refusal(fetched(here, [fleet.crate]))?
  assert "404" in message, message
  assert requests(here)? == [blob(fleet.crate)]
}

test test_a_wrong_checksum_leaves_nothing_in_the_cache { |ctx|
  let here = site(ctx, "crates-mismatch")?
  let good = packed(here, "good", library("good"))?
  let bad = packed(here, "bad", library("bad"))?
  serve(here, blob(good.crate), bad.archive)?
  let message = refusal(fetched(here, [good.crate]))?
  assert "served sha256" in message, message
  assert names(here / "cache" / good.crate.sha256)? == []
}

test test_every_crate_at_fault_is_named { |ctx|
  let here = site(ctx, "crates-faults")?
  let one = packed(here, "one", library("one"))?.crate
  let two = packed(here, "two", library("two"))?.crate
  let cached = packed(here, "cached", library("cached"))?
  seeded(here / "cache", cached)?
  let message = refusal(fetched(here, [one, cached.crate, two], offline: true))?
  assert message == "not in the cache: one 1.0.0, two 1.0.0", message
  assert requests(here)? == []
  let online = refusal(fetched(here, [one, two]))?
  assert "one 1.0.0: crate: no URL" in online and "two 1.0.0: crate: no URL" in online, online
  let git = "git+https://github.com/laputa-systems/fz?rev=1#1"
  let refused = refusal(fetched(here, [
    crates.Crate(name: "fz", version: "0.1.0", source: git, sha256: ""),
    crates.Crate(name: "bare", version: "1.0.0", source: CRATES_IO, sha256: ""),
    crates.Crate(name: "../up", version: "1.0.0", source: CRATES_IO, sha256: one.sha256),
    crates.Crate(name: "up", version: "../1", source: CRATES_IO, sha256: one.sha256),
  ]))?
  assert refused == "unsupported: fz 0.1.0: unsupported source " + git + "; bare 1.0.0: no SHA-256 checksum; " +
    "../up 1.0.0: not a crate name and version; up ../1: not a crate name and version", refused
}

test test_an_archive_must_be_the_one_directory_of_the_crate { |ctx|
  let here = site(ctx, "crates-shape")?
  let text = bytes.from_text("x")
  let cases = [
    packed(here, "other", library("another"))?,
    packed(here, "extra", library("extra") + [archives.file("Cargo.toml", text)])?,
    packed(here, "flat", [archives.file("flat-1.0.0", text)])?,
  ]
  for case in cases {
    seeded(here / "cache", case)?
    let message = refusal(fetched(here, [case.crate], offline: true))?
    assert "the archive is not one directory" in message, message
    assert names(here / "cache" / case.crate.sha256)? == ["crate"]
  }
  let escaping = packed(here, "escaping", library("escaping") + [archives.file("../escaped", text)])?
  seeded(here / "cache", escaping)?
  let message = refusal(fetched(here, [escaping.crate], offline: true))?
  assert "unsafe archive member path" in message, message
  assert names(here / "cache" / escaping.crate.sha256)? == ["crate"]
}

test test_a_download_over_the_limit_is_refused { |ctx|
  let here = site(ctx, "crates-download-limit")?
  let crate = packed(here, "large", library("large"))?.crate
  let body = here / "large"
  let chunk = bytes.zero(1048576)?
  body.write(bytes.concat([chunk for _ in range(crates.DOWNLOAD_LIMIT / 1048576)] + [bytes.zero(1)?]))?
  serve(here, blob(crate), body)?
  let message = refusal(fetched(here, [crate]))?
  assert f"response body exceeds {crates.DOWNLOAD_LIMIT} bytes" in message, message
  assert names(here / "cache" / crate.sha256)? == []
}

proc compressed(directory: Path, name: Str, data: Bytes) -> Result[Bytes, Error] {
  let raw = directory / f"{name}.raw"
  raw.write(data)
  archive.compress(raw, directory / f"{name}.gz", format: .Gzip)?
  Ok((directory / f"{name}.gz").read_bytes()?)
}

proc bomb(directory: Path, name: Str, data: Bytes) -> Result[Packed, Error] {
  let file = directory / f"{name}.crate"
  file.write(data)
  let sha256 = hash.sha256(data).hex()
  Ok(Packed(crate: crates.Crate(name:, version: "1.0.0", source: CRATES_IO, sha256:), archive: file))
}

test test_an_archive_that_unpacks_to_too_much_is_refused { |ctx|
  let here = site(ctx, "crates-unpack-limit")?
  let megabyte = compressed(here, "zeros", bytes.zero(1048576)?)?
  let count = crates.UNPACKED_LIMIT / 1048576
  let header = archives.tar_bytes([archives.file("zeros-1.0.0/data", bytes.from_text(""))])?.slice(0, 512)
  let blank = bytes.concat([header.slice(0, 124), bytes.from_text("04000000000"), bytes.zero(1)?,
                            header.slice(136, 12), bytes.from_text("        "), header.slice(156)])
  var sum = 0
  for index in range(blank.len()) { sum += blank.byte_at(index) ?? 0 }
  var digits = ""
  for _ in range(6) {
    digits = f"{sum % 8}{digits}"
    sum = sum / 8
  }
  let sized = bytes.concat([blank.slice(0, 148), bytes.from_text(digits), bytes.from_ints([0, 32])?, blank.slice(156)])
  let zeros = bomb(here, "zeros", bytes.concat([compressed(here, "header", sized)?, megabyte.repeat(count)?,
                                                compressed(here, "end", bytes.zero(1024)?)?]))?
  let entry = archives.tar_bytes([archives.directory("many-1.0.0/")])?.slice(0, 512)
  let many = bomb(here, "many", compressed(here, "many", bytes.concat([entry.repeat(crates.MEMBER_LIMIT + 1)?,
                                                                       bytes.zero(1024)?]))?)?
  for case in [zeros, many] {
    seeded(here / "cache", case)?
    let message = refusal(fetched(here, [case.crate], offline: true))?
    assert "Limit: " in message, message
    assert names(here / "cache" / case.crate.sha256)? == ["crate"]
  }
}

const UNPACK = r"""use crates

cli main(cache: Path, name: Str, sha256: Str) {
  let source = "registry+https://github.com/rust-lang/crates.io-index"
  let found = crates.unpacked([crates.Crate(name:, version: "1.0.0", source:, sha256:)], cache, offline: true)?
  let root = found.get(sha256)?
  print f"{root}"
}
"""
const RENAME = "  match (staging / destination.name()).rename(to: destination) {"
const REPLAY = "  replay(source, staging, absolute, members)\n}"

# A process that unpacks one crate with `inserted` put before `line` of `module`.
proc started(ctx: TestContext, here: Path, id: Str, crate: crates.Crate, module: Str, line: Str,
             inserted: Str) -> Result[ProcessHandle, Error] {
  let directory = here / f"process-{id}"
  directory.mkdir()?
  (directory / "unpack.xsh").write(UNPACK)
  let text = (ctx.core_dir / module).read_text()?
  assert text.split(line).len() == 2, f"{module} does not have the line once: {line}"
  let _ = fs.copy_file(ctx.core_dir / "crates.xsh", directory / "crates.xsh")?
  (directory / module).write(text.replace(line, with: inserted + "\n" + line))
  let handle = spawn process.command_argv(ctx.xsh_bin,
    [ctx.xsh_bin.display(), (directory / "unpack.xsh").display(), (here / "cache").display(), crate.name, crate.sha256],
    cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: directory.display()},
    stdout: directory / "out", stderr: directory / "err", stdin: p"/dev/null")?
  Ok(handle)
}

test test_two_processes_that_unpack_one_crate_both_succeed { |ctx|
  let here = site(ctx, "crates-race")?
  let shared = packed(here, "shared", library("shared"))?
  seeded(here / "cache", shared)?
  let wait_here = r"""  (p"ready").write("")
  for _ in range(4000) {
    break when (p"../go").exists()?
    time.sleep(5ms)?
  }"""
  let first = started(ctx, here, "1", shared.crate, "crates.xsh", RENAME, wait_here)?
  let second = started(ctx, here, "2", shared.crate, "crates.xsh", RENAME, wait_here)?
  var waited = 0
  while !((here / "process-1/ready").exists()? and (here / "process-2/ready").exists()?) {
    waited += 1
    assert waited < 2000, "a process did not finish unpacking"
    time.sleep(5ms)?
  }
  let home = here / "cache" / shared.crate.sha256
  assert !(home / "shared-1.0.0").exists()?
  (here / "go").write("")
  for id, handle in [first, second] {
    let status = wait handle?
    let directory = here / f"process-{id + 1}"
    assert status.shell_code()? == 0, (directory / "err").read_text()?
    assert (directory / "out").read_text()? == f"{home}/shared-1.0.0\n"
  }
  assert names(home)? == ["crate", "shared-1.0.0"]
  assert (home / "shared-1.0.0/src/lib.rs").read_text()? == "// shared\n"
}

test test_a_process_killed_while_it_unpacks_leaves_no_crate { |ctx|
  let here = site(ctx, "crates-killed")?
  let kill = r"""  process.kill(process.current_pid()?, signal: "KILL")?"""
  for module in ["safe_extract.xsh", "crates.xsh"] {
    let line = if module == "crates.xsh" { RENAME } else { REPLAY }
    let name = module.split(".")[0]
    let part = packed(here, name, library(name))?
    seeded(here / "cache", part)?
    let home = here / "cache" / part.crate.sha256
    let handle = started(ctx, here, name, part.crate, module, line, kill)?
    let status = wait handle?
    assert status.shell_code()? == 137, (here / f"process-{name}/err").read_text()?
    let left = names(home)?
    assert left.len() > 1 and f"{name}-1.0.0" not in left, left.join(" ")
    let found = fetched(here, [part.crate], offline: true)?
    assert (found.get(part.crate.sha256)? / "src/lib.rs").read_text()? == f"// {name}\n"
    assert requests(here)? == []
  }
}
