use ci_filter as changes

const REPO = "o/r"
const WORKFLOW = ".github/workflows/ci.yml"
const WORKFLOW_REF = "o/r/.github/workflows/ci.yml@refs/heads/master"
const OTHER_WORKFLOW = ".github/workflows/lint.yml"
const T1 = "2026-12-19T01:00:00Z"
const T2 = "2026-12-19T02:00:00Z"
const T3 = "2026-12-19T03:00:00Z"
const BEFORE = "1111111111111111111111111111111111111111"

# One group, in the format of a repository's table: workflows and test inputs run it, records do not,
# and a path no rule names runs it.
const TABLE = """
@groups test

.github/**                           *
docs/snippets/**                     *
docs/templates/**                    *

TODO.md                              -
docs/roadmap.md                      -
docs/rfc/*.md                        -
docs/design/*.md                     -
"""

type Capture = {status: Status, stdout: Str, stderr: Str}
## A push that a fake run lookup answers for, and what the run lookup returned for the tip it replaced.
type Refusal = {label: Str, before: Str, rows: List[changes.RunRow], tip: Str}
## A merge commit of a branch into main, checked out, with the commit it replaced.
type Checkout = {root: Path, merge: Str, base: Str, head: Str}

pure table() -> Result[changes.Table] {
  changes.parse_table(TABLE)
}

# The lines the table gives a change of exactly these paths.
pure lines(paths: List[Str]) -> Result[List[Str]] {
  let parsed = table()?
  Ok(changes.report(parsed, changes.touched(parsed, paths)))
}

pure expect_test(paths: List[Str], want: Bool) {
  let got = lines(paths)?
  assert got[0] == f"test={want}", f"{paths.join(" ")}: {got.join(" ")}"
}

test test_records_that_no_job_reads_run_nothing {
  for paths in [
    ["TODO.md"],
    ["docs/roadmap.md"],
    ["docs/rfc/XSH-1-idea.md"],
    ["docs/design/notes.md"],
    ["TODO.md", "docs/roadmap.md", "docs/rfc/XSH-1-idea.md"],
    [],
  ] {
    expect_test(paths, false)
  }
}

test test_inputs_and_unnamed_paths_run_everything {
  for paths in [
    ["src/lib.rs"],
    ["Cargo.lock"],
    ["AGENTS.md"],
    ["docs/new-page.md"],
    ["docs/rfc/new-tool.xsh"],
    ["docs/snippets/spec/01-fragment.xsh"],
    ["docs/templates/SPEC.md"],
    [".github/workflows/ci.yml"],
    [".github/tools.lock.json"],
    ["brand-new-file.xyz"],
    ["tests/fixtures/sp ace/a b.txt"],
  ] {
    expect_test(paths, true)
  }
}

test test_records_with_one_source_file_run_everything {
  expect_test(["TODO.md", "docs/roadmap.md", "src/lib.rs"], true)
}

test test_a_pattern_matches_runs_of_characters_across_directories {
  assert changes.glob_matches("TODO.md", "TODO.md")
  assert ! changes.glob_matches("TODO.md", "docs/TODO.md")
  assert changes.glob_matches("docs/rfc/*.md", "docs/rfc/a.md")
  assert changes.glob_matches("docs/rfc/*.md", "docs/rfc/sub/a.md")
  assert ! changes.glob_matches("docs/rfc/*.md", "docs/rfc/a.mdx")
  assert ! changes.glob_matches("docs/rfc/*.md", "docs/rfcs/a.md")
  assert ! changes.glob_matches("docs/rfc/*.md", "docs/rfc/.md.x")
  assert changes.glob_matches("*", "")
  assert changes.glob_matches("*", "any/path")
  assert changes.glob_matches("a*b*c", "abc")
  assert changes.glob_matches("a*b*c", "aXbYc")
  assert changes.glob_matches("a*b*c", "abbc")
  assert ! changes.glob_matches("a*b*c", "ab")
  assert ! changes.glob_matches("a*b*c", "acb")
  assert ! changes.glob_matches("ab*ba", "aba")
  assert changes.glob_matches("ab*ba", "abba")
  assert changes.glob_matches(".github/**", ".github/workflows/ci.yml")
  assert ! changes.glob_matches(".github/**", "xgithub/a")
  assert changes.glob_matches("*/Cargo.toml", "crates/a/Cargo.toml")
  assert changes.glob_matches("a.b", "a.b")
  assert ! changes.glob_matches("a.b", "aXb")
}

const TWO = """
  @groups app site
  app/* app   # a comment
  site/* site
  notes/keep.md app,site
  notes/* -
  """

pure two(paths: List[Str]) -> Result[List[Str]] {
  let parsed = changes.parse_table(TWO)?
  Ok(changes.touched(parsed, paths))
}

test test_groups_apply_by_list_and_the_first_match_wins {
  assert two(["app/a"])? == ["app"]
  assert two(["site/a"])? == ["site"]
  assert two(["notes/other.md"])? == []
  assert two(["notes/keep.md"])? == ["app", "site"]
  assert two(["app/a", "site/b"])? == ["app", "site"]
  assert two(["other"])? == ["app", "site"]
  assert two([])? == []
}

test test_the_report_is_one_line_per_group_and_the_groups_as_json {
  let parsed = changes.parse_table(TWO)?
  assert changes.report(parsed, ["site"]) == ["app=false", "site=true", "groups={\"app\":false,\"site\":true}"]
  assert changes.report(parsed, []) == ["app=false", "site=false", "groups={\"app\":false,\"site\":false}"]
  assert changes.report(parsed, parsed.groups) == ["app=true", "site=true", "groups={\"app\":true,\"site\":true}"]
}

test test_a_malformed_table_is_rejected_with_its_line {
  assert changes.parse_table("") is Err(_)
  assert changes.parse_table("# only a comment\n") is Err(_)
  assert changes.parse_table("x/* a\n") is Err(_)
  assert changes.parse_table("@groups a\nx/* b\n") is Err(_)
  assert changes.parse_table("@groups a\nx/* a extra\n") is Err(_)
  assert changes.parse_table("@groups a\nx/*\n") is Err(_)
  assert changes.parse_table("@groups\nx/* a\n") is Err(_)
  assert changes.parse_table("@groups a\n@groups b\n") is Err(_)
  assert changes.parse_table("@groups a\nx/?.md a\n") is Err(_)
  assert changes.parse_table("@groups a\nx/[ab].md a\n") is Err(_)
  assert changes.parse_table("@groups a\nx/* a,b\n") is Err(_)
  assert changes.parse_table("@groups groups\nx/* *\n") is Err(_)
  assert changes.parse_table("@groups a=b\nx/* *\n") is Err(_)
  assert changes.parse_table("@groups a b\nx/* a,b\ny/* *\nz/* -\n") is Ok(_)
}

