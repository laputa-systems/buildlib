Prefix: BLIB
Next: 19
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/github-actions-report .github/workflows/lint.yml and test.yml (bleep test.yml/lint.yml and laputa-ui-dashboard ci.yml already use the setup action at v0.15.0)
- **Problem:** The setup action runs in container jobs since v0.13.0 (PR #91): its steps call "$GITHUB_ACTION_PATH/buildlib" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. bleep and laputa-ui-dashboard now use laputa-systems/buildlib/setup@v0.15.0 for their Alpine pnpm jobs. joshuarli/github-actions-report still checks out buildlib v0.9.0 in lint.yml and test.yml and runs setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** Replace github-actions-report's "Check out buildlib" and "Install owned tools" steps in lint.yml and test.yml with laputa-systems/buildlib/setup at a release that contains the container fix (v0.13.0 or later; bleep and laputa-ui-dashboard use v0.15.0) with tools node and lock .github/tools.lock.json, keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-18 · P2 · `tools lock` writes a partial lock for a Linux-first release whose Darwin asset is not uploaded yet

- **Area:** Tools, lock
- **Where:** `lock_entry` in `src/buildlib/xsh/tool_lock.xsh` (the `targets.TRIPLES` loop); its Python twin `lock_entry` in `src/buildlib/tools.py`
- **Problem:** Fleet F1 producers (Kache, Gluon, Forge) now publish `release-<sha>` with the Linux archives first and append the Darwin archive and refreshed SHA256SUMS when the macOS build finishes, possibly hours later. `lock_entry` pins whichever supported targets the checksum file lists and fails only when it pins none or the versions disagree, so locking during that window writes a Linux-only entry. The Darwin install of that lock fails later with `no asset for target 'aarch64-apple-darwin'` (`tool_cache.xsh`, `tools.py`). Found by the Forge F1 lane (laputa-systems/forge#39), whose release notes now ask consumers to lock only after SHA256SUMS lists all three targets; F3 automatic propagation would lock without reading them.
- **Recommendation:** Give each tool in `TOOLS` its supported triples (default all of `targets.TRIPLES`; `llvm` and `mold` are Linux-only: of 88 locked entries in 40 fleet `tools.lock.json` files, the only 2-target entries are `llvm` in niceforge, bt and ctrs and `mold` in bt). Refuse a lock that leaves out a declared triple, naming the missing ones, in both implementations. Add the Linux-first window as a lock test (a checksum file listing only the musl assets of a tool that ships Darwin). Acceptance: locking a Linux-only `release-<sha>` of a three-target tool fails naming `aarch64-apple-darwin`; the same release after the Darwin append locks all three; `llvm` and `mold` still lock with two.
- **Fix with:** make-invalid-states-unrepresentable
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

