const REPO = "laputa-systems/xsh"
const WORKFLOW = ".github/workflows/ci.yml"
const REQUIRED = ["Test on Ubuntu (rust)", "Test on Ubuntu (native)"]
const REQUIRED_FLAGS = ["--require", "Test on Ubuntu (rust)", "--require", "Test on Ubuntu (native)"]
const OTHER = "2222222222222222222222222222222222222222"
type Capture = {status: Status, stdout: Str, stderr: Str}
type Origin = {id: Int, repository_id: Int, head_repository_id: Int, head_sha: Str}
type ArtifactRow = {name: Str, expired: Bool, workflow_run: Origin}
type Repo = {full_name: Str}
type RunRow = {path: Str, event: Str, status: Str, conclusion: Str?, head_sha: Str, repository: Repo, head_repository: Repo}
type JobRow = {name: Str, status: Str, conclusion: Str?}
type JobPage = {total_count: Int, jobs: List[JobRow]}
## A merge commit of a pull request head into its base, checked out.
type Checkout = {root: Path, tree: Str, merge: Str, base: Str, head: Str}

proc git(root: Path, ...arguments: List[Str]) -> Result[Str] {
  let result = run.capture --text git -C $root -c user.name=test -c "user.email=test@example.invalid" -c commit.gpgsign=false @arguments
  guard result.status.ok else { fail f"git {arguments.join(" ")}: {result.stderr}" }
  result.stdout.trim()
}

proc checkout(ctx: TestContext) -> Result[Checkout] {
  let root = test.temp_dir(ctx, name: "ci-reuse-repo")?
  let _ = git(root, "init", "-q", "-b", "master")?
  fp"{root}/a".write("base\n")
  let _ = git(root, "add", "a")?
  let _ = git(root, "commit", "-q", "-m", "base")?
  let _ = git(root, "switch", "-q", "-c", "pr")?
  fp"{root}/b".write("change\n")
  let _ = git(root, "add", "b")?
  let _ = git(root, "commit", "-q", "-m", "change")?
  let head = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "switch", "-q", "master")?
  let base = git(root, "rev-parse", "HEAD")?
  let _ = git(root, "merge", "-q", "--no-ff", "-m", "merge", "pr")?
  {root: root, tree: git(root, "rev-parse", "HEAD^{tree}")?, merge: git(root, "rev-parse", "HEAD")?, base: base, head: head}
}

pure artifact(at: Checkout, id: Int, head = "", name = "", expired = false, fork = false) -> ArtifactRow {
  {name: if name == "" { f"test-tree-{at.tree}" } else { name }, expired: expired,
    workflow_run: {id: id, repository_id: 7, head_repository_id: if fork { 8 } else { 7 }, head_sha: if head == "" { at.head } else { head }}}
}

pure run_row(at: Checkout, path = WORKFLOW, event = "pull_request", status = "completed", conclusion: Str? = "success", head = "", head_repo = REPO) -> RunRow {
  {path: path, event: event, status: status, conclusion: conclusion, head_sha: if head == "" { at.head } else { head },
    repository: {full_name: REPO}, head_repository: {full_name: head_repo}}
}

pure jobs(conclusions: List[Str?], extra = 0) -> JobPage {
  let rows: List[JobRow] = [{name: REQUIRED[i % REQUIRED.len()], status: "completed", conclusion: conclusions[i]} for i in range(conclusions.len())]
  {total_count: rows.len() + extra, jobs: rows}
}

## Runs `ci_reuse.xsh -- find` in the checkout against a fake `gh` that serves the artifact
## list for the checkout's tree and each run in `runs` with its jobs, and fails the request
## `failing` names: `artifacts`, `run` or `jobs`.
proc reuse(ctx: TestContext, at: Checkout, artifacts: List[ArtifactRow], runs: Map[RunRow] = {}, job_pages: Map[JobPage] = {}, failing = "", flags: List[Str] = REQUIRED_FLAGS) -> Result[Capture] {
  let fake = test.temp_dir(ctx, name: "ci-reuse-gh")?
  fp"{fake}/artifacts.json".write(json.encode({total_count: artifacts.len(), artifacts: artifacts})?)
  for {key, value} in runs { fp"{fake}/run-{key}.json".write(json.encode(value)?) }
  for {key, value} in job_pages { fp"{fake}/jobs-{key}.json".write(json.encode(value)?) }
  fp"{fake}/gh".write(r"""#!/bin/sh
dir=$(dirname "$0")
refuse() { if [ "$FAILING" = "$1" ]; then echo "fixture $1 failure" >&2; exit 69; fi; }
case "$*" in
  "api --method GET repos/laputa-systems/xsh/actions/artifacts?name=test-tree-$TREE&per_page=100")
    refuse artifacts
    cat "$dir/artifacts.json" ;;
  "api --method GET repos/laputa-systems/xsh/actions/runs/"*"/jobs?filter=latest&per_page=100")
    refuse jobs
    id=${4#repos/laputa-systems/xsh/actions/runs/}; id=${id%%/*}
    cat "$dir/jobs-$id.json" ;;
  "api --method GET repos/laputa-systems/xsh/actions/runs/"*)
    refuse run
    cat "$dir/run-${4##*/}.json" ;;
  *) echo "unexpected gh request: $*" >&2; exit 70 ;;
esac
""", mode: 0o755)
  let path = e"PATH"?
  let script = fp"{fs.cwd()?}/ci_reuse.xsh"
  cd (at.root) {
    env ({PATH: f"{fake}:{path}", TREE: at.tree, FAILING: failing}) {
      let result = run.capture --text $ctx.xsh_bin $script -- find $REPO $WORKFLOW test-tree @flags
      {status: result.status, stdout: result.stdout, stderr: result.stderr}
    }?
  }?
}

