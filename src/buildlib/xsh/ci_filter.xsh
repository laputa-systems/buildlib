##! CI path filtering, result aggregation and release selection, shared by the fleet's workflows.
##!
##!     xsh ci_filter.xsh -- changes TABLE
##!     xsh ci_filter.xsh -- release-since TABLE SHA
##!     xsh ci_filter.xsh -- aggregate [SKIPPABLE]
##!     xsh ci_filter.xsh -- paths TABLE PATH...
##!     xsh ci_filter.xsh -- action
##!
##! TABLE is the one checked-in table of a repository; its format is in ci-filter/example-table.txt. The
##! modes read the run's context from the environment GitHub Actions sets: GITHUB_EVENT_NAME,
##! GITHUB_REF, GITHUB_REPOSITORY and GITHUB_WORKFLOW_REF, plus CHANGES_BEFORE (the event's
##! `before`) for a push, CI_NEEDS (`toJSON(needs)`) for aggregate and GH_TOKEN for the `gh`
##! lookups.
##!
##! `changes` prints one `GROUP=true` or `GROUP=false` line per group the table declares,
##! then `groups=JSON` (an object of those booleans), ready for $GITHUB_OUTPUT. A pull
##! request's merge commit is diffed against its first parent, the base branch tip it was
##! merged into, which is the change since the merge base. A push is diffed against the tip it
##! replaced ($CHANGES_BEFORE) when that tip is its first parent, which is how a merged pull
##! request or a single commit lands, and the calling workflow's push run on that tip passed. A
##! filtered push therefore reports green only on top of a green tip, so it cannot hide a red
##! main. Any other event, a push to a tag, a push of several commits or a force-push, a tip
##! whose run failed, is still running or cannot be looked up, a failed diff and a path no rule
##! names all turn every group on: a filter that cannot tell what changed runs everything.
##! A changed table or workflow, an empty diff and non-UTF-8 paths also run every group.
##! A newly added table runs every group; an inaccessible or malformed preceding table fails.
##! The lookup needs `gh` and GH_TOKEN with actions: read.
##!
##! `release-since` decides whether a release workflow may skip SHA. It prints `skip=true` when
##! no path changed since the newest published release maps to any group, so the products would
##! be the same, and `skip=false` otherwise; `since=TAG` names the release compared with, empty
##! when there is none. It compares with that release's commit rather than SHA's parent, because
##! a release workflow can drop superseded waiting runs and a parent comparison could leave a
##! code change unreleased behind a prose commit. A manual dispatch, no published release, a
##! release commit that is not an ancestor of SHA, a failed lookup or diff and any path no rule
##! skips all print `skip=false`, with the reason on stderr. The commits must be in the
##! checkout's history (fetch-depth: 0), and the lookup needs `gh` and GH_TOKEN. A release tag
##! is `release-` and the 40-hex commit it was cut from.
##!
##! `aggregate` reduces the `result` of each job in CI_NEEDS to one verdict, for a check that
##! always reports. A job passes when it succeeded, or when it was skipped and SKIPPABLE (job
##! names separated by spaces, commas or newlines, or `*` for every job) names it. Failure,
##! cancellation, any other result, a skip nothing allowed, a SKIPPABLE name that is no job and
##! an empty set of jobs all fail the check.
##!
##! `paths` prints the `changes` lines for a change of exactly the named paths, for a
##! repository's own tests of its table.
##!
##! `action` is the entry of ci-filter/action.yml: it takes the mode and its inputs from
##! FILTER_MODE, FILTER_TABLE, FILTER_SHA and FILTER_SKIPPABLE.

const RELEASE_TAG = rx"^release-([0-9a-f]{40})$"

# A group becomes the name of a step output, so it is a plain word that is not the `groups` output.
const GROUP_NAME = rx"^[A-Za-z0-9_-]+$"

## Whether a run finished with success; nothing else counts.
export enum Outcome { Passed, NotPassed }

## A workflow run as GitHub lists it.
export type RunRow = {path: Str, status: Str, conclusion: Str?, run_number: Int, run_attempt: Int}

## One page of GitHub's run listing.
export type RunPage = {total_count: Int, workflow_runs: List[RunRow]}

## What a table rule does to the groups.
export enum Effect { EveryGroup, NoGroup, NamedGroups(List[Str]) }

## A path pattern and its effect. A pattern is a glob in which only `*` is special
## and it also crosses `/`.
export type Rule = {pattern: Str, effect: Effect}

