Prefix: BLIB
Next: 24
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/github-actions-report .github/workflows/lint.yml and test.yml (bleep test.yml/lint.yml and laputa-ui-dashboard ci.yml already use the setup action at v0.15.0)
- **Problem:** The setup action runs in container jobs since v0.13.0 (PR #91): its steps call "$GITHUB_ACTION_PATH/buildlib" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. bleep and laputa-ui-dashboard now use laputa-systems/buildlib/setup@v0.15.0 for their Alpine pnpm jobs. joshuarli/github-actions-report still checks out buildlib v0.9.0 in lint.yml and test.yml and runs setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** Replace github-actions-report's "Check out buildlib" and "Install owned tools" steps in lint.yml and test.yml with laputa-systems/buildlib/setup at a release that contains the container fix (v0.13.0 or later; bleep and laputa-ui-dashboard use v0.15.0) with tools node and lock .github/tools.lock.json, keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-19 · P2 · The Python library has no active consumer and can be deleted once its tests are XSH

- **Area:** Migration
- **Where:** `src/buildlib/*.py`, `tests/*.py`, `benchmarks/`, `scripts/`, `bootstrap/buildlib-run`, `bootstrap/python.lock`, `setup/buildlib`, `setup/action.yml` (`executor: python`), `pyproject.toml`, `uv.lock`
- **Problem:** The build repositories, niceforge, usr and stuff's images run on the XSH modules (2026-12-22). crabc's port (crabc #63) waits for the owner to accept a new core image ID. The remaining users each pin a published wheel, which stays available after the source is gone: crabc and tf (0.1.0), python-build (0.2.0), sc4 (macOS-only), zig-build's `spike/ownership`, stuff's `docker/musl` (a commit-pinned source archive), and the paused chromium-build and manganese. github-actions-report runs v0.9.0's setup command (BLIB-11). But most XSH modules are tested only by pytest files, several of which compare them with the Python functions, so deleting the library now would delete that coverage.
- **Recommendation:** First give every XSH module and shipped entry point native tests and package the release with XSH (branch `test/native-xsh-suite`). Before deleting anything, meet the owner's condition of 2026-12-22 that the port must not weaken verification: disabling any refusal check in a shipped module fails a native test, or the check is recorded as unreachable; `make coverage` runs on `xsht test --cov`; and a repeatable mutation check over the XSH modules replaces mutmut (stuff STUF-233). Then delete the Python library, its tests, the wheel, the `python` executor and mutmut in one release. A consumer rolls back by pinning the release before it. If python-build ever needs a change in its helpers, move them into its `buildsys/` then. Move stuff's `docker/musl` to the XSH installer when that image is next rebuilt.
- **Fix with:** delete
- **Effort:** L

### BLIB-23 · P2 · Laputa's C build module has one owner outside Buildlib, so git-build cannot use it

- **Area:** Build graphs
- **Where:** laputa pm/make.xsh (1,405 lines; imports only pm/env.xsh, for pkg-config settings) and its 32 recipe files; git-build scripts/build-tls.sh, Dockerfile; src/buildlib/xsh/check_graph.xsh
- **Problem:** Laputa has a typed C and C++ build module with inputs, outputs, depfiles and command stamps. Buildlib's task runner has none of these, and git-build still builds curl and Git by running upstream configure and make from shell. The owner approved one shared engine on 2026-12-22 (docs/roadmap.md, One C build engine).
- **Recommendation:** Move the module to Buildlib with its tests (laputa tests/pm/pm_make.xsh) and pass the pkg-config settings in instead of importing pm.env. Laputa consumes it through its pinned Buildlib release and deletes its copy. Carry cache invalidation with the module. Laputa's artifact keys leave out the executor, and a person bumps `pm/policy.xsh::BUILD_EPOCH` when a build change can alter payloads; a Buildlib release cannot bump it. So the module exports its own build-semantics epoch, Laputa puts that epoch in the artifact key of every package whose recipe uses the module, and a Buildlib test over fixture graphs fails when the generated commands or outputs change without a new epoch. Prove it with a test in Laputa: a module change that alters a payload must miss the cache, and one that cannot must hit it. Also add the module's digest to PM's executor provenance, which hashes only files under pm/; that is a record, not a safeguard. Adding the epoch changes the keys of those packages once. Compare payloads of a small C package and the Linux package before and after. Then port libcurl's build in git-build, comparing the archive's symbols, the linked git-remote-http and the existing tests with the make build, and only then Git itself. Accept when both repositories build through the module and the replaced code is gone. Stop and report if git-build does not get simpler. Reuse check_graph's ordering if it fits, so there are not two schedulers.
- **Fix with:** reference-parity
- **Effort:** L
- **Blocked by:** BLIB-19, external: Laputa reaches SH1

### BLIB-14 · P3 · The mold layout says `.tar.gz` releases still match, and lock validation rejects them

- **Area:** tools, lock validation, mold
- **Where:** `match_asset` in `src/buildlib/tools.py` (the mold pattern accepts `tar.(xz|gz)`) and the layout docstring above it ("releases made before mold switched to tar.xz carry `.tar.gz` and still match"); `asset_name` for the mold layout, which `load_lock` compares each locked asset name against and which returns only `.tar.xz`
- **Problem:** A lock that pins a `.tar.gz` mold release, which the docstring and `match_asset` say is supported, fails `load_lock` with `tools.mold.assets.<triple>: name 'mold-3.0.0-<arch>-linux-musl.tar.gz' != '...tar.xz'`. usr hit this on 2026-12-05: its lock was valid under 0.12.0 and rejected by main after #86, and its CI failed until the lock moved to the `.tar.xz` release. A consumer upgrading buildlib with an older mold pin gets a hard failure on every command that reads the lock, while the code that would accept the asset is unreachable.
- **Recommendation:** Make the two rules agree: either validation accepts whichever of the two suffixes the locked asset carries (and extraction handles both), or `match_asset` and the docstring drop `.tar.gz`. Cover the chosen rule with a `load_lock` test on a `.tar.gz` mold entry.
- **Fix with:** single-source-of-truth
- **Effort:** S

### BLIB-15 · P3 · `tools lock` cannot replace a locked entry that the current version rejects

- **Area:** tools, lock generation, CLI
- **Where:** `write_lock` in `src/buildlib/tools.py` (lines 424-431), which calls `load_lock(path)` on the existing file before writing the regenerated entry
- **Problem:** `buildlib tools lock TOOL --tag TAG --lock FILE` validates the whole existing lock before replacing TOOL's entry. When the entry to be replaced is the one the new buildlib version rejects, the command fails with that entry's validation error and cannot perform the migration it exists for. Observed on 2026-12-05 moving usr's mold pin to the `.tar.xz` release under 0.13.0: the entry had to be generated into a scratch lock and spliced in by hand.
- **Recommendation:** When regenerating TOOL, do not validate TOOL's existing entry (validate every other entry as now), or validate the result instead of the input. Add a test that relocks a tool whose current entry is invalid.
- **Fix with:** none
- **Effort:** S

### BLIB-17 · P3 · An archive can redirect a symlink that was already in the destination

- **Area:** archive extraction, XSH safe_extract
- **Where:** `_remove_escaping_links` in `src/buildlib/archive.py` and `remove_escaping` in `src/buildlib/xsh/safe_extract.xsh`, which judge only the links the archive wrote
- **Problem:** Extracting into a non-empty destination can change where an existing link leads. With `keep -> q/..` already there and dangling, an archive that adds `q -> .` makes `keep` resolve to the destination's parent. `extract` succeeds, and every link the archive wrote is inside the destination.
- **Recommendation:** Decide whether `extract` promises anything about existing links. Either require an empty or new destination, or judge existing links that resolve through a written one; test both implementations.
- **Fix with:** none
- **Effort:** M

### BLIB-21 · P3 · The task runner keeps running independent steps after a failure

- **Area:** tasks
- **Where:** bootstrap/buildlib-tasks task_runner.xsh; stuff fleet/tasks.xsh lint graph (stuff #473 recorded the difference from Make)
- **Problem:** When one step of a task graph fails, the runner still runs the remaining independent steps, where Make stops scheduling. Local lint runs take longer after a failure and print errors past the first.
- **Recommendation:** Add a fail-fast option (default for interactive runs) that stops scheduling new steps after the first failure while letting running ones finish, with a test.
- **Fix with:** none
- **Effort:** S

### BLIB-22 · P3 · `vm.watch` reports only the first occurrence of a marker

- **Area:** vm.xsh
- **Where:** `vm.watch`; consumer Laputa `xinit/tests/fixtures/dhcp_vm_host.xsh` (`wait_for_count`)
- **Problem:** `vm.watch` returns on the first match of a marker in the console log. A harness that waits for a marker's second occurrence, such as Laputa's DHCP `nic` scenario waiting for the second `VMMARK state bound` after a carrier flap, keeps a private polling loop (about 12 lines, laputa #86).
- **Recommendation:** Add an occurrence count or a console byte offset to start from, and delete the consumer's loop.
- **Fix with:** none
- **Effort:** S