test test_tree_names_the_checked_out_tree { |ctx|
  let at = checkout(ctx)?
  let script = fp"{fs.cwd()?}/ci_reuse.xsh"
  let printed = cd (at.root) { run.capture --text $ctx.xsh_bin $script -- tree }?
  assert printed.status.ok and printed.stdout == f"tree={at.tree}\n", printed.stderr
}

test test_a_passing_pull_request_run_of_a_parent_proves_the_tree { |ctx|
  let at = checkout(ctx)?
  for head in [at.head, at.base, at.merge] {
    let found = reuse(ctx, at, [artifact(at, 5, head:)], runs: {"5": run_row(at, head:)}, job_pages: {"5": jobs(["success", "success"])})?
    assert found.status.ok and found.stdout == "run=5\n", found.stderr
  }
}

test test_the_newest_passing_run_is_chosen_and_failing_runs_are_passed_over { |ctx|
  let at = checkout(ctx)?
  let found = reuse(ctx, at, [artifact(at, 5), artifact(at, 9), artifact(at, 7)],
    runs: {"5": run_row(at), "9": run_row(at, conclusion: "failure"), "7": run_row(at)},
    job_pages: {"5": jobs(["success", "success"]), "9": jobs(["success", "failure"]), "7": jobs(["success", "success"])})?
  assert found.status.ok and found.stdout == "run=7\n", found.stderr
}

test test_nothing_else_proves_the_tree { |ctx|
  let at = checkout(ctx)?
  for artifacts in [[], [artifact(at, 5, expired: true)], [artifact(at, 5, fork: true)], [artifact(at, 5, head: OTHER)], [artifact(at, 5, name: "test-tree-other")]] {
    let found = reuse(ctx, at, artifacts, runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success", "success"])})?
    assert found.status.ok and found.stdout == "run=\n", f"{json.encode(artifacts)?}: {found.stderr}"
  }
  for row in [
    run_row(at, path: ".github/workflows/lint.yml"), run_row(at, event: "push"), run_row(at, event: "workflow_dispatch"),
    run_row(at, status: "in_progress", conclusion: null), run_row(at, conclusion: "failure"), run_row(at, conclusion: "skipped"), run_row(at, conclusion: "cancelled"),
    run_row(at, head: OTHER), run_row(at, head_repo: "other/xsh"),
  ] {
    let found = reuse(ctx, at, [artifact(at, 5)], runs: {"5": row}, job_pages: {"5": jobs(["success", "success"])})?
    assert found.status.ok and found.stdout == "run=\n", f"{json.encode(row)?}: {found.stderr}"
  }
  for page in [jobs(["success"]), jobs(["success", "skipped"]), jobs(["success", null]), jobs(["success", "success"], extra: 1)] {
    let found = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": page})?
    assert found.status.ok and found.stdout == "run=\n", f"{json.encode(page)?}: {found.stderr}"
  }
}

test test_a_push_of_a_tree_no_run_tested_runs_in_full { |ctx|
  let at = checkout(ctx)?
  let tested = [artifact(at, 5)]
  fp"{at.root}/c".write("not in the pull request\n")
  let _ = git(at.root, "add", "c")?
  let _ = git(at.root, "commit", "-q", "--amend", "--no-edit")?
  let moved = {...at, tree: git(at.root, "rev-parse", "HEAD^{tree}")?}
  assert moved.tree != at.tree
  let found = reuse(ctx, moved, tested, runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success", "success"])})?
  assert found.status.ok and found.stdout == "run=\n", found.stderr
}

test test_each_failed_query_runs_the_push_in_full { |ctx|
  let at = checkout(ctx)?
  for failing in ["artifacts", "run", "jobs"] {
    let found = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success", "success"])}, failing:)?
    assert found.status.ok and found.stdout == "run=\n", failing
    assert f"fixture {failing} failure" in found.stderr and "running in full" in found.stderr, found.stderr
  }
}

test test_required_jobs_may_be_listed_one_per_line { |ctx|
  let at = checkout(ctx)?
  let flags = ["--require", f"{REQUIRED.join("\n  ")}\n\n"]
  let passed = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success", "success"])}, flags:)?
  assert passed.status.ok and passed.stdout == "run=5\n", passed.stderr
  let missing = reuse(ctx, at, [artifact(at, 5)], runs: {"5": run_row(at)}, job_pages: {"5": jobs(["success"])}, flags:)?
  assert missing.status.ok and missing.stdout == "run=\n", missing.stderr
}

test test_the_command_line_needs_a_repository_workflow_prefix_and_job { |ctx|
  let script = fp"{fs.cwd()?}/ci_reuse.xsh"
  for arguments in [[], ["trees"], ["find", REPO, WORKFLOW], ["find", REPO, WORKFLOW, "test-tree"], ["find", REPO, WORKFLOW, "test-tree", "--require"], ["find", REPO, WORKFLOW, "test-tree", "--require", " \n"], ["find", REPO, WORKFLOW, "test-tree", "extra", "--require", "job"]] {
    let result = run.capture --text $ctx.xsh_bin $script -- @arguments
    assert ! result.status.ok and result.stdout == "", result.stderr
  }
}