test test_a_rule_before_groups_reports_groups_after_rules {
  match changes.parse_table("x/* a\n") {
    Err(changes.TableError.GroupsAfterRules {line}) => assert line == 1, f"{line}"
    else => fail "a rule before @groups was misreported"
  }
  match changes.parse_table("@groups a\nx/* a\n@groups b\n") {
    Err(changes.TableError.BadGroups {line}) => assert line == 3, f"{line}"
    else => fail "a repeated @groups was misreported"
  }
}

test test_the_workflow_is_named_by_the_ref_of_this_repository {
  assert changes.workflow_path(WORKFLOW_REF, REPO) == WORKFLOW
  assert changes.workflow_path("o/r/.github/workflows/lint.yml@refs/pull/7/merge", REPO) == OTHER_WORKFLOW
  assert changes.workflow_path("o/other/.github/workflows/ci.yml@refs/heads/master", REPO) == null
  assert changes.workflow_path("o/r/.github/workflows/ci.yml", REPO) == null
  assert changes.workflow_path("o/r/@refs/heads/master", REPO) == null
  assert changes.workflow_path("", REPO) == null
  assert changes.workflow_path(WORKFLOW_REF, "") == null
}

test test_the_events_and_refs_a_run_can_be_diffed_from {
  let merged = changes.event_of("pull_request")
  let push = changes.event_of("push")
  let branch = changes.ref_kind("refs/heads/master")
  let tag = changes.ref_kind("refs/tags/v1")
  assert changes.plan(merged, branch, "", true, BEFORE) == .BaseOfMerge
  assert changes.plan(merged, changes.ref_kind("refs/pull/7/merge"), "", true, BEFORE) == .BaseOfMerge
  assert changes.plan(merged, branch, "", false, BEFORE) == changes.RunAll(.NotAMergeCommit)
  assert changes.plan(push, branch, BEFORE, false, BEFORE) == changes.PushedOnto(BEFORE)
  assert changes.plan(push, changes.ref_kind("refs/heads/lane"), BEFORE, true, BEFORE) == changes.PushedOnto(BEFORE)
  assert changes.plan(push, tag, BEFORE, false, BEFORE) == changes.RunAll(.NotABranchUpdate("refs/tags/v1"))
  assert changes.plan(push, changes.ref_kind(""), BEFORE, false, BEFORE) == changes.RunAll(.NotABranchUpdate(""))
  assert changes.plan(push, branch, "", false, BEFORE) == changes.RunAll(.NotOnTheReplacedTip)
  assert changes.plan(push, branch, "2222222222222222222222222222222222222222", false, BEFORE) == changes.RunAll(.NotOnTheReplacedTip)
  assert changes.plan(push, branch, BEFORE, false, null) == changes.RunAll(.NoParent)
  for name in ["workflow_dispatch", "schedule", "workflow_call", ""] {
    assert changes.plan(changes.event_of(name), branch, BEFORE, true, BEFORE) == changes.RunAll(.NoBase(name))
  }
}

pure run_row(path = WORKFLOW, status = "completed", conclusion: Str? = "success", number = 1, attempt = 1) -> changes.RunRow {
  {path: path, status: status, conclusion: conclusion, run_number: number, run_attempt: attempt}
}

pure passed(rows: List[changes.RunRow]) -> Bool {
  changes.newest_passed([changes.run_of(row) for row in rows], WORKFLOW)
}

test test_only_the_newest_completed_success_of_this_workflow_counts {
  assert passed([run_row()])
  assert ! passed([])
  assert ! passed([run_row(conclusion: "failure")])
  assert ! passed([run_row(conclusion: "cancelled")])
  assert ! passed([run_row(conclusion: "skipped")])
  assert ! passed([run_row(status: "in_progress", conclusion: null)])
  assert ! passed([run_row(path: OTHER_WORKFLOW)])
  assert ! passed([run_row(number: 2, conclusion: "failure"), run_row(number: 1)])
  assert ! passed([run_row(number: 1), run_row(number: 2, conclusion: "failure")])
  assert passed([run_row(number: 2), run_row(number: 1, conclusion: "failure")])
  assert passed([run_row(number: 3, attempt: 2), run_row(number: 3, attempt: 1, conclusion: "failure")])
  assert ! passed([run_row(number: 3, attempt: 2, conclusion: "failure"), run_row(number: 3, attempt: 1)])
  assert passed([run_row(number: 3, attempt: 1, conclusion: "failure"), run_row(number: 3, attempt: 2)])
  assert passed([run_row(path: OTHER_WORKFLOW, number: 9, conclusion: "failure"), run_row(number: 1)])
}

pure needs_json(results: Map[Str]) -> Str {
  let parts = [f"\"{item.key}\":{{\"result\":\"{item.value}\",\"outputs\":{{}}}}" for item in results]
  f"{{{parts.join(",")}}}"
}

pure verdicts(results: Map[Str], skippable: changes.Skippable) -> Result[List[Str]] {
  Ok(changes.problems(changes.parse_needs(needs_json(results))?, skippable))
}

test test_a_check_passes_on_success_and_on_a_skip_only_when_a_name_allows_it {
  let all = changes.Named(["build", "test"])
  assert verdicts({changes: "success", build: "success", test: "success"}, changes.Named([]))? == []
  assert verdicts({changes: "success", build: "skipped", test: "skipped"}, all)? == []
  assert verdicts({changes: "success", build: "skipped", test: "skipped"}, changes.Every)? == []
  assert verdicts({changes: "success", build: "skipped"}, changes.Named([]))?.len() == 1
  assert verdicts({changes: "success", build: "skipped", test: "skipped"}, changes.Named(["build"]))?.len() == 1
  assert verdicts({changes: "skipped"}, all)?.len() == 3
  assert verdicts({build: "failure"}, changes.Every)?.len() == 1
  assert verdicts({build: "cancelled"}, changes.Every)?.len() == 1
  assert verdicts({build: ""}, changes.Every)?.len() == 1
  assert verdicts({build: "timed_out"}, changes.Every)?.len() == 1
  assert verdicts({build: "success", test: "failure"}, changes.Every)?.len() == 1
  assert verdicts({changes: "failure", build: "skipped", test: "skipped"}, all)?.len() == 1
  assert verdicts({}, changes.Every)?.len() == 1
}