## The declared groups and the rules, in file order.
export type Table = {groups: List[Str], rules: List[Rule]}

## A table that cannot be read: each variant names the line that is wrong.
export error TableError =
  NoGroups |
  GroupsAfterRules(line: Int) |
  BadGroups(line: Int) |
  BadRule(line: Int, text: Str) |
  UnsupportedGlob(line: Int, pattern: Str) |
  UndeclaredGroup(line: Int, group: Str)

## The event that started the run, as far as the filter tells them apart.
export enum Event { PullRequestEvent, PushEvent, DispatchEvent, OtherEvent(Str) }

## Where a pushed ref points.
export enum RefKind { Branch, Elsewhere(Str) }

## Why every group runs.
export enum Reason {
  NotAMergeCommit,
  NotABranchUpdate(Str),
  NotOnTheReplacedTip,
  NoParent,
  NoBase(Str),
  TipNotPassed(Str),
  NoWorkflow(Str),
  LookupFailed(Str),
  DiffFailed(Str),
}

## What a run is diffed against: its first parent, a pushed tip once that tip's
## run is known to have passed, or nothing, which runs everything.
export enum Plan { RunAll(Reason), BaseOfMerge, PushedOnto(Str) }

## What the mapping is taken from: the paths that differ from a revision, or
## every group on.
export enum Basis { RunAllGroups(Reason), Since(Str) }

## A workflow run of the lookup, newest by number and attempt.
export type Run = {path: Str, outcome: Outcome, number: Int, attempt: Int}

## What a job reported to the check that waits for it.
export enum JobResult { Succeeded, Skipped, Unfinished(Str) }

## One job a check waits for.
export type Job = {name: Str, result: JobResult}

## The jobs whose skip passes the check.
export enum Skippable { Every, Named(List[Str]) }

## A job as `toJSON(needs)` reports it; the other fields of an entry are not read.
export type Need = {result: Str}

## A release as `gh release list` reports it; a draft has no publication time.
export type ReleaseRow = {tagName: Str, isDraft: Bool, publishedAt: Str?}

## Why a release is published rather than skipped.
export enum Publishing {
  Manual,
  NoPriorRelease,
  NotDescended(Str),
  Unknown(Str),
  Changed(Str, List[Str]),
}

## Whether the Release workflow publishes, or skips because only the paths the table
## skips changed since the named release.
export enum Decision { Publish(Publishing), Skip(Str) }

## The command line.
export enum Action {
  Changes(Str),
  ReleaseSince(Str, Str),
  Aggregate(Skippable),
  Paths(Str, List[Str]),
  Inputs,
}

## Whether `path` matches `pattern`, where each `*` stands for any run of characters,
## `/` included.
export pure glob_matches(pattern: Str, path: Str) -> Bool {
  let pieces = pattern.split("*")
  return path == pattern when pieces.len() == 1
  let first = pieces[0]
  let last = pieces[-1]
  return false when ! path.starts_with(first) or ! path.ends_with(last)
  let end = path.byte_len() - last.byte_len()
  var at = first.byte_len()
  return false when end < at
  for middle in pieces[1..pieces.len() - 1] {
    guard let found = path.find(middle, start: at) else { return false }
    at = found + middle.byte_len()
    return false when at > end
  }

  true
}

pure effect_of(word: Str, groups: List[Str], line: Int) -> Result[Effect, Error] {
  return EveryGroup when word == "*"
  return NoGroup when word == "-"
  let named = word.split(",")
  for group in named {
    return Err(TableError.UndeclaredGroup(line:, group:)) when group not in groups
  }

  NamedGroups(named)
}

## Reads the table: `@groups NAME...` once, before the rules, then one `PATTERN GROUPS`
## rule per line, where GROUPS is `*` for every group, `-` for none or a
## comma-separated list. `#` starts a comment. A malformed rule, an undeclared group
## and a table without groups are errors.
export pure parse_table(text: Str) -> Result[Table, Error] {
  var groups = []
  var rules = []
  var line = 0
  for raw in text.lines() {
    line += 1
    let words = raw.split("#")[0].fields()
    continue when words.is_empty()
    if words[0] == "@groups" {
      return Err(TableError.BadGroups(line:)) when ! groups.is_empty() or words.len() == 1
      for name in words[1..] {
        return Err(TableError.BadGroups(line:)) when ! GROUP_NAME.matches(name) or name == "groups"
      }

      groups = words[1..]
      continue
    }

    return Err(TableError.GroupsAfterRules(line:)) when groups.is_empty()
    return Err(TableError.BadRule(line:, text: words.join(" "))) when words.len() != 2
    return Err(TableError.UnsupportedGlob(line:, pattern: words[0])) when "?" in words[0] or "[" in words[0]
    rules += [Rule(words[0], effect_of(words[1], groups, line)?)]
  }

  return Err(TableError.NoGroups("the table declares no @groups")) when groups.is_empty()
  Table(groups:, rules:)
}

