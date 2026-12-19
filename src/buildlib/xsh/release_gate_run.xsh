##! `release-gate`: gather the facts about one commit from GitHub, decide with `release_gate.decide`
##! and print `publish=true` or `publish=false` on standard output for `$GITHUB_OUTPUT`. The reason
##! goes to standard error, as does any failure. Needs an authenticated `gh` (`GH_TOKEN`).
use release_gate

type Ref = {ref: Str}

proc exact_runs(repository: Str, sha: Str, branch: Str) -> Result[List[release_gate.Run], Error] {
  let response = run.capture --text gh api --method GET f"repos/{repository}/actions/runs" -f f"head_sha={sha}" -f \
    f"branch={branch}" -f event=push -f per_page=100
  guard response.status.ok else { fail f"cannot query the required workflow runs: {response.stderr.trim()}" }
  let page = json.decode(response.stdout)?.require(release_gate.RunPage)?
  guard page.total_count == page.workflow_runs.len() else { fail "incomplete workflow run response" }
  Ok(page.workflow_runs)
}

# The REST listing, because `gh run list` reports an unfinished run's conclusion as "" instead of
# null, and a dispatched release always finds its own unfinished run here.
proc commit_runs(repository: Str, sha: Str) -> Result[List[release_gate.Summary], Error] {
  let response = run.capture --text gh api --method GET f"repos/{repository}/actions/runs" -f f"head_sha={sha}" -f \
    per_page=100
  guard response.status.ok else { fail f"cannot query the commit's runs: {response.stderr.trim()}" }
  let page = json.decode(response.stdout)?.require(release_gate.SummaryPage)?
  guard page.total_count == page.workflow_runs.len() else { fail "incomplete commit run response" }
  Ok(page.workflow_runs)
}

# `matching-refs` answers 200 with a list, empty when nothing matches, so absence needs no error text.
proc tag_exists(repository: Str, tag: Str) -> Result[Bool, Error] {
  let response = run.capture --text gh api f"repos/{repository}/git/matching-refs/tags/{tag}"
  guard response.status.ok else { fail f"cannot verify that tag {tag} is absent: {response.stderr.trim()}" }
  let refs = json.decode(response.stdout)?.require(List[Ref])?
  let matches = [candidate for candidate in refs if candidate.ref == f"refs/tags/{tag}"]
  Ok(! matches.is_empty())
}

proc gather(
  repository: Str,
  sha: Str,
  branch: Str,
  trigger: release_gate.Trigger,
  workflow: Str,
  required: List[Str],
) -> Result[release_gate.Facts, Error] {
  let exists = tag_exists(repository, release_gate.release_tag(sha))?
  let runs = if exists { [] } else { exact_runs(repository, sha, branch)? }
  let others = if trigger == .Dispatched and ! exists { commit_runs(repository, sha)? } else { [] }
  Ok(release_gate.Facts(trigger:, repository:, sha:, branch:, workflow:, required:, runs:, others:, tag_exists: exists))
}

cli main(repository: Str, sha: Str, branch: Str, event: Str, workflow: Str, required: Str) {
  let trigger = release_gate.parse_trigger(event)?
  let paths = release_gate.parse_required(required)?
  let facts = gather(repository, sha, branch, trigger, workflow, paths)?
  let decision = release_gate.decide(facts)?
  eprint $decision.reason
  if decision.publish {
    print "publish=true"
  } else {
    print "publish=false"
  }
}