test test_a_skippable_name_that_is_no_job_fails_the_check {
  assert verdicts({changes: "success", build: "success"}, changes.Named(["biuld"]))?.len() == 1
  assert verdicts({changes: "success", build: "success"}, changes.Named(["build"]))? == []
}

test test_the_skippable_names_are_words_or_every_job {
  assert changes.parse_skippable("") == changes.Named([])
  assert changes.parse_skippable("build") == changes.Named(["build"])
  assert changes.parse_skippable("build, test\nlint  e2e-linux") == changes.Named(["build", "test", "lint", "e2e-linux"])
  assert changes.parse_skippable("*") == changes.Every
  assert changes.parse_skippable("build *") == changes.Every
}

pure result_of(jobs: List[changes.Job], name: Str) -> changes.JobResult {
  [job.result for job in jobs if job.name == name][0]
}

test test_the_needs_of_a_workflow_are_read_with_their_results {
  let text = r"""{"changes":{"result":"success","outputs":{"code":"true"}},"build":{"result":"skipped","outputs":{}},"lint":{"result":"failure","outputs":{}}}"""
  let jobs = changes.parse_needs(text)?
  assert jobs.len() == 3
  assert result_of(jobs, "changes") == changes.Succeeded
  assert result_of(jobs, "build") == changes.Skipped
  assert result_of(jobs, "lint") == changes.Unfinished("failure")
  assert changes.parse_needs("") is Err(_)
  assert changes.parse_needs("[]") is Err(_)
  assert changes.parse_needs(r"""{"build":"success"}""") is Err(_)
  assert changes.parse_needs(r"""{"build":{"outputs":{}}}""") is Err(_)
  assert changes.parse_needs("{}")? == []
}

proc git(root: Path, ...arguments: List[Str]) -> Result[Str] {
  let result = run.capture --text git -C $root -c user.name=test -c "user.email=test@example.invalid" -c commit.gpgsign=false @arguments
  guard result.status.ok else { fail f"git {arguments.join(" ")}: {result.stderr}" }
  result.stdout.trim()
}

proc commit_files(root: Path, files: Map[Str]) {
  for {key: name, value: text} in files {
    let target = fp"{root}/{name}"
    target.parent().mkdir()
    target.write(text)
  }

  let _ = git(root, "add", "-A")?
  let _ = git(root, "commit", "-q", "-m", "change")?
}

proc base_repository(ctx: TestContext) -> Result[Path] {
  let root = test.temp_dir(ctx, name: "ci-filter-repo")?
  let _ = git(root, "init", "-q", "-b", "master")?
  commit_files(root, {"src/lib.rs": "fn main() {}\n", "TODO.md": "tickets\n", "docs/roadmap.md": "plan\n", "docs/snippets/a.xsh": "snippet\n", "ci-table.txt": TABLE})
  root
}

# Merges a branch that applies the files, as GitHub merges a pull request head into its base.
proc merge(root: Path, name: Str, files: Map[Str]) -> Result[Checkout] {
  let _ = git(root, "switch", "-q", "master")?
  let base = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "-c", name)?
  commit_files(root, files)
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", f"merge {name}", name)?
  {root: root, merge: git(root, "rev-parse", "HEAD")?, base: base, head: head}
}

# Writes the table where the entry reads it and returns the entry's path.
proc fixtures(ctx: TestContext, root: Path) -> Result[Path] {
  let dir = test.temp_dir(ctx, name: "ci-filter-table")?
  let table = fp"{dir}/table.txt"
  table.write(TABLE)
  table
}

## Runs the changes mode in the checkout against a fake gh that serves the run list for the
## tip $FAKE_SHA and an empty list for any other commit, or fails when $FAKE_FAIL is set.
proc ci(ctx: TestContext, at: Checkout, event: Str, before = "", ref = "refs/heads/master", rows: List[changes.RunRow] = [], tip = "", fail_lookup = false, incomplete_runs = false, workflow_ref = WORKFLOW_REF, table_path: Path? = null, diff_mode = "", working_dir: Path? = null) -> Result[Capture] {
  let fake = test.temp_dir(ctx, name: "ci-filter-gh")?
  let total = if incomplete_runs { rows.len() + 1 } else { rows.len() }
  let page: changes.RunPage = changes.RunPage(total, rows)
  fp"{fake}/runs.json".write(json.encode(page)?)
  fp"{fake}/gh".write(r"""#!/bin/sh
dir=$(dirname "$0")
[ -z "$FAKE_FAIL" ] || { echo "fixture API failure" >&2; exit 69; }
case "$*" in
  "api --method GET repos/o/r/actions/runs?head_sha=$FAKE_SHA&event=push&per_page=100") cat "$dir/runs.json" ;;
  "api --method GET repos/o/r/actions/runs?head_sha="*"&event=push&per_page=100") echo '{"total_count":0,"workflow_runs":[]}' ;;
  *) echo "unexpected gh request: $*" >&2; exit 70 ;;
esac
""", mode: 0o755)
  fp"{fake}/git".write(r"""#!/bin/sh
if [ "$1" = ls-tree ] && [ "$FAKE_DIFF" = base-fail ]; then exit 42; fi
if [ "$3" = show ] && [ "$FAKE_DIFF" = partial-show ]; then
  "$REAL_GIT" "$@"
  exit 42
fi
if [ "$1" = diff ] && [ "$2" = --name-only ]; then
  case "$FAKE_DIFF" in
    fail) printf 'docs/rfc/a.md\000'; exit 42 ;;
    truncated) printf 'docs/rfc/a.md'; exit 0 ;;
  esac
fi
exec "$REAL_GIT" "$@"
""", mode: 0o755)
  let path = e"PATH"?
  let real_git = process.which("git")?
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let selected_table = table_path ?? (at.root / "ci-table.txt")
  cd (working_dir ?? at.root) {
    env ({
      PATH: f"{fake}:{path}", GITHUB_EVENT_NAME: event, GITHUB_REF: ref, CHANGES_BEFORE: before,
      GITHUB_REPOSITORY: REPO, GITHUB_WORKFLOW_REF: workflow_ref,
      FAKE_SHA: tip, FAKE_FAIL: if fail_lookup { "yes" } else { "" },
      FAKE_DIFF: diff_mode, REAL_GIT: f"{real_git}",
    }) {
      let result = run.capture --text $ctx.xsh_bin $script -- changes $selected_table
      {status: result.status, stdout: result.stdout, stderr: result.stderr}
    }?
  }?
}

