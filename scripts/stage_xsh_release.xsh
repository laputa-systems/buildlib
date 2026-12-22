##! Prepare release assets and consumer pins locally from one Git commit.

error StageError = Invalid(message: Str)

proc fail(message: Str) -> Result[Unit, Error] {
  Err(StageError.Invalid(message:))
}

proc absolute(path: Path) -> Bool {
  path.display().starts_with("/")
}

proc stage(arguments: List[Str]) -> Result[Unit, Error] {
  if arguments.len() != 2 {
    return fail("expected SOURCE_REVISION OUTPUT_DIRECTORY")
  }
  let revision = arguments[0]
  let out = Path(arguments[1])
  if !regex.compile("^[0-9a-f]{40}$")?.matches(revision) {
    return fail("source revision must be a full commit SHA")
  }
  if !absolute(out) {
    return fail("output must be an absolute path")
  }
  if (out.is_symlink() ?? false) or (out.exists() ?? false) {
    return fail(f"output already exists: {out}")
  }
  let script = process.script_path()?.resolve()? 
  let root = script.parent().parent()
  let verified = run.capture --text git -C $root rev-parse --verify (revision + "^{commit}")
  if verified.stdout.trim() != revision {
    return fail("source commit is unavailable")
  }
  out.parent().mkdir(parents: true)?
  let temp_root = fs.tempdir_in(out.parent())?
  defer temp_root.close()?
  let temp = temp_root.host_path()?
  let source = fp"{temp}/source"
  let stage = fp"{temp}/stage"
  source.mkdir()?
  fp"{stage}/assets".mkdir(parents: true)?
  let source_tar = fp"{temp}/source.tar"
  let archived = run.capture --text git -C $root archive --format=tar --output=$source_tar $revision scripts/package_xsh.xsh src/buildlib/xsh bootstrap/xsh-runtime.lock
  if !archived.status.ok {
    return fail(f"git archive failed: {archived.stderr.trim()}")
  }
  archive.extract(source_tar, source, .Tar, links: .Contained)?
  let tag = f"release-{revision}"
  let url = f"https://github.com/laputa-systems/buildlib/releases/download/{tag}/buildlib-xsh.zip"
  let zip = fp"{stage}/assets/buildlib-xsh.zip"
  let exe = applet.current_exe()?
  let packaged = run.capture --text $exe f"{source}/scripts/package_xsh.xsh" -- --url $url $zip
  if !packaged.status.ok {
    return fail(f"packaging failed: {packaged.stderr.trim()}")
  }
  let runtime_lock = fp"{source}/bootstrap/xsh-runtime.lock".read_text()?
  let library_lock = fp"{stage}/xsh-library.lock"
  library_lock.write(runtime_lock + packaged.stdout, mode: 0o644)?
  let zip_data = zip.read_bytes()?
  let archive_sum = hash.sha256(zip_data).hex()
  let archive_size = zip_data.len()
  fp"{stage}/assets/SHA256SUMS".write(f"{archive_sum}  buildlib-xsh.zip\n", mode: 0o644)?
  let lock_sum = hash.sha256(library_lock.read_bytes()?).hex()
  let receipt = f"state staged-only\nsource_revision {revision}\nrelease_tag {tag}\n" +
    f"archive_url {url}\narchive_bytes {archive_size}\narchive_sha256 {archive_sum}\n" +
    f"library_lock_sha256 {lock_sum}\n"
  fp"{stage}/promotion-receipt.txt".write(receipt, mode: 0o644)?
  fs.rename_noreplace(stage, out)?
  Ok()
}

match stage(args) {
  Ok(_) => {}
  Err(StageError.Invalid {message}) => {
    eprint f"stage_xsh_release: {message}"
    exit 1
  }
  Err(failure) => {
    eprint f"stage_xsh_release: {failure.message}"
    exit 1
  }
}
