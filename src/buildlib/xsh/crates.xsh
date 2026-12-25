##! Fetches the crates that a Cargo.lock names and unpacks them, without Cargo.
##!
##! A crate is known by the SHA-256 in the lockfile, so no registry index is read. It is kept in the cache as
##! `SHA256/crate` and `SHA256/NAME-VERSION/`. That directory appears whole or not at all and is not hashed
##! again. Processes may share a cache.

use hashing
use locks
use safe_extract

## The most bytes of one downloaded crate. A Cargo.lock records no size.
export const DOWNLOAD_LIMIT = 67108864

## The most bytes that one crate may unpack to, tar headers included. Cargo's limit is the same.
export const UNPACKED_LIMIT = 536870912

## The most files and directories in one crate.
export const MEMBER_LIMIT = 65536

const CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
const FLEET_REGISTRY = "sparse+https://crates.17166969.xyz/current/registry/"
const FLEET_BLOBS = "https://crates-blobs.17166969.xyz/blobs"

## Crates that cannot be fetched by checksum, or that no source served. The message names each of them.
export error CrateError = Unsupported | Unavailable

## One package as Cargo.lock records it. `sha256` is its checksum, or empty when the lockfile has none.
export type Crate = {name: Str, version: Str, source: Str, sha256: Str}

pure shown(crate: Crate) -> Str {
  f"{crate.name} {crate.version}"
}

pure urls(crate: Crate) -> List[Str] {
  let blob = f"{FLEET_BLOBS}/{crate.sha256}.crate"
  if crate.source == CRATES_IO {
    [blob, f"https://static.crates.io/crates/{crate.name}/{crate.version}/download"]
  } else if crate.source == FLEET_REGISTRY {
    [blob]
  } else {
    []
  }
}

# The name and version become a directory name and part of a URL.
pure problem(crate: Crate) -> Str? {
  if !rx"^[A-Za-z0-9_-]+$".matches(crate.name) or !rx"^[0-9][0-9A-Za-z.+-]*$".matches(crate.version) {
    "not a crate name and version"
  } else if urls(crate).is_empty() {
    f"unsupported source {crate.source}"
  } else if !hashing.is_sha256(crate.sha256) {
    "no SHA-256 checksum"
  } else {
    null
  }
}

pure home(cache: Path, crate: Crate) -> Path {
  cache / crate.sha256
}

pure tree(cache: Path, crate: Crate) -> Path {
  home(cache, crate) / f"{crate.name}-{crate.version}"
}

pure pinned(crate: Crate) -> locks.Input {
  locks.Input(name: "crate", version: crate.version, sha256: crate.sha256, urls: urls(crate), size: null, role: null,
              target: null, license: null, purpose: null, extra: {})
}

proc unpack(crate: Crate, cache: Path) -> Result[Unit, Error] {
  let destination = tree(cache, crate)
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..16]
  let staging = home(cache, crate) / f".unpack-{nonce}"
  defer staging.remove(missing_ok: true)
  safe_extract.extract(home(cache, crate) / "crate", staging,
                       limits: safe_extract.Limits(output: UNPACKED_LIMIT, members: MEMBER_LIMIT))?
  let found = fs.children(staging)? |> collect()
  if [entry.name for entry in found if entry.kind == "dir"] != [destination.name()] or found.len() != 1 {
    return Err(CrateError.Unavailable(f"the archive is not one directory {destination.name()}"))
  }
  match (staging / destination.name()).rename(to: destination) {
    Ok(_) => Ok()
    # Another process unpacked the same bytes first.
    Err(failure) => if destination.is_dir() ?? false { Ok() } else { Err(failure) }
  }
}

proc add(crate: Crate, cache: Path, fetch: locks.Download) -> Result[Unit, Error] {
  let _ = locks.fetch_input_with(pinned(crate), home(cache, crate) / "crate", fetch, unsized: DOWNLOAD_LIMIT)?
  unpack(crate, cache)
}

## Return the unpacked directory of each crate by its SHA-256, downloading through `fetch`.
export proc unpacked_with(wanted: List[Crate], cache: Path, fetch: locks.Download, offline: Bool = false,
                          jobs: Int = 8) -> Result[Map[Path], Error] {
  let refused: List[Str] = collect {
    for crate in wanted {
      if let reason = problem(crate) { yield f"{shown(crate)}: {reason}" }
    }
  }
  if !refused.is_empty() {
    return Err(CrateError.Unsupported(refused.join("; ")))
  }
  let root = path.absolute(cache)?
  let absent = [crate for crate in wanted if !(tree(root, crate).exists()?)]
  if offline {
    let missing = [
      shown(crate) for crate in absent if locks.verify_file(home(root, crate) / "crate", pinned(crate)) is Err(_)
    ]
    if !missing.is_empty() {
      return Err(CrateError.Unavailable(f"not in the cache: {missing.join(", ")}"))
    }
  }
  let outcomes = absent |> par-map(jobs: jobs) { |crate|
    match add(crate, root, fetch) {
      Ok(_) => ""
      Err(failure) => f"{shown(crate)}: {failure.message}"
    }
  } |> collect()
  let failures = [message for message in outcomes if message != ""]
  if !failures.is_empty() {
    return Err(CrateError.Unavailable(failures.join("; ")))
  }
  var found: Map[Path] = {}
  for crate in wanted {
    found[crate.sha256] = tree(root, crate)
  }
  Ok(found)
}

## Return the unpacked directory of each crate by its SHA-256, downloading at most `jobs` missing crates at once.
## With `offline` nothing is downloaded and a missing crate is an error.
export proc unpacked(wanted: List[Crate], cache: Path, offline: Bool = false, jobs: Int = 8) -> Result[Map[Path], Error] {
  unpacked_with(wanted, cache, locks.download, offline:, jobs:)
}
