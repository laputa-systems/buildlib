use release_assets
use targets

proc document(text: Str) -> Result[Map[Any], Error] {
  Ok(json.decode(text)?.require(Map[Any])?)
}

proc named(kind: Str, product: Str, version: Str, target: Str) -> Result[Any, Error] {
  if kind == "archive_name" {
    Ok(release_assets.archive_name(product, version, target)?)
  } else {
    Ok(release_assets.manifest_name(product, version, target)?)
  }
}

proc built(text: Str) -> Result[Any, Error] {
  let given = document(text)?
  let manifest = release_assets.build_manifest(
    given.get("product")?.require(Str)?,
    given.get("version")?.require(Str)?,
    given.get("target")?.require(Str)?,
    given.get("source_revision")?.require(Str)?,
    given.get("sources_lock_sha256")?.require(Str)?,
    given.get("extra")?.require(Map[Any])?,
  )?
  Ok(release_assets.manifest_text(manifest)?)
}

proc written(directory: Path, text: Str) -> Result[Any, Error] {
  Ok(release_assets.write_manifest(directory, document(text)?)?.display())
}

proc archived(source: Path, destination: Path, text: Str) -> Result[Any, Error] {
  let given = document(text)?
  let mtime = given.get("mtime")?.require(Int)?
  let prefix = match given.get("prefix")? {
    text is Str => release_assets.create_archive(source, destination, mtime, prefix: text)?
    else => release_assets.create_archive(source, destination, mtime)?
  }
  Ok(prefix.display())
}

proc summed(directory: Path) -> Result[Any, Error] {
  Ok(release_assets.write_sha256sums(directory)?.display())
}

proc verified(directory: Path) -> Result[Any, Error] {
  release_assets.verify_sha256sums(directory)?
  Ok(null)
}

let outcome: Result[Any, Error] = match args[0] {
  "archive_name" | "manifest_name" => named(args[0], args[1], args[2], args[3])
  "build_manifest" => built(args[1])
  "write_manifest" => written(Path(args[1]), args[2])
  "create_archive" => archived(Path(args[1]), Path(args[2]), args[3])
  "write_sha256sums" => summed(Path(args[1]))
  "verify_sha256sums" => verified(Path(args[1]))
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(release_assets.ReleaseError.Invalid {message}) => { print json.encode({release_error: message})? }
  Err(targets.TargetError.Unsupported {message}) => { print json.encode({unsupported: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}
