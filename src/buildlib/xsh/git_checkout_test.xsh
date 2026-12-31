use git_checkout

proc git(root: Path, ...arguments: List[Str]) -> Result[Str] {
  let result = run.capture --text git -C $root -c user.name=test -c "user.email=test@example.invalid" -c commit.gpgsign=false -c protocol.file.allow=always @arguments
  guard result.status.ok else { fail f"git {arguments.join(" ")}: {result.stderr}" }
  Ok(result.stdout.trim())
}

# A repository whose one file has this text.
proc repository(ctx: TestContext, name: Str, text: Str) -> Result[Path, Error] {
  let root = test.temp_dir(ctx, name:)?
  let _ = git(root, "init", "-q")?
  (root / "file").write(text)
  let _ = git(root, "add", "-A")?
  let _ = git(root, "commit", "-q", "-m", "first")?
  Ok(root)
}

proc head(root: Path) -> Result[git_checkout.Commit, Error] {
  Ok(git_checkout.Commit(url: f"file://{root}", id: git(root, "rev-parse", "HEAD")?))
}

proc names(directory: Path) -> Result[List[Str], Error] {
  Ok([entry.name for entry in fs.children(directory)?] |> sort |> collect())
}

proc refusal(outcome: Result[Map[Path], Error]) -> Result[Str, Error] {
  match outcome {
    Err(git_checkout.CheckoutError.Missing {message}) => Ok(message)
    Err(git_checkout.CheckoutError.Refused {message}) => Ok(f"refused: {message}")
    Err(failure) => Err(failure)
    Ok(_) => Err(error.failure("the commit was accepted"))
  }
}

test test_a_pinned_commit_is_checked_out_once { |ctx|
  let origin = repository(ctx, "git-origin", "first")?
  let first = head(origin)?
  (origin / "file").write("second")
  (origin / "in side").mkdir()?
  (origin / "in side/file").write("")
  (origin / "in side/a file").write("")
  let _ = git(origin, "add", "-A")?
  let _ = git(origin, "commit", "-q", "-a", "-m", "second")?
  let second = head(origin)?
  let cache = test.temp_dir(ctx, name: "git-cache")? / "new"
  let found = git_checkout.checked_out([first, second], cache)?
  let directory = found.get(first.id)?
  assert directory == cache / first.id / "tree"
  assert (directory / "file").read_text()? == "first"
  assert (found.get(second.id)? / "file").read_text()? == "second"
  assert git_checkout.tracked(directory, "file")? == ["file"]
  assert git_checkout.tracked(found.get(second.id)?, "file")? == ["file", "in side/file"]
  assert names(directory.parent())? == ["tree"]
  assert git(directory, "rev-parse", "HEAD")? == first.id
  origin.rename(to: origin.parent() / "git-origin-gone")?
  assert git_checkout.checked_out([first, second], cache)? == found
  assert git_checkout.checked_out([first, second], cache, offline: true)? == found
}

test test_the_repository_of_a_hook_is_left_alone { |ctx|
  let origin = repository(ctx, "git-hook-origin", "theirs")?
  let own = repository(ctx, "git-hook-own", "ours")?
  let commit = head(origin)?
  let cache = test.temp_dir(ctx, name: "git-hook-cache")?
  let found = env ({GIT_DIR: f"{own}/.git", GIT_WORK_TREE: own.display(), GIT_INDEX_FILE: f"{own}/.git/index"}) {
    git_checkout.checked_out([commit], cache)?
  }
  assert (found.get(commit.id)? / "file").read_text()? == "theirs"
  assert (own / "file").read_text()? == "ours"
  assert git(own, "status", "--porcelain")? == ""
  assert git(own, "remote")? == ""
}

test test_no_hook_runs_in_a_checkout { |ctx|
  let commit = head(repository(ctx, "git-global-origin", "text")?)?
  let home = test.temp_dir(ctx, name: "git-global")?
  let hook = home / "post-checkout"
  hook.write(f"#!/bin/sh\n: >'{home}/ran'\n")?
  hook.chmod(0o755)
  (home / "config").write(f"[core]\n\thooksPath = {home}\n")?
  let _ = env ({GIT_CONFIG_GLOBAL: (home / "config").display()}) { git_checkout.checked_out([commit], home / "cache")? }
  assert ! (home / "ran").exists()?
}

test test_processes_that_check_out_one_commit_all_succeed { |ctx|
  let commit = head(repository(ctx, "git-race-origin", "text")?)?
  let cache = test.temp_dir(ctx, name: "git-race-cache")?
  # Each of the four finds the commit absent and fetches it, as separate processes would.
  let found = git_checkout.checked_out([commit, commit, commit, commit], cache)?
  assert (found.get(commit.id)? / "file").read_text()? == "text"
  assert names(cache / commit.id)? == ["tree"]
}

test test_a_commit_comes_with_its_submodules { |ctx|
  let inner = repository(ctx, "git-inner", "inner")?
  let outer = repository(ctx, "git-outer", "outer")?
  let _ = git(outer, "submodule", "add", "-q", f"file://{inner}", "below/inner")?
  let _ = git(outer, "commit", "-q", "-m", "submodule")?
  let pinned = head(outer)?
  let cache = test.temp_dir(ctx, name: "git-sub-cache")?
  # Git refuses submodules in local directories unless it is told otherwise.
  let refused = refusal(git_checkout.checked_out([pinned], cache))?
  assert "git submodule" in refused, refused
  assert names(cache / pinned.id)? == []
  let found = env ({GIT_ALLOW_PROTOCOL: "file"}) { git_checkout.checked_out([pinned], cache)? }
  let directory = found.get(pinned.id)?
  assert (directory / "below/inner/file").read_text()? == "inner"
  assert git_checkout.tracked(directory, "file")? == ["file"]
}

test test_every_commit_at_fault_is_named { |ctx|
  let origin = repository(ctx, "git-faults", "text")?
  let good = head(origin)?
  let _ = git(origin, "tag", "-a", "-m", "tag", "v1")?
  let tag = {...good, id: git(origin, "rev-parse", "v1")?}
  let absent = {...good, id: "0123456789012345678901234567890123456789"}
  let cache = test.temp_dir(ctx, name: "git-faults-cache")?
  let offline = refusal(git_checkout.checked_out([good, absent], cache, offline: true))?
  assert offline == f"not in the cache: {good.url} {good.id}, {absent.url} {absent.id}", offline
  assert names(cache)? == []
  let online = refusal(git_checkout.checked_out([tag, good, absent], cache))?
  assert f"{tag.id}: the id is not that of a commit" in online and f"{absent.id}: git fetch: " in online, online
  assert good.id not in online, online
  assert names(cache / tag.id)? == [] and names(cache / absent.id)? == []
  let refused = refusal(git_checkout.checked_out([
    {...good, url: origin.display()}, {...good, url: "ext::sh -c true"}, {...good, url: "ssh://-oProxyCommand=true/x"},
    {...good, id: good.id[0..7]},
  ], cache))?
  assert refused.split("; ") == [
    f"refused: {origin} {good.id}: not an https, ssh or file URL",
    f"ext::sh -c true {good.id}: not an https, ssh or file URL",
    f"ssh://-oProxyCommand=true/x {good.id}: not an https, ssh or file URL",
    f"{good.url} {good.id[0..7]}: not a full commit id",
  ], refused
}