## The groups one path touches: those of the first rule that matches it, and every
## group when no rule names it.
export pure groups_of(table: Table, path: Str) -> List[Str] {
  for rule in table.rules {
    continue when ! glob_matches(rule.pattern, path)
    return match rule.effect {
      EveryGroup => table.groups
      NoGroup => []
      NamedGroups(named) => named
    }
  }

  table.groups
}

## The groups some path touches, in the table's order.
export pure touched(table: Table, paths: List[Str]) -> List[Str] {
  var hit = []
  for path in paths {
    for group in groups_of(table, path) {
      hit += [group] when group not in hit
    }
  }

  [group for group in table.groups if group in hit]
}

## One `GROUP=true|false` line per declared group, then `groups=` and the same flags as a
## JSON object. A group name is a plain word, so it needs no escaping.
export pure report(table: Table, hit: List[Str]) -> List[Str] {
  let flags = [f"{group}={group in hit}" for group in table.groups]
  let object = [f"\"{group}\":{group in hit}" for group in table.groups].join(",")
  [@flags, f"groups={{{object}}}"]
}

## Reads GitHub's event name.
export pure event_of(name: Str) -> Event {
  match name {
    "pull_request" => PullRequestEvent
    "push" => PushEvent
    "workflow_dispatch" => DispatchEvent
    else => OtherEvent(name)
  }
}

## Reads a pushed ref.
export pure ref_kind(ref: Str) -> RefKind {
  if ref.starts_with("refs/heads/") { Branch } else { Elsewhere(ref) }
}

## What a run is diffed against. `merged` says the checked-out commit has a second
## parent; `parent` is its first parent, if any; `before` is the commit a push
## replaced.
export pure plan(event: Event, ref: RefKind, before: Str, merged: Bool, parent: Str?) -> Plan {
  match event {
    PullRequestEvent => if merged { BaseOfMerge } else { RunAll(NotAMergeCommit) }
    DispatchEvent => RunAll(NoBase("workflow_dispatch"))
    OtherEvent(name) => RunAll(NoBase(name))
    PushEvent => match ref {
      Elsewhere(name) => RunAll(NotABranchUpdate(name))
      Branch => {
        guard let tip = parent else { return RunAll(NoParent) }
        if tip == before { PushedOnto(tip) } else { RunAll(NotOnTheReplacedTip) }
      }
    }
  }
}

## Reads GitHub's status and conclusion of a run.
export pure outcome(status: Str, conclusion: Str?) -> Outcome {
  match [status, conclusion ?? ""] {
    ["completed", "success"] => .Passed
    else => .NotPassed
  }
}

## A run as the lookup reads it.
export pure run_of(row: RunRow) -> Run {
  {path: row.path, outcome: outcome(row.status, row.conclusion), number: row.run_number, attempt: row.run_attempt}
}

## Whether the newest run of the workflow among `runs` finished with success.
export pure newest_passed(runs: List[Run], workflow: Str) -> Bool {
  var newest: Run? = null
  for found in runs {
    continue when found.path != workflow
    if let current = newest {
      continue when found.number < current.number
      continue when found.number == current.number and found.attempt < current.attempt
    }

    newest = found
  }

  guard let latest = newest else { return false }
  latest.outcome == .Passed
}

## The tag of the newest published release: the latest publication time among the
## non-draft `release-SHA` tags.
export pure newest_release(rows: List[ReleaseRow]) -> Str? {
  var newest: ReleaseRow? = null
  for row in rows {
    continue when row.isDraft or ! RELEASE_TAG.matches(row.tagName)
    guard let published = row.publishedAt else { continue }
    if let current = newest {
      continue when published <= (current.publishedAt ?? "")
    }

    newest = row
  }

  guard let found = newest else { return null }
  found.tagName
}

## The commit a `release-SHA` tag names.
export pure release_commit(tag: Str) -> Str {
  RELEASE_TAG.captures(tag)[1]
}

