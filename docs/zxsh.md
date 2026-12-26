# Trying Buildlib on ZXSH

[ZXSH](https://github.com/joshuarli/big-pile-of-zig/blob/main/docs/zxsh-experimental.md) is an experimental Zig implementation of XSH. Buildlib is its first sustained trial: the same work runs under both and every difference is recorded. **The pinned Rust XSH stays Buildlib's runtime.** Consumers, the actions, the launchers and the release workflow never use ZXSH.

[`bootstrap/zxsh.lock`](../bootstrap/zxsh.lock) pins a commit of ZXSH, and [`bootstrap/zxsh-products`](../bootstrap/zxsh-products) builds it from source. The commit covers the source, its vendored Zig toolchain and the build steps, so no published release is needed. The first use of a revision takes about ten minutes and 2 GB of disk; the result stays in the runtime cache. Two builds in different directories have the same code and differ only in the paths in their debug information. The build runs only on Linux x86-64 with AVX2, AES, PCLMUL and ADX, and other hosts are refused.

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

## Move to another revision

The trial stays on one qualified revision and isn't moved for each ZXSH improvement. To move it, take a commit that ZXSH's roadmap or a pull request there records as qualified, put it in `bootstrap/zxsh.lock`, run `make compare-zxsh`, and update the list from its `NEW` and `GONE` lines. After the merge, dispatch the `zxsh` workflow once on main: a build cached there serves every pull request, and without it each one builds its own.