test test_the_table_and_diff_are_relative_to_the_repository_from_a_subdirectory { |ctx|
  let root = base_repository(ctx)?
  let at = merge(root, "subdirectory", {"TODO.md": "more\n"})?
  let got = ci(ctx, at, "pull_request", working_dir: root / "docs")?
  assert got.status.ok and got.stdout == reported(false)?, got.stderr
  let altered = TABLE.replace("@groups test", with: "@groups test\n.github/workflows/* -")
  commit_files(root, {"ci-table.txt": altered})
  let workflow = merge(root, "subdirectory-workflow", {".github/workflows/ci.yml": "name: test\n"})?
  let checked = ci(ctx, workflow, "pull_request", working_dir: root / "docs")?
  assert checked.status.ok and checked.stdout == reported(true)?, checked.stderr
}

test test_a_failed_or_truncated_git_diff_runs_every_group { |ctx|
  let root = base_repository(ctx)?
  let at = merge(root, "bad-diff", {"TODO.md": "more\n"})?
  for mode in ["fail", "truncated"] {
    let got = ci(ctx, at, "pull_request", diff_mode: mode)?
    assert got.status.ok and got.stdout == reported(true)?, f"{mode}: {got.stderr}"
  }
}

test test_an_inaccessible_or_malformed_preceding_table_fails { |ctx|
  let root = base_repository(ctx)?
  let at = merge(root, "base-check", {"TODO.md": "more\n"})?
  let unavailable = ci(ctx, at, "pull_request", diff_mode: "base-fail")?
  assert ! unavailable.status.ok and unavailable.stdout == ""
  let partial = ci(ctx, at, "pull_request", diff_mode: "partial-show")?
  assert ! partial.status.ok and partial.stdout == "" and "git show" in partial.stderr, partial.stderr
  commit_files(root, {"ci-table.txt": "not a table\n"})
  let repaired = merge(root, "repair-table", {"ci-table.txt": TABLE})?
  let malformed = ci(ctx, repaired, "pull_request")?
  assert ! malformed.status.ok and malformed.stdout == ""
}

# The exact output of a run that reports the test group on or off.
pure reported(want: Bool) -> Result[Str] {
  let parsed = table()?
  Ok(changes.report(parsed, if want { ["test"] } else { [] }).join("\n") + "\n")
}

proc expect_ci(ctx: TestContext, label: Str, at: Checkout, want: Bool, event: Str, before = "", ref = "refs/heads/master", rows: List[changes.RunRow] = [], tip = "", fail_lookup = false, workflow_ref = WORKFLOW_REF) -> Result[Capture] {
  let got = ci(ctx, at, event, before:, ref:, rows:, tip:, fail_lookup:, workflow_ref:)?
  assert got.status.ok and got.stdout == reported(want)?, f"{label}: want test={want}, got {got.stdout} {got.stderr}"
  got
}

test test_a_pull_request_is_diffed_against_the_base_it_merges_into { |ctx|
  let root = base_repository(ctx)?
  let docs = merge(root, "docs", {"TODO.md": "more\n", "docs/roadmap.md": "more\n"})?
  let _ = expect_ci(ctx, "a records-only pull request", docs, false, "pull_request", ref: "refs/pull/7/merge")?
  let source = merge(root, "source", {"src/lib.rs": "fn main() { 1; }\n"})?
  let _ = expect_ci(ctx, "a source pull request", source, true, "pull_request")?
  let both = merge(root, "both", {"TODO.md": "again\n", "src/other.rs": "x\n"})?
  let _ = expect_ci(ctx, "records with one source file", both, true, "pull_request")?
  let workflow = merge(root, "workflow", {".github/workflows/ci.yml": "name: Test\n"})?
  let _ = expect_ci(ctx, "a workflow edit", workflow, true, "pull_request")?
  let snippet = merge(root, "snippet", {"docs/snippets/a.xsh": "snippet 2\n"})?
  let _ = expect_ci(ctx, "an edit of a document a job reads", snippet, true, "pull_request")?
}

test test_a_move_out_of_a_covered_path_counts { |ctx|
  let root = base_repository(ctx)?
  let _ = git(root, "switch", "-q", "-c", "move")?
  let _ = git(root, "mv", "src/lib.rs", "docs/roadmap-lib.md")?
  let _ = git(root, "commit", "-q", "-m", "move")?
  let _ = git(root, "switch", "-q", "master")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge move", "move")?
  let at = Checkout(root:, merge: git(root, "rev-parse", "HEAD")?, base: git(root, "rev-parse", "HEAD^1")?, head: git(root, "rev-parse", "HEAD^2")?)
  let _ = expect_ci(ctx, "a source file renamed into the docs", at, true, "pull_request")?
}

test test_a_path_keeps_its_leading_space { |ctx|
  let root = base_repository(ctx)?
  let spaced = merge(root, "spaced", {" TODO.md": "x\n"})?
  let _ = expect_ci(ctx, "a file whose name starts with a space", spaced, true, "pull_request")?
}

test test_a_path_with_a_newline_is_classified_exactly { |ctx|
  let root = base_repository(ctx)?
  let docs = merge(root, "newline", {"docs/rfc/name\n.md": "text\n"})?
  let _ = expect_ci(ctx, "a newline in a skipped path", docs, false, "pull_request")?
}

test test_table_and_workflow_changes_run_every_group_even_if_the_table_skips_them { |ctx|
  let root = base_repository(ctx)?
  let altered = TABLE.replace("@groups test", with: "@groups test\nci-table.txt -\n.github/workflows/* -")
  let table_change = merge(root, "table", {"ci-table.txt": altered})?
  let _ = expect_ci(ctx, "a table edit", table_change, true, "pull_request")?
  let workflow = merge(root, "workflow-override", {".github/workflows/new.yml": "name: test\n"})?
  let _ = expect_ci(ctx, "a workflow edit", workflow, true, "pull_request")?
}

test test_a_workflow_moved_to_a_skipped_path_runs_every_group { |ctx|
  let root = base_repository(ctx)?
  let altered = TABLE.replace("@groups test", with: "@groups test\n.github/workflows/* -")
  commit_files(root, {"ci-table.txt": altered, ".github/workflows/ci.yml": "name: test\n"})
  let _ = git(root, "switch", "-q", "-c", "move-workflow")?
  (root / "docs/rfc").mkdir()
  let _ = git(root, "mv", ".github/workflows/ci.yml", "docs/rfc/old.md")?
  let _ = git(root, "commit", "-q", "-m", "move workflow")?
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge move", "move-workflow")?
  let at = Checkout(root:, merge: git(root, "rev-parse", "HEAD")?, base: git(root, "rev-parse", "HEAD^1")?, head:)
  let _ = expect_ci(ctx, "a workflow moved to docs", at, true, "pull_request")?
}

