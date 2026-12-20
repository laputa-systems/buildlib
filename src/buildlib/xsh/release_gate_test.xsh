use release_gate

const SHA = "0123456789abcdef0123456789abcdef01234567"
const OTHER_SHA = "fedcba9876543210fedcba9876543210fedcba98"
const CI = ".github/workflows/ci.yml"
const LINT = ".github/workflows/lint.yml"
const NATIVE = ".niceforge/workflows/test.yml"
const REPOSITORY = "owner/repo"

pure run_of(
  path: Str = CI,
  status: release_gate.RunStatus = .Completed,
  conclusion: release_gate.Conclusion? = .Success,
  number: Int = 1,
  attempt: Int = 1,
  sha: Str = SHA,
  branch: Str = "main",
  event: Str = "push",
  repository: Str = REPOSITORY,
  head: Str = REPOSITORY,
) -> release_gate.Run {
  release_gate.Run(
    path:,
    head_sha: sha,
    head_branch: branch,
    event:,
    repository: release_gate.Repo(full_name: repository),
    head_repository: release_gate.Repo(full_name: head),
    run_number: number,
    run_attempt: attempt,
    status:,
    conclusion:,
  )
}

pure green() -> List[release_gate.Run] {
  [run_of(path: CI), run_of(path: LINT)]
}

pure summary(
  name: Str,
  status: release_gate.RunStatus = .Completed,
  conclusion: release_gate.Conclusion? = .Success,
) -> release_gate.Summary {
  release_gate.Summary(name:, status:, conclusion:)
}

pure facts(
  runs: List[release_gate.Run],
  trigger: release_gate.Trigger = .Completion,
  others: List[release_gate.Summary] = [],
  tag_exists: Bool = false,
) -> release_gate.Facts {
  release_gate.Facts(
    trigger:,
    repository: REPOSITORY,
    sha: SHA,
    branch: "main",
    workflow: "release",
    required: [CI, LINT],
    runs:,
    others:,
    tag_exists:,
  )
}

test test_both_required_workflows_green_publish {
  let decision = release_gate.decide(facts(green()))?
  assert decision.publish
  let dispatched = release_gate.decide(facts(green(), trigger: .Dispatched, others: [summary("test"), summary("lint")]))?
  assert dispatched.publish
}

test test_pending_required_workflow_waits_on_completion_but_fails_on_dispatch {
  let unfinished = [run_of(path: CI), run_of(path: LINT, status: .InProgress, conclusion: null)]
  let waiting = release_gate.decide(facts(unfinished))?
  assert ! waiting.publish
  let missing = release_gate.decide(facts([run_of(path: CI)]))?
  assert ! missing.publish
  assert release_gate.decide(facts(unfinished, trigger: .Dispatched, others: [summary("test")])) is Err(_)
  assert release_gate.decide(facts([run_of(path: CI)], trigger: .Dispatched, others: [summary("test")])) is Err(_)
}

test test_red_required_workflow_fails_even_beside_a_pending_one {
  let red = [run_of(path: CI, conclusion: .Failure), run_of(path: LINT)]
  assert release_gate.decide(facts(red)) is Err(_)
  assert release_gate.decide(facts(red, trigger: .Dispatched, others: [summary("test")])) is Err(_)
  let outcomes: List[release_gate.Conclusion] = [.Cancelled, .Skipped, .Neutral, .TimedOut]
  for outcome in outcomes {
    assert release_gate.decide(facts([run_of(path: CI, conclusion: outcome), run_of(path: LINT)])) is Err(_)
  }

  let pending_beside_red = [
    run_of(path: CI, status: .Queued, conclusion: null),
    run_of(path: LINT, conclusion: .Failure),
  ]
  assert release_gate.decide(facts(pending_beside_red)) is Err(_)
}

test test_runs_of_another_branch_event_commit_or_fork_do_not_count {
  let strays = [
    run_of(path: CI, branch: "feature"),
    run_of(path: CI, event: "pull_request"),
    run_of(path: CI, sha: OTHER_SHA),
    run_of(path: CI, head: "fork/repo"),
    run_of(path: CI, repository: "fork/repo"),
    run_of(path: LINT, branch: "feature"),
    run_of(path: LINT, event: "workflow_dispatch"),
    run_of(path: LINT, sha: OTHER_SHA),
    run_of(path: LINT, head: "fork/repo"),
    run_of(path: LINT, repository: "fork/repo"),
  ]
  let decision = release_gate.decide(facts(strays))?
  assert ! decision.publish
  assert release_gate.decide(facts(strays, trigger: .Dispatched, others: [summary("test")])) is Err(_)
  # A red stray beside the real green runs changes nothing either.
  let mixed = [run_of(path: CI, conclusion: .Failure, head: "fork/repo"), run_of(path: CI), run_of(path: LINT)]
  assert release_gate.decide(facts(mixed))?.publish
  let other_workflow = [run_of(path: ".github/workflows/other.yml"), run_of(path: LINT)]
  assert ! release_gate.decide(facts(other_workflow))?.publish
}

