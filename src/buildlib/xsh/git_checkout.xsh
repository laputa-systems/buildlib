##! Checks out the commits of git repositories that a lockfile pins, without Cargo.
##!
##! A commit is known by its id, and git checks what it receives against it. The cache has its files in `ID/tree/`,
##! with those of its submodules. That directory appears whole or not at all and is not checked again. Like Cargo's
##! checkouts it is a git repository, so that a build script can ask git about it. Processes may share a cache, also
##! with `crates.xsh`.

## Commits that cannot be pinned this way, or that their repository did not give. The message names each of them.
export error CheckoutError = Refused | Missing

## A commit as a lockfile names it. `id` is its full SHA-1.
export type Commit = {url: Str, id: Str}

# Without the variables that git sets for its hooks, which would name another repository.
const GIT = [
  "env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_OBJECT_DIRECTORY", "-u", "GIT_COMMON_DIR",
  "GIT_TERMINAL_PROMPT=0", "git", "-c", "core.hooksPath=/dev/null", "-c", "core.autocrlf=false",
  "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=60",
]

pure shown(commit: Commit) -> Str {
  f"{commit.url} {commit.id}"
}

pure problem(commit: Commit) -> Str? {
  if ! rx"^(https|ssh|file)://[^-\s][^\s]*$".matches(commit.url) {
    "not an https, ssh or file URL"
  } else if ! rx"^[0-9a-f]{40}$".matches(commit.id) {
    "not a full commit id"
  } else {
    null
  }
}

pure tree(cache: Path, commit: Commit) -> Path {
  cache / commit.id / "tree"
}

proc git(directory: Path, arguments: List[Str]) -> Result[Str, Error] {
  let done = process.capture(process.command_argv("env", GIT + ["-C", directory.display()] + arguments))?
  if ! done.status.ok {
    return Err(CheckoutError.Missing(f"git {arguments[0]}: {done.stderr.decode_lossy().trim()}"))
  }
  done.stdout.utf8()?.trim()
}

proc add(commit: Commit, cache: Path) -> Result[Unit, Error] {
  let destination = tree(cache, commit)
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..16]
  let staging = destination.parent() / f".checkout-{nonce}"
  staging.mkdir(parents: true)?
  defer staging.remove(missing_ok: true)
  let _ = git(staging, ["init", "-q"])?
  let _ = git(staging, ["remote", "add", "origin", commit.url])?
  let _ = git(staging, ["fetch", "-q", "--no-tags", "--depth", "1", "origin", commit.id])?
  let _ = git(staging, ["checkout", "-q", "--detach", commit.id])?
  if git(staging, ["rev-parse", "HEAD"])? != commit.id {
    return Err(CheckoutError.Missing("the id is not that of a commit"))
  }
  if (staging / ".gitmodules").exists()? {
    let _ = git(staging, ["submodule", "update", "-q", "--init", "--recursive", "--depth", "1"])?
  }
  match staging.rename(to: destination) {
    Ok(_) => Ok()
    # Another process checked out the same commit first.
    Err(failure) => if destination.is_dir() ?? false { Ok() } else { Err(failure) }
  }
}

## The files named `name` that the commit in `directory` has, without those of its submodules.
export proc tracked(directory: Path, name: Str) -> Result[List[Str], Error] {
  [file for file in git(directory, ["ls-files", "-z", "--", f":(glob)**/{name}"])?.split("\0") if file != ""]
}

## Return the directory of each commit by its id, fetching at most `jobs` missing commits at once. With `offline`
## nothing is fetched and a missing commit is an error.
export proc checked_out(wanted: List[Commit], cache: Path, offline: Bool = false, jobs: Int = 4) -> Result[Map[Path], Error] {
  let refused: List[Str] = collect {
    for commit in wanted {
      if let reason = problem(commit) { yield f"{shown(commit)}: {reason}" }
    }
  }
  if ! refused.is_empty() {
    return Err(CheckoutError.Refused(refused.join("; ")))
  }
  let root = path.absolute(cache)?
  let absent = [commit for commit in wanted if ! (tree(root, commit).exists()?)]
  if offline and ! absent.is_empty() {
    return Err(CheckoutError.Missing(f"not in the cache: {[shown(commit) for commit in absent].join(", ")}"))
  }
  let outcomes = absent |> par-map(jobs: jobs) { |commit|
    match add(commit, root) {
      Ok(_) => ""
      Err(failure) => f"{shown(commit)}: {failure.message}"
    }
  } |> collect()
  let failures = [message for message in outcomes if message != ""]
  if ! failures.is_empty() {
    return Err(CheckoutError.Missing(failures.join("; ")))
  }
  var found: Map[Path] = {}
  for commit in wanted {
    found[commit.id] = tree(root, commit)
  }
  Ok(found)
}
