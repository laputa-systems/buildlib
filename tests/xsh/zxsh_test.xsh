type Run = {code: Int, stdout: Str, stderr: Str}

const RELEASE_FIXTURE = """#!/bin/sh
set -eu
for tool in zxsh zxsht xsh-test-helper; do printf '#!/bin/sh\nexit 0\n' > "$tool"; chmod 755 "$tool"; done
printf '{}\n' > manifest.json
tar -czf ../release.tar.gz zxsh zxsht xsh-test-helper manifest.json
"""
const FEATURES = "flags : cx16 lahf_lm popcnt pni ssse3 sse4_1 sse4_2 avx avx2 bmi1 bmi2 f16c fma abm movbe xsave adx aes pclmulqdq\n"

proc start(program: Path, arguments: List[Str], directory: Path, environment: Map[Str]) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  let status = env (environment) {
    process.run(process.command_argv(program, [program.display(), @arguments], cwd: directory,
                                     stdout: out, stderr: err, stdin: p"/dev/null"))?
  }
  Ok(Run(code: status.shell_code()?, stdout: out.read_text()?, stderr: err.read_text()?))
}

# A launcher directory whose lock authenticates a tiny four-member release.
proc launcher(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  fp"{base}/bootstrap".mkdir()?
  for file in ["zxsh-products", "buildlib-tasks"] {
    fp"{base}/bootstrap/{file}".write(fp"{root}/bootstrap/{file}".read_bytes()?, mode: 0o755)?
  }
  let tree = fp"{base}/release"
  tree.mkdir()?
  let created = start(p"/bin/sh", ["-c", RELEASE_FIXTURE], tree, {})?
  assert created.code == 0, created.stderr
  let revision = "1".repeat(40)?
  let archive = fp"{base}/release.tar.gz"
  let archive_digest = hash.sha256(archive)?.hex()
  let zxsh_digest = hash.sha256(tree / "zxsh")?.hex()
  let zxsht_digest = hash.sha256(tree / "zxsht")?.hex()
  let helper_digest = hash.sha256(tree / "xsh-test-helper")?.hex()
  let size = archive.metadata()?.size
  fp"{base}/bootstrap/zxsh.lock".write(f"https://zxsh.invalid/zxsh-experimental-{revision}/zxsh-experimental-{revision}-x86_64-linux-musl.tar.gz {revision} {size} {archive_digest} {zxsh_digest} {zxsht_digest} {helper_digest}\n")?
  fp"{base}/cpuinfo".write(FEATURES)?
  Ok(base)
}

proc pinned(base: Path) -> Result[Str, Error] {
  Ok(fp"{base}/bootstrap/zxsh.lock".read_text()?.trim().split(" ")[1])
}

proc archive_hash(base: Path) -> Result[Str, Error] {
  Ok(fp"{base}/bootstrap/zxsh.lock".read_text()?.trim().split(" ")[3])
}

proc relock_archive(base: Path) -> Result[Unit, Error] {
  let lock = fp"{base}/bootstrap/zxsh.lock"
  let row = lock.read_text()?.trim().split(" ")
  let archive = fp"{base}/release.tar.gz"
  let size = archive.metadata()?.size
  let digest = hash.sha256(archive)?.hex()
  lock.write([row[0], row[1], f"{size}", digest, @row[4..]].join(separator: " ") + "\n")?
  Ok()
}

proc acquire(base: Path) -> Result[Run, Error] {
  start(fp"{base}/bootstrap/zxsh-products", [fp"{base}/provenance.json".display()], base, {
    XDG_CACHE_HOME: fp"{base}/cache".display(),
    RUNNER_TEMP: "",
    BUILDLIB_CPUINFO: fp"{base}/cpuinfo".display(),
    BUILDLIB_ZXSH_RELEASE_ASSET: fp"{base}/release.tar.gz".display(),
  })
}

proc supported() -> Result[Bool, Error] {
  let host = system.uname()?
  Ok(host.sysname == "Linux" and host.machine == "x86_64")
}