# A native workflow is required exactly like a GitHub one: the run's `path` must be the required file.
pure native_facts(
  runs: List[release_gate.Run],
  required: List[Str] = [NATIVE],
  sha: Str = SHA,
) -> release_gate.Facts {
  release_gate.Facts(
    trigger: .Completion,
    repository: REPOSITORY,
    sha:,
    branch: "main",
    workflow: "release",
    required:,
    runs:,
    others: [],
    tag_exists: false,
  )
}

test test_a_native_workflow_is_proved_by_the_same_rules_as_a_github_one {
  assert release_gate.decide(native_facts([run_of(path: NATIVE)]))?.publish
  # Newest attempt decides, and a skipped, cancelled, failed or unfinished newest attempt does not pass.
  assert release_gate.decide(native_facts([run_of(path: NATIVE, conclusion: .Failure), run_of(path: NATIVE, number: 2)]))?.publish
  assert release_gate.decide(native_facts([run_of(path: NATIVE), run_of(path: NATIVE, number: 2, conclusion: .Failure)])) is Err(_)
  let blocked: List[release_gate.Conclusion] = [.Skipped, .Cancelled, .Neutral, .TimedOut, .Failure]
  for outcome in blocked {
    assert release_gate.decide(native_facts([run_of(path: NATIVE, conclusion: outcome)])) is Err(_)
  }

  assert ! release_gate.decide(native_facts([run_of(path: NATIVE, status: .InProgress, conclusion: null)]))?.publish
  # Another commit, branch, event, repository or fork never counts.
  let strays = [
    run_of(path: NATIVE, sha: OTHER_SHA),
    run_of(path: NATIVE, branch: "feature"),
    run_of(path: NATIVE, event: "pull_request"),
    run_of(path: NATIVE, head: "fork/repo"),
    run_of(path: NATIVE, repository: "fork/repo"),
  ]
  assert ! release_gate.decide(native_facts(strays))?.publish
  assert ! release_gate.decide(native_facts([run_of(path: NATIVE, sha: SHA)], sha: OTHER_SHA))?.publish
}

test test_a_run_of_one_workflow_directory_never_satisfies_the_other {
  let github_test = ".github/workflows/test.yml"
  # A green run of the GitHub file does not prove the native file, and the reverse.
  assert ! release_gate.decide(native_facts([run_of(path: github_test)]))?.publish
  assert ! release_gate.decide(native_facts([run_of(path: github_test)], required: [github_test, NATIVE]))?.publish
  assert ! release_gate.decide(native_facts([run_of(path: NATIVE)], required: [github_test]))?.publish
  assert ! release_gate.decide(native_facts([run_of(path: NATIVE)], required: [github_test, NATIVE]))?.publish
  # A red run of the other family does not fail this one, and each family needs its own green run.
  assert release_gate.decide(native_facts([run_of(path: github_test, conclusion: .Failure), run_of(path: NATIVE)]))?.publish
  assert release_gate.decide(native_facts([run_of(path: github_test), run_of(path: NATIVE)], required: [github_test, NATIVE]))?.publish
  assert release_gate.decide(
    native_facts([run_of(path: github_test), run_of(path: NATIVE, conclusion: .Failure)], required: [github_test, NATIVE]),
  ) is Err(_)
}

test test_the_highest_run_number_then_attempt_decides {
  let newer_red = [run_of(path: CI, number: 1), run_of(path: CI, number: 2, conclusion: .Failure), run_of(path: LINT)]
  assert release_gate.decide(facts(newer_red)) is Err(_)
  let newer_green = [run_of(path: CI, number: 1, conclusion: .Failure), run_of(path: CI, number: 2), run_of(path: LINT)]
  assert release_gate.decide(facts(newer_green))?.publish
  let rerun_green = [
    run_of(path: CI, number: 3, attempt: 2),
    run_of(path: CI, number: 3, attempt: 1, conclusion: .Failure),
    run_of(path: LINT),
  ]
  assert release_gate.decide(facts(rerun_green))?.publish
  let rerun_red = [
    run_of(path: CI, number: 3, attempt: 1),
    run_of(path: CI, number: 3, attempt: 2, conclusion: .Failure),
    run_of(path: LINT),
  ]
  assert release_gate.decide(facts(rerun_red)) is Err(_)
  let rerunning = [
    run_of(path: CI, number: 3, attempt: 1),
    run_of(path: CI, number: 3, attempt: 2, status: .InProgress, conclusion: null),
    run_of(path: LINT),
  ]
  assert ! release_gate.decide(facts(rerunning))?.publish
}

test test_an_existing_release_tag_skips_whatever_the_runs_say {
  let triggers: List[release_gate.Trigger] = [.Completion, .Dispatched]
  for trigger in triggers {
    let released = release_gate.decide(facts(green(), trigger:, others: [summary("test")], tag_exists: true))?
    assert ! released.publish
    assert ! release_gate.decide(facts([], trigger:, tag_exists: true))?.publish
    assert ! release_gate.decide(facts([run_of(path: CI, conclusion: .Failure)], trigger:, tag_exists: true))?.publish
  }

  assert release_gate.release_tag(SHA) == f"release-{SHA}"
}