test test_a_removed_group_still_runs_when_the_table_changes { |ctx|
  let root = base_repository(ctx)?
  let edited = TABLE.replace("@groups test", with: "@groups replacement")
  let at = merge(root, "removed-group", {"ci-table.txt": edited})?
  let got = ci(ctx, at, "pull_request")?
  assert got.status.ok and got.stdout == "replacement=true\ntest=true\ngroups={\"replacement\":true,\"test\":true}\n", got.stderr
}

test test_untracked_or_dirty_tables_do_not_report_a_filtered_result { |ctx|
  let root = base_repository(ctx)?
  let at = merge(root, "docs-untrusted", {"TODO.md": "more\n"})?
  let other = root / "untracked-table.txt"
  other.write(TABLE)
  let untracked = ci(ctx, at, "pull_request", table_path: other)?
  assert ! untracked.status.ok and untracked.stdout == ""
  let alias = root / "table-link.txt"
  alias.symlink(to: root / "ci-table.txt")
  let linked = ci(ctx, at, "pull_request", table_path: alias)?
  assert ! linked.status.ok and linked.stdout == ""
  (root / "ci-table.txt").write(TABLE + "\nTODO.md *\n")
  let dirty = ci(ctx, at, "pull_request")?
  assert ! dirty.status.ok and dirty.stdout == ""
}

test test_a_table_absent_from_the_base_runs_every_group { |ctx|
  let root = base_repository(ctx)?
  let _ = git(root, "rm", "-q", "ci-table.txt")?
  let _ = git(root, "commit", "-q", "-m", "remove table")?
  let at = merge(root, "new-table", {"ci-table.txt": TABLE})?
  let got = ci(ctx, at, "pull_request")?
  assert got.status.ok and got.stdout == reported(true)?, got.stderr
}

test test_non_utf8_git_paths_run_every_group { |ctx|
  let root = base_repository(ctx)?
  let _ = git(root, "switch", "-q", "-c", "raw-path")?
  (root / "docs/rfc").mkdir()
  cd (root) {
    let create = "printf x > \"docs/rfc/$(printf '\\377').md\""
    run sh -c $create
  }
  let _ = git(root, "add", "-A")?
  let _ = git(root, "commit", "-q", "-m", "raw path")?
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge raw path", "raw-path")?
  let at = Checkout(root:, merge: git(root, "rev-parse", "HEAD")?, base: git(root, "rev-parse", "HEAD^1")?, head:)
  let _ = expect_ci(ctx, "a non-UTF-8 path", at, true, "pull_request")?
}

test test_an_empty_diff_runs_every_group { |ctx|
  let root = base_repository(ctx)?
  let base = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "-c", "empty")?
  let _ = git(root, "commit", "-q", "--allow-empty", "-m", "empty")?
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge empty", "empty")?
  let at = Checkout(root:, merge: git(root, "rev-parse", "HEAD")?, base:, head:)
  let _ = expect_ci(ctx, "an empty diff", at, true, "pull_request")?
}

test test_a_pull_request_counts_only_its_own_change_when_the_base_moved_on { |ctx|
  let root = base_repository(ctx)?
  let _ = git(root, "switch", "-q", "-c", "drifted")?
  commit_files(root, {"TODO.md": "branch\n"})
  let _ = git(root, "switch", "-q", "master")?
  commit_files(root, {"src/lib.rs": "fn main() { 2; }\n"})
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge drifted", "drifted")?
  let at = Checkout(root:, merge: git(root, "rev-parse", "HEAD")?, base: git(root, "rev-parse", "HEAD^1")?, head: git(root, "rev-parse", "HEAD^2")?)
  let _ = expect_ci(ctx, "a records branch cut before the base changed source", at, false, "pull_request")?
}

test test_a_pull_request_checkout_that_is_no_merge_runs_everything { |ctx|
  let root = base_repository(ctx)?
  commit_files(root, {"TODO.md": "more\n"})
  let head = git(root, "rev-parse", "HEAD")?
  let at = Checkout(root:, merge: head, base: git(root, "rev-parse", "HEAD^1")?, head: head)
  let got = expect_ci(ctx, "a pull request checked out at its head", at, true, "pull_request")?
  assert "not a merge commit" in got.stderr, got.stderr
}

test test_a_push_onto_a_passing_tip_is_diffed_and_everything_else_runs_in_full { |ctx|
  let root = base_repository(ctx)?
  let docs = merge(root, "docs", {"TODO.md": "more\n"})?
  let passing = [run_row(number: 4)]
  let failed = [run_row(number: 4, conclusion: "failure")]
  let _ = expect_ci(ctx, "a push onto the tip it replaced", docs, false, "push", before: docs.base, rows: passing, tip: docs.base)?
  let _ = expect_ci(ctx, "a push to another branch", docs, false, "push", before: docs.base, ref: "refs/heads/lane", rows: passing, tip: docs.base)?

  let refusals: List[Refusal] = [
    {label: "no previous tip", before: "", rows: passing, tip: docs.base},
    {label: "a previous tip that is not its parent", before: docs.head, rows: passing, tip: docs.base},
    {label: "a force-push", before: "0000000000000000000000000000000000000000", rows: passing, tip: docs.base},
    {label: "a tip whose run failed", before: docs.base, rows: failed, tip: docs.base},
    {label: "a tip whose run is still going", before: docs.base, rows: [run_row(number: 4, status: "in_progress", conclusion: null)], tip: docs.base},
    {label: "a tip whose run was cancelled", before: docs.base, rows: [run_row(number: 4, conclusion: "cancelled")], tip: docs.base},
    {label: "a tip whose newest run failed after an older one passed", before: docs.base, rows: [run_row(number: 5, conclusion: "failure"), run_row(number: 4)], tip: docs.base},
    {label: "a tip with no run", before: docs.base, rows: [], tip: docs.base},
    {label: "a tip whose only passing run is another workflow", before: docs.base, rows: [run_row(path: OTHER_WORKFLOW, number: 4)], tip: docs.base},
    {label: "a run list for another commit", before: docs.base, rows: passing, tip: docs.head},
  ]
  for case in refusals {
    let _ = expect_ci(ctx, case.label, docs, true, "push", before: case.before, rows: case.rows, tip: case.tip)?
  }

  let _ = expect_ci(ctx, "a push of a tag", docs, true, "push", before: docs.base, ref: "refs/tags/release-1", rows: passing, tip: docs.base)?
  let _ = expect_ci(ctx, "a push with no ref", docs, true, "push", before: docs.base, ref: "", rows: passing, tip: docs.base)?
  let _ = expect_ci(ctx, "a manual dispatch", docs, true, "workflow_dispatch", before: docs.base, rows: passing, tip: docs.base)?
  let _ = expect_ci(ctx, "a scheduled run", docs, true, "schedule", before: docs.base, rows: passing, tip: docs.base)?
}

