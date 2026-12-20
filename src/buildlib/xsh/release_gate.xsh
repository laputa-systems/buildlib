##! The exact-green release decision. `decide` is pure over the facts the entry gathers, so the rule
##! is tested without GitHub; `release_gate_run.xsh` is the thin effect layer around it.

## The events a release runs on. `Completion` is a required workflow finishing on the default branch.
export enum Trigger: Str { Dispatched = "workflow_dispatch", Completion = "workflow_run" }

## How far a workflow run has got, as GitHub names it.
export enum RunStatus: Str {
    Completed = "completed",
    Queued = "queued",
    InProgress = "in_progress",
    Requested = "requested",
    Waiting = "waiting",
    Pending = "pending",
}

## How a completed workflow run ended, as GitHub names it.
export enum Conclusion: Str {
    Success = "success",
    Failure = "failure",
    Neutral = "neutral",
    Cancelled = "cancelled",
    Skipped = "skipped",
    TimedOut = "timed_out",
    ActionRequired = "action_required",
    Stale = "stale",
    StartupFailure = "startup_failure",
}

## The repository that owns a run or its head commit.
export type Repo = {full_name: Str}

## One workflow run as `repos/OWNER/REPO/actions/runs` lists it.
export type Run = {
  path: Str,
  head_sha: Str,
  head_branch: Str,
  event: Str,
  repository: Repo,
  head_repository: Repo?,
  run_number: Int,
  run_attempt: Int,
  status: RunStatus,
  conclusion: Conclusion?,
}

## One page of `repos/OWNER/REPO/actions/runs`.
export type RunPage = {total_count: Int, workflow_runs: List[Run]}

## What the decision reads of a commit's other runs.
export type Summary = {name: Str, status: RunStatus, conclusion: Conclusion?}

## One page of `repos/OWNER/REPO/actions/runs`, read as summaries.
export type SummaryPage = {total_count: Int, workflow_runs: List[Summary]}

## Everything the decision reads. `others` is the commit's other runs and matters only on dispatch.
export type Facts = {
  trigger: Trigger,
  repository: Str,
  sha: Str,
  branch: Str,
  workflow: Str,
  required: List[Str],
  runs: List[Run],
  others: List[Summary],
  tag_exists: Bool,
}

## Whether to publish, and why in one line.
export type Decision = {publish: Bool, reason: Str}

# A release candidate is the push of a commit to the default branch.
const PUSH = "push"

## The release trigger named by `name`, the `github.event_name` of the calling workflow.
export pure parse_trigger(name: Str) -> Result[Trigger, Error] {
  match name {
    "workflow_dispatch" => Ok(.Dispatched)
    "workflow_run" => Ok(.Completion)
    else => fail f"invalid release event: {name}"
  }
}

## The tag a release of `sha` creates.
export pure release_tag(sha: Str) -> Str {
  f"release-{sha}"
}

## The required workflow files from newline-separated text: blanks are skipped, the rest must be
## distinct `.github/workflows` or `.niceforge/workflows` files. A run reports the path of the
## workflow file that produced it, so the two directories never satisfy each other.
export pure parse_required(text: Str) -> Result[List[Str], Error] {
  var paths: List[Str] = []
  for line in text.lines() {
    let path = line.trim()
    continue when path.is_empty()
    guard rx"^\.(github|niceforge)/workflows/[A-Za-z0-9_.-]+\.ya?ml$".matches(path) else {
      fail f"invalid required workflow path: {path}"
    }
    guard path not in paths else { fail f"duplicate required workflow: {path}" }
    paths += [path]
  }

  guard ! paths.is_empty() else { fail "no required workflows" }
  Ok(paths)
}

# The newest push run of `path` on exactly `sha` and `branch`, from this repository's own branch.
# A run from a fork, another branch, another event or another commit is not a candidate.
pure latest(runs: List[Run], path: Str, repository: Str, sha: Str, branch: Str) -> Run? {
  var selected: Run? = null
  for candidate in runs {
    continue when candidate.path != path or candidate.head_sha != sha or candidate.head_branch != branch or candidate.event != PUSH
    continue when candidate.repository.full_name != repository
    guard let head = candidate.head_repository else { continue }
    continue when head.full_name != repository
    if let current = selected {
      continue when candidate.run_number < current.run_number
      continue when candidate.run_number == current.run_number and candidate.run_attempt < current.run_attempt
    }

    selected = candidate
  }

  selected
}

# Whether a run finished without blocking a release: it passed, or was skipped or neutral.
pure clear(status: RunStatus, conclusion: Conclusion?) -> Bool {
  status == .Completed and (conclusion == .Success or conclusion == .Skipped or conclusion == .Neutral)
}

## Publish only when every required workflow's latest run passed and the release tag is free. An
## existing tag skips. A red required workflow fails. A missing or unfinished one yields no
## publication on `workflow_run`, where its completion triggers another attempt, and fails on
## `workflow_dispatch`, which also needs every other run of the commit green.
export pure decide(facts: Facts) -> Result[Decision, Error] {
  guard rx"^[0-9a-f]{40}$".matches(facts.sha) else { fail f"invalid release SHA: {facts.sha}" }
  let tag = release_tag(facts.sha)
  if facts.tag_exists {
    return Ok(Decision(publish: false, reason: f"{tag} already exists; nothing to publish"))
  }

  var pending: List[Str] = []
  for path in facts.required {
    guard let current = latest(facts.runs, path, facts.repository, facts.sha, facts.branch) else {
      pending += [path]
      continue
    }
    if current.status != .Completed {
      pending += [path]
    } else {
      guard current.conclusion == .Success else {
        let outcome = if let reported = current.conclusion { f"{reported}" } else { "missing conclusion" }
        fail f"{path} did not pass at {facts.sha}: {outcome}"
      }
    }
  }

  if ! pending.is_empty() {
    let waiting = pending.join(", ")
    guard facts.trigger == .Completion else { fail f"waiting for required CI at {facts.sha}: {waiting}" }
    return Ok(Decision(publish: false, reason: f"waiting for required CI at {facts.sha}: {waiting}"))
  }

  if facts.trigger == .Dispatched {
    let others = [check for check in facts.others if check.name != facts.workflow]
    guard ! others.is_empty() else { fail "no other CI runs on this commit" }
    for check in others {
      guard clear(check.status, check.conclusion) else { fail f"red or incomplete CI: {check.name}" }
    }
  }

  Ok(Decision(publish: true, reason: f"required CI is green at {facts.sha}; {tag} is free"))
}