## Skip when none of the paths changed since the release maps to a group.
export pure decide(table: Table, tag: Str, paths: List[Str]) -> Decision {
  let hit = [path for path in paths if ! groups_of(table, path).is_empty()]
  if hit.is_empty() { Skip(tag) } else { Publish(Changed(tag, hit)) }
}

## Reads GitHub's result of a job.
export pure job_result(text: Str) -> JobResult {
  match text {
    "success" => Succeeded
    "skipped" => Skipped
    else => Unfinished(text)
  }
}

## Reads `toJSON(needs)`: an object with one entry per job.
export pure parse_needs(text: Str) -> Result[List[Job], Error] {
  let needs = json.decode(text)?.require(Map[Need])?
  [Job(name: item.key, result: job_result(item.value.result)) for item in needs]
}

## Reads the names of the skippable jobs, separated by spaces, commas or newlines; `*` is
## every job.
export pure parse_skippable(text: Str) -> Skippable {
  let names = text.replace(",", with: " ").fields()
  if "*" in names { Every } else { Named(names) }
}

## The jobs that fail the check, one line each: failed, cancelled, without a result, or
## skipped when nothing allows it. A skippable name that is no job fails too, so a list
## cannot go stale, and so does an empty list of jobs.
export pure problems(jobs: List[Job], skippable: Skippable) -> List[Str] {
  return ["no jobs to wait for"] when jobs.is_empty()
  collect {
    if let Named(names) = skippable {
      for name in names {
        yield f"{name} is skippable but is not a job" when [job for job in jobs if job.name == name].is_empty()
      }
    }

    for job in jobs {
      match job.result {
        Succeeded => {}
        Skipped => {
          match skippable {
            Every => {}
            Named(names) => yield f"{job.name} was skipped, but nothing allows it" when job.name not in names
          }
        }
        Unfinished(text) => yield if text == "" { f"{job.name} has no result" } else { f"{job.name} {text}" }
      }
    }
  }
}

## Describes why every group runs.
export pure describe(reason: Reason) -> Str {
  match reason {
    NotAMergeCommit => "the pull request checkout is not a merge commit"
    NotABranchUpdate(name) => f"a push to {name} is not a branch update"
    NotOnTheReplacedTip => "the push does not land on the tip it replaced"
    NoParent => "the pushed commit has no parent"
    NoBase(event) => f"a {event} event has no base to diff"
    TipNotPassed(workflow) => f"{workflow} has no passing push run on the tip it replaced"
    NoWorkflow(ref) => f"cannot tell which workflow's run to look up from {ref}"
    LookupFailed(message) => f"cannot look up the tip's run: {message}"
    DiffFailed(message) => f"cannot list the changed paths: {message}"
  }
}

## Describes why a release is published.
export pure describe_publishing(reason: Publishing) -> Str {
  match reason {
    Manual => "a manual dispatch always publishes"
    NoPriorRelease => "there is no published release to compare with"
    NotDescended(tag) => f"{tag} is not an ancestor of this commit"
    Unknown(message) => f"cannot compare with the last release: {message}"
    Changed(tag, paths) => f"{paths.len()} path(s) changed since {tag}, first {paths[0]}"
  }
}

## The workflow file a `GITHUB_WORKFLOW_REF` of this repository names, such as
## `owner/repo/.github/workflows/ci.yml@refs/heads/main`.
export pure workflow_path(ref: Str, repository: Str) -> Str? {
  let prefix = f"{repository}/"
  return null when repository == "" or ! ref.starts_with(prefix)
  let rest = ref.byte_slice(prefix.byte_len())
  guard let at = rest.find("@") else { return null }
  return null when at == 0
  rest.byte_slice(0, at)
}

## Reads the command line.
export pure command(arguments: List[Str]) -> Result[Action, Error] {
  guard ! arguments.is_empty() else { fail "expected changes, release-since, aggregate or paths" }
  let rest = arguments[1..]
  match arguments[0] {
    "changes" if rest.len() == 1 => Changes(rest[0])
    "release-since" if rest.len() == 2 => ReleaseSince(rest[0], rest[1])
    "aggregate" if rest.is_empty() => Aggregate(Named([]))
    "aggregate" if rest.len() == 1 => Aggregate(parse_skippable(rest[0]))
    "paths" if ! rest.is_empty() => Paths(rest[0], rest[1..])
    "action" if rest.is_empty() => Inputs
    else => fail "expected changes TABLE, release-since TABLE SHA, aggregate [SKIPPABLE], paths TABLE PATH... or action"
  }
}