test test_products_acquires_the_pinned_release_once { |ctx|
  let base = launcher(ctx, "zxsh-products")?
  let first = acquire(base)?
  if !supported()? {
    assert first.code == 1 and "no ZXSH build for" in first.stderr, first.stderr
    return
  }
  assert first.code == 0, first.stderr
  let revision = pinned(base)?
  let build = f"{base}/cache/buildlib-xsh/zxsh-{revision}-{archive_hash(base)?}"
  assert first.stdout == f"XSH={build}/zxsh\nXSHT={build}/zxsht\n", first.stdout
  let provenance = json.decode(fp"{base}/provenance.json".read_text()?)?.require(Map[Any])?
  assert provenance.get("source")?.require(Str)? == revision
  assert provenance.get("build")?.require(Str)? == "zxsh-experimental-release"
  assert provenance.get("archive_sha256")?.require(Str)? == archive_hash(base)?
  fp"{base}/release.tar.gz".remove()?
  assert acquire(base)?.stdout == first.stdout
  fp"{build}/zxsh".write("changed")?
  let damaged = acquire(base)?
  assert damaged.code != 0 and damaged.stdout == "", damaged.stderr
}

test test_products_refuses_another_revision_and_missing_instructions { |ctx|
  if !supported()? { return }
  let changed = launcher(ctx, "zxsh-changed")?
  let lock = fp"{changed}/bootstrap/zxsh.lock"
  let row = lock.read_text()?.trim().split(" ")
  lock.write(row[0] + " " + "a".repeat(40)? + " " + row[2..].join(separator: " ") + "\n")?
  let refused = acquire(changed)?
  assert refused.code == 1 and "ZXSH release URL must name the locked revision" in refused.stderr, refused.stderr
  assert refused.stdout == ""

  let bad = launcher(ctx, "zxsh-bad-archive")?
  fp"{bad}/release.tar.gz".write("corrupt")?
  let unauthenticated = acquire(bad)?
  assert unauthenticated.code == 1 and "ZXSH archive size or SHA-256 mismatch" in unauthenticated.stderr, unauthenticated.stderr
  assert unauthenticated.stdout == ""

  let extra = launcher(ctx, "zxsh-extra-member")?
  let extra_tree = fp"{extra}/release"
  fp"{extra_tree}/unexpected".write("extra")?
  assert start(p"/bin/sh", ["-c", "tar -czf ../release.tar.gz zxsh zxsht xsh-test-helper manifest.json unexpected"], extra_tree, {})?.code == 0
  relock_archive(extra)?
  let extra_result = acquire(extra)?
  assert extra_result.code == 1 and "unexpected ZXSH archive members" in extra_result.stderr, extra_result.stderr
  assert extra_result.stdout == ""

  let link = launcher(ctx, "zxsh-link-member")?
  let link_tree = fp"{link}/release"
  fp"{link_tree}/zxsh".remove()?
  fp"{link_tree}/zxsh".symlink(to: p"zxsht")?
  assert start(p"/bin/sh", ["-c", "tar -czf ../release.tar.gz zxsh zxsht xsh-test-helper manifest.json"], link_tree, {})?.code == 0
  relock_archive(link)?
  let link_result = acquire(link)?
  assert link_result.code == 1 and "non-regular ZXSH archive member" in link_result.stderr, link_result.stderr
  assert link_result.stdout == ""

  let old = launcher(ctx, "zxsh-old-cpu")?
  fp"{old}/cpuinfo".write(FEATURES.replace(" adx", with: ""))?
  let unsupported = acquire(old)?
  assert unsupported.code == 1 and "this CPU lacks adx" in unsupported.stderr, unsupported.stderr
  assert ! fp"{old}/cache".exists()?

  let cached = launcher(ctx, "zxsh-damaged")?
  let good = acquire(cached)?
  assert good.code == 0, good.stderr
  Path(good.stdout.lines()[0].replace("XSH=", with: "")).write("changed")?
  let damaged = acquire(cached)?
  assert damaged.code == 1 and "invalid cached build" in damaged.stderr, damaged.stderr
}

# An xsht that reports the outcomes that `outcomes` beside it names, and an xsh that runs no script.
const FAKE_XSHT = r"""#!/bin/sh
here=${0%/*}
[ "$1" = test ] && [ "$2" = --events-jsonl ] || exit 9
events=$3
shift 3
: > "$events"
for file in "$@"; do
    while read -r name outcome; do
        case "$name" in
            "$file"::*) printf '{"event":"case_finished","case_id":"%s","outcome":"%s"}\n' "$name" "$outcome" >> "$events" ;;
            "$file") printf '{"event":"file_rejected","file":"%s","reason":"%s"}\n' "$name" "$outcome" >> "$events" ;;
        esac
    done <<EOF
@OUTCOMES@
EOF
done
"""

