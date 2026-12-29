# Trying Buildlib on ZXSH

[ZXSH](https://github.com/joshuarli/big-pile-of-zig/blob/main/docs/zxsh-experimental.md) is an experimental Zig implementation of XSH. Buildlib is its first sustained trial: the same work runs under both and every difference is recorded. **The pinned Rust XSH stays Buildlib's runtime.** Consumers, the actions, the launchers and the release workflow never use ZXSH.

The prerelease archive is pinned by revision, byte size, SHA-256 and all three binary SHA-256 digests in [`bootstrap/zxsh.lock`](../bootstrap/zxsh.lock). It is unsigned and runs only on Linux x86-64-v3 with AES, PCLMUL and ADX. [`bootstrap/zxsh-products`](../bootstrap/zxsh-products) verifies the archive and runtime identity before publishing its private cache, revalidates the binaries and their sibling aliases on reuse, and refuses other hosts. It never builds a local substitute or falls back to Rust.

## Run one target on ZXSH

Name the runtime on the command line of a target that uses it:

```sh
make test-native RUNTIME=zxsh TESTS="./ci_filter_test.xsh ./task_runner_test.xsh"
```

This works for `test-native`, `lint`, `coverage` and `mutate-xsh`. A `RUNTIME` environment variable is ignored. A failure is reported as it is: nothing falls back to XSH or runs a step again. To run an entry directly:

```sh
eval "$(bootstrap/zxsh-products .work/tmp/zxsh.json)"
XSH_MODULE_PATH=src/buildlib/xsh "$XSH" src/buildlib/xsh/ci_filter.xsh -- paths ci-filter/example-table.txt TODO.md
```

Use a disposable checkout for anything that writes.

## Compare both runtimes

```sh
make compare-zxsh
```

[`scripts/compare_zxsh.xsh`](../scripts/compare_zxsh.xsh) runs on the pinned XSH and works on clones of `HEAD`, so commit first. Each runtime gets its own clone and home. It compares the outcome of every native test case, and for each command Buildlib starts it compares exit status, both output streams and the files left behind. It ignores timestamps, durations, temporary names and each runtime's own cache. `tools-install` downloads one locked tool per runtime. `release-gate` is covered by its native test only, because it asks GitHub.

Known differences are listed with their first cause in [`scripts/zxsh-differences.txt`](../scripts/zxsh-differences.txt). The command exits 1 when a difference is new or a listed one is gone, so the list stays true.

The `zxsh` workflow runs it on every pull request. Its comparison step may fail without failing the job, so it never blocks a merge; the run's summary shows the result. It does not run on main, where a dispatched release waits for every run of its commit.

## Move to another build

Take the archive size, SHA-256, revision and all member digests from the independently qualified ZXSH release receipt, not from the archive alone. Update the five fields of the build row and the three `member` digests in `bootstrap/zxsh.lock`, run `make compare-zxsh`, and update the list from its `NEW` and `GONE` lines.
