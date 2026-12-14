Prefix: BLIB
Next: 17
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/bleep .github/workflows/test.yml and lint.yml; laputa-systems/laputa-ui-dashboard .github/workflows/ci.yml; joshuarli/github-actions-report#5
- **Problem:** The setup action now runs in container jobs: its steps call "$GITHUB_ACTION_PATH/buildlib" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. No release carries the change yet. bleep, laputa-ui-dashboard and github-actions-report#5 run their pnpm jobs on Alpine and still check out buildlib v0.9.0 and run setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** After a buildlib release that contains the container fix, replace each consumer's "Check out buildlib" and "Install owned tools" steps with laputa-systems/buildlib/setup at the release SHA (tools: git node, lock: .github/tools.lock.json), keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-14 · P3 · The mold layout says `.tar.gz` releases still match, and lock validation rejects them

- **Area:** tools, lock validation, mold
- **Where:** `match_asset` in `src/buildlib/tools.py` (the mold pattern accepts `tar.(xz|gz)`) and the layout docstring above it ("releases made before mold switched to tar.xz carry `.tar.gz` and still match"); `asset_name` for the mold layout, which `load_lock` compares each locked asset name against and which returns only `.tar.xz`
- **Problem:** A lock that pins a `.tar.gz` mold release, which the docstring and `match_asset` say is supported, fails `load_lock` with `tools.mold.assets.<triple>: name 'mold-3.0.0-<arch>-linux-musl.tar.gz' != '...tar.xz'`. usr hit this on 2026-12-05: its lock was valid under 0.12.0 and rejected by main after #86, and its CI failed until the lock moved to the `.tar.xz` release. A consumer upgrading buildlib with an older mold pin gets a hard failure on every command that reads the lock, while the code that would accept the asset is unreachable.
- **Recommendation:** Make the two rules agree: either validation accepts whichever of the two suffixes the locked asset carries (and extraction handles both), or `match_asset` and the docstring drop `.tar.gz`. Cover the chosen rule with a `load_lock` test on a `.tar.gz` mold entry.
- **Fix with:** single-source-of-truth
- **Effort:** S

### BLIB-15 · P3 · `tools lock` cannot replace a locked entry that the current version rejects

- **Area:** tools, lock generation, CLI
- **Where:** the lock writer in `src/buildlib/tools.py` (around line 410), which calls `load_lock(path)` on the existing file before writing the regenerated entry
- **Problem:** `buildlib tools lock TOOL --tag TAG --lock FILE` validates the whole existing lock before replacing TOOL's entry. When the entry to be replaced is the one the new buildlib version rejects, the command fails with that entry's validation error and cannot perform the migration it exists for. Observed on 2026-12-05 moving usr's mold pin to the `.tar.xz` release under 0.13.0: the entry had to be generated into a scratch lock and spliced in by hand.
- **Recommendation:** When regenerating TOOL, do not validate TOOL's existing entry (validate every other entry as now), or validate the result instead of the input. Add a test that relocks a tool whose current entry is invalid.
- **Fix with:** none
- **Effort:** S

### BLIB-16 · P2 · Chained symlinks can leave an extracted link pointing outside the destination

- **Area:** archive extraction, security
- **Where:** `_symlink_target` in `src/buildlib/archive.py`; `escapes` in `src/buildlib/xsh/safe_extract.xsh`
- **Problem:** Both check a link target lexically, without following earlier links in the same archive. A tar holding the symlinks `a -> .` and then `b -> a/..` extracts in both, and `b` resolves to the destination's parent. Later members written through `b` are refused, but the link stays in the extracted tree for whatever reads it next.
- **Recommendation:** After the last member, require every symlink the archive created to resolve inside the destination, in both implementations, with the two-link archive as the regression test. It changes what Python accepts, so it ships with a release.
- **Fix with:** none
- **Effort:** S