proc runtime(directory: Path, name: Str, outcomes: List[Str], body: Str) -> Result[List[Str], Error] {
  directory.mkdir()?
  let xsh = fp"{directory}/{name}"
  let xsht = fp"{directory}/{name}t"
  xsh.write(f"#!/bin/sh\n{body}\n", mode: 0o755)?
  xsht.write(FAKE_XSHT.replace("@OUTCOMES@", with: outcomes.join(separator: "\n")), mode: 0o755)?
  Ok([xsh.display(), xsht.display()])
}

proc compared(ctx: TestContext, name: Str, listed: Str, outcomes: List[Str], body: Str) -> Result[Run, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let repo = fp"{base}/repo"
  for directory in ["scripts", "src/buildlib/xsh", "tests/xsh"] { fp"{repo}/{directory}".mkdir(parents: true)? }
  fp"{repo}/scripts/compare_zxsh.xsh".write(fp"{root}/scripts/compare_zxsh.xsh".read_bytes()?)?
  fp"{repo}/scripts/zxsh-differences.txt".write(listed)?
  fp"{repo}/src/buildlib/xsh/a_test.xsh".write("")?
  fp"{repo}/tests/xsh/b_test.xsh".write("")?
  let git = start(p"/bin/sh", ["-c", "git init -q && git add . && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm t"], repo, {})?
  assert git.code == 0, git.stderr
  let passing = ["./a_test.xsh::one passed", "./a_test.xsh::two passed", "./b_test.xsh::three passed"]
  let reference = runtime(fp"{base}/rust", "xsh", passing, "echo same")?
  let candidate = runtime(fp"{base}/zig", "zxsh", outcomes, body)?
  start(ctx.xsh_bin, [fp"{repo}/scripts/compare_zxsh.xsh".display(), "--", @reference, @candidate], repo, {TMPDIR: base.display()})
}

test test_compare_accepts_equal_runtimes_and_reports_a_stale_entry { |ctx|
  let passing = ["./a_test.xsh::one passed", "./a_test.xsh::two passed", "./b_test.xsh::three passed"]
  let equal = compared(ctx, "zxsh-equal", "# none\n", passing, "echo same")?
  assert equal.code == 0, equal.stdout + equal.stderr
  assert "3 of 3 native test cases and 10 of 10 commands match" in equal.stdout, equal.stdout
  let stale = compared(ctx, "zxsh-stale", "command plan\told\n", passing, "echo same")?
  assert stale.code == 1 and "GONE: command plan " in stale.stdout, stale.stdout
}

test test_compare_names_each_new_difference_and_passes_listed_ones { |ctx|
  let outcomes = ["./a_test.xsh::one passed", "./a_test.xsh::two failed", "./b_test.xsh unsupported"]
  let body = "echo same\ncase \"$1\" in *stage_xsh_release.xsh) exit 3 ;; *ci_filter.xsh) echo left > new-file ;; esac"
  let fresh = compared(ctx, "zxsh-fresh", "", outcomes, body)?
  assert fresh.code == 1, fresh.stderr
  for expected in [
    "1 of 3 native test cases and 7 of 10 commands match",
    "NEW: test src/buildlib/xsh/a_test.xsh::two: XSH passed, ZXSH failed\n",
    "NEW: test tests/xsh/b_test.xsh: none of 1 cases match; rejected as unsupported\n",
    "NEW: command stage-xsh-release: scripts/stage_xsh_release.xsh: exit 0 under XSH, 3 under ZXSH",
    "NEW: command ci-filter-paths: files differ: only XSH ; only ZXSH file ",
  ] { assert expected in fresh.stdout, fresh.stdout }
  let ids = ["test src/buildlib/xsh/a_test.xsh::two", "test tests/xsh/b_test.xsh", "command stage-xsh-release",
             "command ci-filter-paths", "command ci-filter-aggregate"]
  let known = compared(ctx, "zxsh-known", [f"{id}\tknown\n" for id in ids].join(separator: ""), outcomes, body)?
  assert known.code == 0, known.stdout + known.stderr
  assert "listed: command stage-xsh-release: known\n" in known.stdout, known.stdout
}

test test_compare_refuses_an_unexplained_entry { |ctx|
  let refused = compared(ctx, "zxsh-unexplained", "command plan\n", [], "echo same")?
  assert refused.code == 2 and refused.stdout == "", refused.stdout
  assert "invalid or repeated difference: command plan" in refused.stderr, refused.stderr
}