## The mode the composite action's inputs name, with the inputs that mode needs.
export pure from_inputs(mode: Str, table: Str, sha: Str, skippable: Str) -> Result[Action, Error] {
  match mode {
    "changes" if table != "" => Changes(table)
    "release-since" if table != "" and sha != "" => ReleaseSince(table, sha)
    "aggregate" => Aggregate(parse_skippable(skippable))
    else => fail "the mode is changes with a table, release-since with a table and a sha, or aggregate"
  }
}

proc load(path: Str) [fs, error] -> Result[Table, Error] {
  parse_table(fp"{path}".read_text()?)
}

proc git(...arguments: List[Str]) [process, error] -> Result[Str] {
  let response = run.capture --text git -c core.quotepath=off @arguments
  guard response.status.ok else { fail f"git {arguments.join(" ")} failed: {response.stderr.trim()}" }
  response.stdout
}

proc api(path: Str) [process, error] -> Result[Str] {
  let response = run.capture --text gh api --method GET $path
  guard response.status.ok else { fail f"cannot query {path}: {response.stderr.trim()}" }
  response.stdout
}

# Whether the workflow's push run on the commit passed.
proc passed_on(repository: Str, workflow: Str, commit: Str) [process, error] -> Result[Bool, Error] {
  let page = json.decode(api(f"repos/{repository}/actions/runs?head_sha={commit}&event=push&per_page=100")?)?.require(RunPage)?
  guard page.total_count == page.workflow_runs.len() else { fail f"incomplete run list for {commit}" }
  newest_passed([run_of(row) for row in page.workflow_runs], workflow)
}

# The commit a revision names, if it names one. `rev-parse --verify` exits 1 for a revision the
# checked-out commit lacks, so the exit status decides, not whether the command ran.
proc resolve(revision: Str) [process, error] -> Str? {
  let found = run.capture --text git rev-parse --verify --quiet $revision
  if found.status.ok { found.stdout.trim() } else { null }
}

# What the run's own workflow ran against, from the environment GitHub sets.
proc basis() [process, env, error] -> Basis {
  let merged = resolve("HEAD^2") != null
  let event = event_of(env.get("GITHUB_EVENT_NAME") ?? "")
  let ref = ref_kind(env.get("GITHUB_REF") ?? "")
  match plan(event, ref, env.get("CHANGES_BEFORE") ?? "", merged, resolve("HEAD^1")) {
    RunAll(reason) => RunAllGroups(reason)
    BaseOfMerge => Since("HEAD^1")
    PushedOnto(tip) => {
      let repository = env.get("GITHUB_REPOSITORY") ?? ""
      let named = env.get("GITHUB_WORKFLOW_REF") ?? ""
      guard let workflow = workflow_path(named, repository) else { return RunAllGroups(NoWorkflow(named)) }
      match passed_on(repository, workflow, tip) {
        Ok(passed) => if passed { Since(tip) } else { RunAllGroups(TipNotPassed(workflow)) }
        Err(failure) => RunAllGroups(LookupFailed(failure.message))
      }
    }
  }
}

# The tag of the newest published release, if there is one.
proc newest_published(repository: Str) [process, error] -> Result[Str?, Error] {
  let response = run.capture --text gh release list --repo $repository --limit 100 --json tagName,isDraft,publishedAt
  guard response.status.ok else { fail f"cannot list releases: {response.stderr.trim()}" }
  newest_release(json.decode(response.stdout)?.require()?)
}

proc compare_with_release(table: Table, repository: Str, sha: Str) [process, error] -> Result[Decision, Error] {
  guard let tag = newest_published(repository)? else { return Ok(Publish(NoPriorRelease)) }
  let base = release_commit(tag)
  let ancestry = run.capture --text git merge-base --is-ancestor $base $sha
  return Ok(Publish(NotDescended(tag))) when ancestry.status.exited_with(1)
  guard ancestry.status.ok else { fail f"cannot relate {base} to {sha}: {ancestry.stderr.trim()}" }
  Ok(decide(table, tag, changed(base, sha)?))
}

proc release_decision(table: Table, sha: Str) [process, env, error] -> Decision {
  let event = event_of(env.get("GITHUB_EVENT_NAME") ?? "")
  return Publish(Manual) when event == DispatchEvent
  match compare_with_release(table, env.get("GITHUB_REPOSITORY") ?? "", sha) {
    Ok(decision) => decision
    Err(failure) => Publish(Unknown(failure.message))
  }
}

proc print_lines(lines: List[Str]) [io] {
  for line in lines {
    print $line
  }
}