test test_a_workflow_that_cannot_be_named_runs_everything { |ctx|
  let root = base_repository(ctx)?
  let docs = merge(root, "docs", {"TODO.md": "more\n"})?
  let passing = [run_row(number: 4)]
  for named in ["", "o/other/.github/workflows/ci.yml@refs/heads/master", "o/r/.github/workflows/ci.yml"] {
    let got = expect_ci(ctx, "a push whose workflow is unknown", docs, true, "push", before: docs.base, rows: passing, tip: docs.base, workflow_ref: named)?
    assert "cannot tell which workflow" in got.stderr, got.stderr
  }

  let lint = [run_row(path: OTHER_WORKFLOW, number: 4)]
  let _ = expect_ci(ctx, "a push of the workflow whose own run passed", docs, false, "push", before: docs.base, rows: lint, tip: docs.base, workflow_ref: "o/r/.github/workflows/lint.yml@refs/heads/master")?
}

test test_a_push_of_a_root_commit_runs_everything { |ctx|
  let root = base_repository(ctx)?
  let head = git(root, "rev-parse", "HEAD")?
  let at = Checkout(root:, merge: head, base: head, head: head)
  let got = expect_ci(ctx, "the first commit of a branch", at, true, "push", before: head, rows: [run_row(number: 4)], tip: head)?
  assert "has no parent" in got.stderr, got.stderr
}

test test_a_failed_lookup_runs_everything_and_says_why { |ctx|
  let root = base_repository(ctx)?
  let docs = merge(root, "docs", {"TODO.md": "more\n"})?
  let found = expect_ci(ctx, "a failed run lookup", docs, true, "push", before: docs.base, fail_lookup: true)?
  assert "fixture API failure" in found.stderr, found.stderr
  let passing = [run_row(number: 4)]
  let incomplete = ci(ctx, docs, "push", before: docs.base, rows: passing, tip: docs.base, incomplete_runs: true)?
  assert incomplete.status.ok and incomplete.stdout == reported(true)? and "incomplete run list" in incomplete.stderr, incomplete.stderr
  let skipped = expect_ci(ctx, "a passing tip", docs, false, "push", before: docs.base, rows: passing, tip: docs.base)?
  assert skipped.stderr == "", skipped.stderr
}

test test_a_source_push_runs_everything_with_or_without_a_passing_tip { |ctx|
  let root = base_repository(ctx)?
  let source = merge(root, "source", {"src/lib.rs": "fn main() { 3; }\n"})?
  let passing = [run_row(number: 4)]
  let _ = expect_ci(ctx, "a source push onto a passing tip", source, true, "push", before: source.base, rows: passing, tip: source.base)?
}

## A linear master: the base commit, then one commit per step. `shas` lists them oldest first.
type History = {root: Path, shas: List[Str]}

proc linear(ctx: TestContext, steps: List[Map[Str]]) -> Result[History] {
  let root = base_repository(ctx)?
  var shas = [git(root, "rev-parse", "HEAD")?]
  for files in steps {
    commit_files(root, files)
    shas += [git(root, "rev-parse", "HEAD")?]
  }

  {root: root, shas: shas}
}

pure prose(n: Int) -> Map[Str] {
  {"TODO.md": f"tickets {n}\n"}
}

pure code(n: Int) -> Map[Str] {
  {"src/lib.rs": f"// change {n}\n"}
}

pure tagged(tag: Str, at: Str?, draft = false) -> changes.ReleaseRow {
  {tagName: tag, isDraft: draft, publishedAt: at}
}

pure released(commit: Str, at: Str?, draft = false) -> changes.ReleaseRow {
  tagged(f"release-{commit}", at, draft)
}

## Runs the release-since mode at `sha` in the history's checkout against a fake gh that lists
## `rows` as the published releases, or fails when `fail_lookup` is set.
proc release(ctx: TestContext, at: History, sha: Str, rows: List[changes.ReleaseRow], event = "workflow_run", fail_lookup = false) -> Result[Capture] {
  let fake = test.temp_dir(ctx, name: "ci-filter-releases")?
  fp"{fake}/releases.json".write(json.encode(rows)?)
  fp"{fake}/gh".write(r"""#!/bin/sh
dir=$(dirname "$0")
[ -z "$FAKE_FAIL" ] || { echo "fixture API failure" >&2; exit 69; }
case "$*" in
  "release list --repo o/r --limit 100 --json tagName,isDraft,publishedAt") cat "$dir/releases.json" ;;
  *) echo "unexpected gh request: $*" >&2; exit 70 ;;
esac
""", mode: 0o755)
  let path = e"PATH"?
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let table = fixtures(ctx, at.root)?
  cd (at.root) {
    env ({PATH: f"{fake}:{path}", GITHUB_EVENT_NAME: event, GITHUB_REPOSITORY: REPO, FAKE_FAIL: if fail_lookup { "yes" } else { "" }}) {
      let result = run.capture --text $ctx.xsh_bin $script -- release-since $table $sha
      {status: result.status, stdout: result.stdout, stderr: result.stderr}
    }?
  }?
}

proc expect_skip(ctx: TestContext, label: Str, at: History, sha: Str, rows: List[changes.ReleaseRow], tag: Str) -> Result[Capture] {
  let got = release(ctx, at, sha, rows)?
  assert got.status.ok and got.stdout == f"skip=true\nsince={tag}\n" and got.stderr == "", f"{label}: want skip since {tag}, got {got.stdout} {got.stderr}"
  got
}