test test_dispatch_also_needs_every_other_run_of_the_commit_green {
  let healthy = [
    summary("test"),
    summary("lint"),
    summary("setup action", conclusion: .Skipped),
    summary("docs", conclusion: .Neutral),
    summary("release", conclusion: .Failure),
  ]
  assert release_gate.decide(facts(green(), trigger: .Dispatched, others: healthy))?.publish
  assert release_gate.decide(facts(green(), trigger: .Dispatched, others: [])) is Err(_)
  assert release_gate.decide(facts(green(), trigger: .Dispatched, others: [summary("release", conclusion: .Failure)])) is Err(_)
  assert release_gate.decide(
    facts(green(), trigger: .Dispatched, others: [summary("test"), summary("mutation", conclusion: .Failure)]),
  ) is Err(_)
  assert release_gate.decide(
    facts(
      green(),
      trigger: .Dispatched,
      others: [summary("test"), summary("mutation", status: .InProgress, conclusion: null)],
    ),
  ) is Err(_)
  assert release_gate.decide(
    facts(green(), trigger: .Dispatched, others: [summary("test"), summary("mutation", conclusion: .Cancelled)]),
  ) is Err(_)
  # A completion trigger never reads the other runs.
  assert release_gate.decide(facts(green(), others: [summary("mutation", conclusion: .Failure)]))?.publish
}

test test_inputs_are_validated_at_the_boundary {
  assert release_gate.parse_trigger("workflow_run") is Ok(_)
  assert release_gate.parse_trigger("workflow_dispatch") is Ok(_)
  assert release_gate.parse_trigger("push") is Err(_)
  assert release_gate.parse_trigger("") is Err(_)
  assert release_gate.parse_required("\n  .github/workflows/ci.yml\n\n.github/workflows/lint.yaml\n")? == [
    CI,
    ".github/workflows/lint.yaml",
  ]
  assert release_gate.parse_required("") is Err(_)
  assert release_gate.parse_required("  \n\n") is Err(_)
  assert release_gate.parse_required(f"{CI}\n{NATIVE}")? == [CI, NATIVE]
  assert release_gate.parse_required(".niceforge/workflows/test.yaml")? == [".niceforge/workflows/test.yaml"]
  assert release_gate.parse_required(".niceforge/workflows/test.yml\n.niceforge/workflows/test.yml") is Err(_)
  assert release_gate.parse_required(".niceforge/test.yml") is Err(_)
  assert release_gate.parse_required(".niceforge/workflows/../test.yml") is Err(_)
  assert release_gate.parse_required(".niceforge/workflows/sub/test.yml") is Err(_)
  assert release_gate.parse_required(".other/workflows/test.yml") is Err(_)
  assert release_gate.parse_required("ci.yml") is Err(_)
  assert release_gate.parse_required(".github/workflows/../ci.yml") is Err(_)
  assert release_gate.parse_required(".github/workflows/ci.yml\n.github/workflows/ci.yml") is Err(_)
  let short = release_gate.Facts(
    trigger: .Completion,
    repository: REPOSITORY,
    sha: "abc123",
    branch: "main",
    workflow: "release",
    required: [CI],
    runs: [],
    others: [],
    tag_exists: false,
  )
  assert release_gate.decide(short) is Err(_)
}

test test_github_run_listings_decode_into_the_declared_records {
  let page = json.decode(
    """{"total_count": 2, "workflow_runs": [
    {"path": ".github/workflows/ci.yml", "head_sha": "abc", "head_branch": "main", "event": "push", "run_number": 7, "run_attempt": 1,
     "status": "in_progress", "conclusion": null, "repository": {"full_name": "owner/repo", "id": 1}, "head_repository": {"full_name": "owner/repo"}},
    {"path": ".github/workflows/lint.yml", "head_sha": "abc", "head_branch": "main", "event": "push", "run_number": 8, "run_attempt": 2,
     "status": "completed", "conclusion": "timed_out", "repository": {"full_name": "owner/repo"}, "head_repository": null}
  ]}""",
  )?.require(release_gate.RunPage)?
  assert page.workflow_runs[0].status == .InProgress
  assert page.workflow_runs[1].conclusion == .TimedOut
  assert json.decode("""[{"name": "test", "status": "teleported", "conclusion": null}]""")?.require(List[release_gate.Summary]) is Err(_)
}

test test_a_dispatched_release_passes_beside_its_own_unfinished_run {
  let page = json.decode(
    """{"total_count": 3, "workflow_runs": [
    {"name": "release", "status": "in_progress", "conclusion": null, "id": 3},
    {"name": "ci", "status": "completed", "conclusion": "success", "id": 2},
    {"name": "lint", "status": "completed", "conclusion": "success", "id": 1}
  ]}""",
  )?.require(release_gate.SummaryPage)?
  assert release_gate.decide(facts(green(), trigger: .Dispatched, others: page.workflow_runs))?.publish
}