pure nul_paths(data: Bytes) -> Result[List[Str], Error] {
  return [] when data.is_empty()
  let fields = data.split(bytes.from_ints([0])?)
  fail "unterminated Git path list" unless fields[-1].is_empty()
  var result = []
  for field in fields[..fields.len() - 1] {
    fail "empty Git path" when field.is_empty()
    result += [field.utf8()?]
  }

  result
}

proc changed(base: Str, head: Str) [process, error] -> Result[List[Str]] {
  let response = run.capture --bytes git diff --name-only -z --no-renames --no-ext-diff --no-textconv $base $head --
  guard response.status.ok else { fail f"git diff failed: {response.stderr.decode_lossy().trim()}" }
  nul_paths(response.stdout)
}

proc tracked_table(path: Str) [fs, process, error] -> Result[Str, Error] {
  let file = fp"{path}"
  fail "the filter table is not a regular file" unless file.is_file()?
  let top = git("rev-parse", "--show-toplevel")?.lines()
  fail "cannot determine the repository root" unless top.len() == 1
  let root = fp"{top[0]}".resolve()?
  let relative = file.resolve()?.strip_prefix(root)?
  let literal = f":(literal){path}"
  let indexed = run.capture --bytes git ls-files --full-name --error-unmatch -z -- $literal
  fail "the filter table is not a tracked path" unless indexed.status.ok
  let paths = nul_paths(indexed.stdout)?
  fail "the filter table path is ambiguous" unless paths == [f"{relative}"]
  let clean = run.capture --bytes git diff --quiet --no-ext-diff HEAD -- $literal
  fail "the filter table has uncommitted changes" unless clean.status.ok
  Ok(paths[0])
}

proc previous_table(base: Str, path: Str) [process, error] -> Result[Table?, Error] {
  let literal = f":(top,literal){path}"
  let found = run.capture --bytes git ls-tree --full-tree -z $base -- $literal
  fail "cannot inspect the preceding filter table" unless found.status.ok
  return Ok(null) when found.stdout.is_empty()
  Ok(parse_table(git("show", f"{base}:{path}")?)?)
}

proc mapping(table: Table, path: Str, source: Basis) [fs, process, error, io] {
  match source {
    Since(base) => {
      let table_path = tracked_table(path)?
      guard let old = previous_table(base, table_path)? else {
        print_lines(report(table, table.groups))
        return
      }
      let groups = table.groups + [group for group in old.groups if group not in table.groups]
      let combined = Table(groups:, rules: table.rules)
      match changed(base, "HEAD") {
        Ok(paths) => {
          let protected = [entry for entry in paths if entry == table_path or entry in [".github", ".github/workflows"] or entry.starts_with(".github/workflows/")]
          if paths.is_empty() or ! protected.is_empty() {
            print_lines(report(combined, groups))
          } else {
            print_lines(report(table, touched(table, paths)))
          }
        }
        Err(failure) => {
          eprint f"ci_filter: {describe(DiffFailed(failure.message))}; running everything"
          print_lines(report(combined, groups))
        }
      }
    }
    RunAllGroups(reason) => {
      eprint f"ci_filter: {describe(reason)}; running everything"
      print_lines(report(table, table.groups))
    }
  }
}

proc verdict(skippable: Skippable) [env, error, io] {
  let found = problems(parse_needs(env.get("CI_NEEDS") ?? "")?, skippable)
  for problem in found {
    eprint f"not ok: {problem}"
  }

  exit 1 when ! found.is_empty()
}

proc perform(action: Action) [fs, process, env, error, io] {
  match action {
    Inputs => perform(from_inputs(env.get("FILTER_MODE") ?? "", env.get("FILTER_TABLE") ?? "", env.get("FILTER_SHA") ?? "", env.get("FILTER_SKIPPABLE") ?? "")?)
    Changes(path) => mapping(load(path)?, path, basis())
    ReleaseSince(path, sha) => match release_decision(load(path)?, sha) {
      Skip(tag) => {
        print "skip=true"
        print f"since={tag}"
      }
      Publish(reason) => {
        eprint f"ci_filter: publishing: {describe_publishing(reason)}"
        print "skip=false"
      }
    }
    Aggregate(skippable) => verdict(skippable)
    Paths(path, paths) => {
      let table = load(path)?
      print_lines(report(table, touched(table, paths)))
    }
  }
}

proc main(...arguments: List[Str]) [fs, process, env, error, io] {
  perform(command(arguments)?)
}