proc expect_publish(ctx: TestContext, label: Str, at: History, sha: Str, rows: List[changes.ReleaseRow], event = "workflow_run", fail_lookup = false) -> Result[Capture] {
  let got = release(ctx, at, sha, rows, event:, fail_lookup:)?
  assert got.status.ok and got.stdout == "skip=false\n", f"{label}: want to publish, got {got.stdout} {got.stderr}"
  assert got.stderr.starts_with("ci_filter: publishing: "), f"{label}: the reason is not given: {got.stderr}"
  got
}

test test_records_since_the_last_release_are_not_published_again { |ctx|
  let at = linear(ctx, [code(1), prose(2), {"docs/roadmap.md": "plan 3\n"}, {"docs/rfc/a.md": "rfc\n"}])?
  let last = at.shas[1]
  let rows = [released(last, T1)]
  let _ = expect_skip(ctx, "records after the release", at, at.shas[4], rows, f"release-{last}")?
  let _ = expect_skip(ctx, "the release commit itself", at, last, rows, f"release-{last}")?
}

test test_a_code_change_behind_a_records_commit_is_still_published { |ctx|
  # The commit before the newest is code that no release covers: the release run for
  # it was superseded while this one waited, so the parent diff would be records only.
  let at = linear(ctx, [code(1), prose(2), code(3), prose(4)])?
  let rows = [released(at.shas[1], T1)]
  let got = expect_publish(ctx, "code between the release and a records commit", at, at.shas[4], rows)?
  assert "src/lib.rs" in got.stderr and f"release-{at.shas[1]}" in got.stderr, got.stderr
  let _ = expect_publish(ctx, "a code commit", at, at.shas[3], rows)?
}

test test_a_file_moved_out_of_a_covered_path_is_published { |ctx|
  let at = linear(ctx, [code(1)])?
  let rows = [released(at.shas[1], T1)]
  let _ = git(at.root, "mv", "src/lib.rs", "docs/roadmap-lib.md")?
  let _ = git(at.root, "commit", "-q", "-m", "move")?
  let sha = git(at.root, "rev-parse", "HEAD")?
  let _ = expect_publish(ctx, "a source file moved into the docs", at, sha, rows)?
}

test test_a_release_that_is_not_an_ancestor_is_published { |ctx|
  let at = linear(ctx, [prose(1)])?
  let _ = git(at.root, "switch", "-q", "-c", "side", at.shas[0])?
  commit_files(at.root, {"docs/design/side.md": "side\n"})
  let side = git(at.root, "rev-parse", "HEAD")?
  let _ = git(at.root, "switch", "-q", "master")?
  let got = expect_publish(ctx, "a release on another line of history", at, at.shas[1], [released(side, T1)])?
  assert "is not an ancestor" in got.stderr, got.stderr
  let unknown = "3333333333333333333333333333333333333333"
  let missing = expect_publish(ctx, "a release commit the checkout does not have", at, at.shas[1], [released(unknown, T1)])?
  assert "cannot relate" in missing.stderr, missing.stderr
}

test test_a_failed_lookup_is_published_and_says_why { |ctx|
  let at = linear(ctx, [prose(1)])?
  let rows = [released(at.shas[0], T1)]
  let _ = expect_skip(ctx, "the same records change when the lookup works", at, at.shas[1], rows, f"release-{at.shas[0]}")?
  let got = expect_publish(ctx, "a failed release lookup", at, at.shas[1], rows, fail_lookup: true)?
  assert "fixture API failure" in got.stderr, got.stderr
  let unreadable = test.temp_dir(ctx, name: "ci-filter-garbage")?
  fp"{unreadable}/gh".write("#!/bin/sh\necho 'not json'\n", mode: 0o755)
  let path = e"PATH"?
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let table = fixtures(ctx, at.root)?
  let sha = at.shas[1]
  cd (at.root) {
    env ({PATH: f"{unreadable}:{path}", GITHUB_EVENT_NAME: "workflow_run", GITHUB_REPOSITORY: REPO}) {
      let garbled = run.capture --text $ctx.xsh_bin $script -- release-since $table $sha
      assert garbled.status.ok and garbled.stdout == "skip=false\n", garbled.stderr
    }
  }?
}

test test_a_manual_dispatch_always_publishes { |ctx|
  let at = linear(ctx, [prose(1)])?
  let rows = [released(at.shas[0], T1)]
  let _ = expect_publish(ctx, "a dispatch of a records-only change", at, at.shas[1], rows, event: "workflow_dispatch")?
  let _ = expect_publish(ctx, "a dispatch whose lookup would fail", at, at.shas[1], rows, event: "workflow_dispatch", fail_lookup: true)?
}

test test_no_published_release_is_published_not_skipped { |ctx|
  let at = linear(ctx, [prose(1)])?
  let cases: List[List[changes.ReleaseRow]] = [
    [],
    [released(at.shas[0], null, draft: true)],
    [tagged("v1.0.0", T1)],
    [tagged(f"release-{at.shas[0].byte_slice(0, 12)}", T1)],
  ]
  for rows in cases {
    let got = expect_publish(ctx, "no usable release", at, at.shas[1], rows)?
    assert "no published release" in got.stderr, got.stderr
  }
}

test test_the_newest_publication_is_the_one_compared_with { |ctx|
  let at = linear(ctx, [code(1), prose(2), code(3), prose(4)])?
  let old = released(at.shas[1], T1)
  let newer = released(at.shas[3], T2)
  let _ = expect_skip(ctx, "the newest release listed last", at, at.shas[4], [old, newer], f"release-{at.shas[3]}")?
  let _ = expect_skip(ctx, "the newest release listed first", at, at.shas[4], [newer, old], f"release-{at.shas[3]}")?
  let draft = released(at.shas[4], null, draft: true)
  let _ = expect_skip(ctx, "a draft of the commit itself is not a release", at, at.shas[4], [old, newer, draft], f"release-{at.shas[3]}")?
  let _ = expect_publish(ctx, "only the older release published", at, at.shas[4], [old])?
}

test test_the_decision_names_the_paths_that_keep_a_release_alive {
  let parsed = table()?
  let skipped = changes.decide(parsed, "release-a", ["TODO.md", "docs/rfc/x.md"])
  assert skipped == changes.Skip("release-a")
  assert changes.decide(parsed, "release-a", []) == changes.Skip("release-a")
  let kept = changes.decide(parsed, "release-a", ["TODO.md", "src/lib.rs", "docs/roadmap.md", "new.thing"])
  assert kept == changes.Publish(.Changed("release-a", ["src/lib.rs", "new.thing"]))
}

