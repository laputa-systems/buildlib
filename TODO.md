Prefix: BLIB
Next: 27
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/github-actions-report .github/workflows/lint.yml and test.yml (bleep test.yml/lint.yml and laputa-ui-dashboard ci.yml already use the setup action at v0.15.0)
- **Problem:** The setup action runs in container jobs since v0.13.0 (PR #91): its steps call "$GITHUB_ACTION_PATH/run" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. bleep and laputa-ui-dashboard now use laputa-systems/buildlib/setup@v0.15.0 for their Alpine pnpm jobs. joshuarli/github-actions-report still checks out buildlib v0.9.0 in lint.yml and test.yml and runs setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** Replace github-actions-report's "Check out buildlib" and "Install owned tools" steps in lint.yml and test.yml with laputa-systems/buildlib/setup at a release that contains the container fix (v0.13.0 or later; bleep and laputa-ui-dashboard use v0.15.0) with tools node and lock .github/tools.lock.json, keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-23 · P2 · Laputa's C build module has one owner outside Buildlib, so git-build cannot use it

- **Area:** Build graphs
- **Where:** laputa pm/make.xsh (1,405 lines; imports only pm/env.xsh, for pkg-config settings) and its 32 recipe files; git-build scripts/build-tls.sh, Dockerfile; src/buildlib/xsh/check_graph.xsh
- **Problem:** Laputa has a typed C and C++ build module with inputs, outputs, depfiles and command stamps. Buildlib's task runner has none of these, and git-build still builds curl and Git by running upstream configure and make from shell. The owner approved one shared engine on 2026-12-22 (docs/roadmap.md, One C build engine).
- **Recommendation:** Move the module to Buildlib with its tests (laputa tests/pm/pm_make.xsh) and pass the pkg-config settings in instead of importing pm.env. Laputa consumes it through its pinned Buildlib release and deletes its copy. Carry cache invalidation with the module. Laputa's artifact keys leave out the executor, and a person bumps `pm/policy.xsh::BUILD_EPOCH` when a build change can alter payloads; a Buildlib release cannot bump it. So the module exports its own build-semantics epoch, Laputa puts that epoch in the artifact key of every package whose recipe uses the module, and a Buildlib test over fixture graphs fails when the generated commands or outputs change without a new epoch. Prove it with a test in Laputa: a module change that alters a payload must miss the cache, and one that cannot must hit it. Also add the module's digest to PM's executor provenance, which hashes only files under pm/; that is a record, not a safeguard. Adding the epoch changes the keys of those packages once. Compare payloads of a small C package and the Linux package before and after. Then port libcurl's build in git-build, comparing the archive's symbols, the linked git-remote-http and the existing tests with the make build, and only then Git itself. Accept when both repositories build through the module and the replaced code is gone. Stop and report if git-build does not get simpler. Reuse check_graph's ordering if it fits, so there are not two schedulers.
- **Fix with:** reference-parity
- **Effort:** L
- **Blocked by:** external: Laputa reaches SH1

### BLIB-26 · P2 · An interrupted step can leave a background child that ignores INT or QUIT

- **Area:** Task runner, XSH runtime
- **Where:** `execute` in `src/buildlib/xsh/task_runner.xsh`; `test_an_interrupt_stops_the_running_step_starts_no_other_and_is_reported` in `tests/xsh/tasks_test.xsh`
- **Problem:** A shell without job control starts background commands that ignore INT and QUIT. When the runner forwards one of them, the shell exits and its child can stay: 1 to 3 of 10 interrupts on macOS arm64 with release 88bad0d5. HUP and TERM left none. The defect is in XSH's `wait_managed`; XSH branch `fix/interrupted-run-descendants` (63ed0d193) fixes it. Running the step with `spawn` and `wait` does not help and loses status 127 for a program that cannot start.
- **Recommendation:** Pin the first XSH release with the fix, then drop `ends_group` from the test so all four signals must leave no child.
- **Effort:** S

### BLIB-14 · P3 · The mold layout says `.tar.gz` releases still match, and lock validation rejects them

- **Area:** tools, lock validation, mold
- **Where:** `asset_version` in `src/buildlib/xsh/tool_lock.xsh` accepts `.tar.gz` for mold releases, while `asset_name` and `read_entry` in `src/buildlib/xsh/tool_cache.xsh` require the `.tar.xz` asset name; `docs/tools.md` says older releases shipped `.tar.gz` assets and locks require `.tar.xz`
- **Problem:** `tool_lock.lock_entry` accepts a mold release with `.tar.gz` assets, but the resulting lock is rejected by `tool_cache` validation: a lock that pins a `.tar.gz` mold release fails with `tools.mold.assets.<triple>: name 'mold-3.0.0-<arch>-linux-musl.tar.gz' != '...tar.xz'`. A consumer locking an older mold release gets a lock that every command rejects, while `asset_version`'s `.tar.gz` branch makes that lock look supported.
- **Recommendation:** Make the two rules agree: either validation accepts whichever of the two suffixes the locked asset carries (and extraction handles both), or `asset_version` and the documentation drop `.tar.gz`. Cover the chosen rule with a `tool_cache.validated_entries` test on a `.tar.gz` mold entry.
- **Fix with:** single-source-of-truth
- **Effort:** S

### BLIB-15 · P3 · `tools lock` cannot replace a locked entry that the current version rejects

- **Area:** tools, lock generation, CLI
- **Where:** `write_lock` in `src/buildlib/xsh/tool_lock.xsh`, which calls `tool_cache.validated_entries(destination)` on the existing file before writing the regenerated entry
- **Problem:** `buildlib tools lock TOOL --tag TAG --lock FILE` validates the whole existing lock before replacing TOOL's entry. When the entry to be replaced is the one the new buildlib version rejects, the command fails with that entry's validation error and cannot perform the migration it exists for. Observed on 2026-12-05 moving usr's mold pin to the `.tar.xz` release under 0.13.0 with the Python CLI; the XSH writer kept the same validation and `tool_lock_test.xsh` pins the refusal.
- **Recommendation:** When regenerating TOOL, do not validate TOOL's existing entry (validate every other entry as now), or validate the result instead of the input. Add a test that relocks a tool whose current entry is invalid.
- **Fix with:** none
- **Effort:** S

### BLIB-17 · P3 · An archive can redirect a symlink that was already in the destination

- **Area:** archive extraction, XSH safe_extract
- **Where:** `remove_escaping` in `src/buildlib/xsh/safe_extract.xsh`, which judges only the links the archive wrote
- **Problem:** Extracting into a non-empty destination can change where an existing link leads. With `keep -> q/..` already there and dangling, an archive that adds `q -> .` makes `keep` resolve to the destination's parent. `extract` succeeds, and every link the archive wrote is inside the destination.
- **Recommendation:** Decide whether `extract` promises anything about existing links. Either require an empty or new destination, or judge existing links that resolve through a written one, and test the chosen rule in `safe_extract_test.xsh`.
- **Fix with:** none
- **Effort:** M

### BLIB-21 · P3 · The task runner keeps running independent steps after a failure

- **Area:** tasks
- **Where:** `src/buildlib/xsh/task_runner.xsh`; stuff fleet/tasks.xsh lint graph (stuff #473 recorded the difference from Make)
- **Problem:** When one step of a task graph fails, the runner still runs the remaining independent steps, where Make stops scheduling. Local lint runs take longer after a failure and print errors past the first.
- **Recommendation:** Add a fail-fast option (default for interactive runs) that stops scheduling new steps after the first failure while letting running ones finish, with a test in `task_runner_test.xsh`.
- **Fix with:** none
- **Effort:** S

### BLIB-22 · P3 · `vm.watch` reports only the first occurrence of a marker

- **Area:** vm.xsh
- **Where:** `vm.watch`; consumer Laputa `xinit/tests/fixtures/dhcp_vm_host.xsh` (`wait_for_count`)
- **Problem:** `vm.watch` returns on the first match of a marker in the console log. A harness that waits for a marker's second occurrence, such as Laputa's DHCP `nic` scenario waiting for the second `VMMARK state bound` after a carrier flap, keeps a private polling loop (about 12 lines, laputa #86).
- **Recommendation:** Add an occurrence count or a console byte offset to start from, and delete the consumer's loop.
- **Fix with:** none
- **Effort:** S

### BLIB-24 · P3 · The setup workflow still runs two Python smoke scripts

- **Area:** CI
- **Where:** tests/fixtures/kache_smoke.py, tests/fixtures/selection_smoke.py; .github/workflows/setup.yml (six `python3` steps)
- **Problem:** These are the last Python files in the repository. They check the published setup action from the consumer's side, so they were kept when the implementation was deleted.
- **Recommendation:** Port both to XSH run by the runtime the action installs, keep every check, and delete the `python3` steps.
- **Fix with:** none
- **Effort:** S

### BLIB-25 · P3 · The bootstrap launcher has three untested failure paths

- **Area:** Bootstrap
- **Where:** bootstrap/; tests/xsh/bootstrap_test.xsh
- **Problem:** The audit before the Python removal found no native test for a cold download whose runtime digest does not match, two launchers publishing the runtime at the same time, or an unsupported host. The Python suite covered them for the retired launcher only.
- **Recommendation:** Add one test for each: nothing is published and the exit is non-zero on a wrong digest; two concurrent cold starts both succeed with one published runtime; an unsupported host is refused before any download.
- **Fix with:** none
- **Effort:** S