test test_the_newest_release_is_a_published_release_sha_tag {
  let sha = "0123456789abcdef0123456789abcdef01234567"
  let other = "89abcdef0123456789abcdef0123456789abcdef"
  assert changes.newest_release([]) == null
  assert changes.newest_release([released(sha, T1)]) == f"release-{sha}"
  assert changes.newest_release([released(sha, T1), released(other, T2)]) == f"release-{other}"
  assert changes.newest_release([released(other, T2), released(sha, T1)]) == f"release-{other}"
  assert changes.newest_release([released(other, T3, draft: true), released(sha, T1)]) == f"release-{sha}"
  assert changes.newest_release([released(sha, null)]) == null
  for tag in ["v1", "release-", f"release-{sha}0", f"release-{sha.byte_slice(1)}", f"release-{sha.upper()}", f"nightly-{sha}", f"xrelease-{sha}"] {
    assert changes.newest_release([tagged(tag, T3), released(sha, T1)]) == f"release-{sha}", tag
  }
  assert changes.release_commit(f"release-{sha}") == sha
}

test test_the_action_inputs_name_a_mode_and_what_it_needs {
  assert changes.from_inputs("changes", "table.txt", "", "")? == changes.Changes("table.txt")
  assert changes.from_inputs("release-since", "table.txt", "abc", "")? == changes.ReleaseSince("table.txt", "abc")
  assert changes.from_inputs("aggregate", "", "", "build test")? == changes.Aggregate(changes.Named(["build", "test"]))
  assert changes.from_inputs("aggregate", "", "", "")? == changes.Aggregate(changes.Named([]))
  for inputs in [["changes", "", "", ""], ["release-since", "table.txt", "", ""], ["release-since", "", "abc", ""], ["", "table.txt", "", ""], ["other", "table.txt", "abc", "*"]] {
    assert changes.from_inputs(inputs[0], inputs[1], inputs[2], inputs[3]) is Err(_), inputs.join(" ")
  }
}

test test_the_action_entry_runs_the_mode_its_inputs_name { |ctx|
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let tables = test.temp_dir(ctx, name: "ci-filter-action")?
  let table = fp"{tables}/table.txt"
  table.write(TABLE)
  let needs = needs_json({changes: "success", build: "skipped"})
  env ({FILTER_MODE: "aggregate", FILTER_SKIPPABLE: "build", CI_NEEDS: needs}) {
    let passed = run.capture --text $ctx.xsh_bin $script -- action
    assert passed.status.ok and passed.stdout == "", passed.stderr
  }

  env ({FILTER_MODE: "aggregate", FILTER_SKIPPABLE: "", CI_NEEDS: needs}) {
    let failed = run.capture --text $ctx.xsh_bin $script -- action
    assert ! failed.status.ok, failed.stderr
  }

  env ({FILTER_MODE: "changes", FILTER_TABLE: ""}) {
    let missing = run.capture --text $ctx.xsh_bin $script -- action
    assert ! missing.status.ok and missing.stdout == "", missing.stderr
  }

  env ({FILTER_MODE: "changes", FILTER_TABLE: f"{table}", GITHUB_EVENT_NAME: "schedule"}) {
    let everything = run.capture --text $ctx.xsh_bin $script -- action
    assert everything.status.ok and everything.stdout == reported(true)?, everything.stderr
  }
}

test test_the_command_line_is_checked { |ctx|
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let tables = test.temp_dir(ctx, name: "ci-filter-cli")?
  fp"{tables}/table.txt".write(TABLE)
  let table = fp"{tables}/table.txt"
  for arguments in [[], ["changes"], ["changes", "table", "extra"], ["release-since", "table"], ["release-since", "table", "sha", "extra"], ["aggregate", "a", "b"], ["paths"], ["action", "extra"], ["ci", "table", "o/r", "ci.yml"], ["other"]] {
    let result = run.capture --text $ctx.xsh_bin $script -- @arguments
    assert ! result.status.ok and result.stdout == "", f"{arguments.join(" ")}: {result.stderr}"
    if arguments.is_empty() {
      assert "expected changes, release-since, aggregate or paths" in result.stderr, result.stderr
    }
  }

  let missing = run.capture --text $ctx.xsh_bin $script -- paths /nonexistent/table.txt TODO.md
  assert ! missing.status.ok and missing.stdout == "", missing.stderr
  let printed = run.capture --text $ctx.xsh_bin $script -- paths $table TODO.md docs/roadmap.md
  assert printed.status.ok and printed.stdout == reported(false)?, printed.stderr
  let everything = run.capture --text $ctx.xsh_bin $script -- paths $table TODO.md src/lib.rs
  assert everything.status.ok and everything.stdout == reported(true)?, everything.stderr
}

type Aggregation = {results: Map[Str], skippable: Str, ok: Bool}

test test_aggregate_exits_nonzero_unless_every_job_passed { |ctx|
  let script = fp"{fs.cwd()?}/ci_filter.xsh"
  let cases: List[Aggregation] = [
    {results: {changes: "success", build: "success", test: "success"}, skippable: "", ok: true},
    {results: {changes: "success", build: "skipped", test: "skipped"}, skippable: "build test", ok: true},
    {results: {changes: "success", build: "skipped", test: "skipped"}, skippable: "build,test", ok: true},
    {results: {changes: "success", build: "skipped", test: "skipped"}, skippable: "*", ok: true},
    {results: {changes: "success", build: "skipped"}, skippable: "", ok: false},
    {results: {changes: "success", build: "skipped", test: "skipped"}, skippable: "build", ok: false},
    {results: {changes: "success", build: "failure"}, skippable: "*", ok: false},
    {results: {changes: "failure", build: "skipped"}, skippable: "build", ok: false},
    {results: {changes: "success", build: "cancelled"}, skippable: "*", ok: false},
    {results: {changes: "success", build: ""}, skippable: "*", ok: false},
    {results: {changes: "success", build: "success"}, skippable: "biuld", ok: false},
    {results: {}, skippable: "*", ok: false},
  ]
  for case in cases {
    let needs = needs_json(case.results)
    env ({CI_NEEDS: needs}) {
      let result = run.capture --text $ctx.xsh_bin $script -- aggregate $case.skippable
      assert result.status.ok == case.ok, f"{needs} skippable={case.skippable}: {result.stderr}"
    }
  }

  for text in ["", "oops", "[]", r"""{"build":"success"}"""] {
    env ({CI_NEEDS: text}) {
      let result = run.capture --text $ctx.xsh_bin $script -- aggregate "*"
      assert ! result.status.ok, f"{text}: {result.stderr}"
    }
  }
}
