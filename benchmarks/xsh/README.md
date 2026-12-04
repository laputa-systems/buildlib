# Buildlib process lifecycle compatibility

On both the original X0 runtime and the updated pin `66a1e397e4f66e255`,
unwrapped `process.run(plan)` and owned `spawn`/`wait` leave a same-group descendant alive after a
successful leader exits. The Python reference's `run_process` kills the
check's process group after waiting for the leader. For a running command
with a child, the reference re-raises SIGINT/SIGTERM after cleanup:
`subprocess.Popen.returncode` is `-2`/`-15`. On the tested XSH runtime,
both commands exited with status `3` on INT/TERM; in the INT case there was
also a live descendant when checked. The owned-wait probe declares both
hooks, so the failure is not just the pilot's omission of a hook. A second
prototype resetting TERM to default and re-raising from a hook around
`process.run` also returned `3`; it did not establish signal parity.

With a prepared `XSH` and `TMPDIR="$PWD/.work/tmp"`, run:

```sh
dir=$(mktemp -d "$TMPDIR/xsh-lifecycle.XXXXXX")
"$XSH" benchmarks/xsh/owned-lifecycle.xsh -- 'sleep 5 & echo $! > "$1"; exit 0' "$dir/child"
child=$(cat "$dir/child")
ps -o pid,pgid,stat -p "$child"
kill "$child" 2>/dev/null || :
rm -r "$dir"
```

The script exits zero but `ps` shows a sleeping, non-zombie descendant.
For the signal case use `wait` instead of `exit 0`, send INT or TERM to
the XSH process after the child PID file appears, and inspect the raw wait
status (e.g. Python's `Popen.returncode`, not just the shell's `$?`). Use
an explicit subprocess launch, not an asynchronous shell list: some shells
set SIGINT to ignored for jobs launched in the background.

The probe above exercises unwrapped XSH, not the buildlib CLI. The CLI
installs explicit INT/TERM capture and delegates to the ordinary imported
[`lifecycle.xsh`](../../xsh/lifecycle.xsh) shim. The shim starts checks in
their own sessions, waits on owned handles, and kills the check's remaining
process group after successful exit, on timeout, or on interruption. On
interruption it waits for the leader before restoring the signal's default
disposition and sending that signal to itself. A supervisor sees `-2` or
`-15`, not a numeric exit of 130, 143, or 3. Descendants that explicitly
leave the group are outside the Python and XSH pilot contracts.

`make test-xsh XSH_AREA=pilot` compares descendant cleanup, timeout, INT,
and TERM with Python. When INT and TERM are queued together before dispatch,
both return TERM status; XSH also cleans up, whereas Python can exit before
cleanup. Captured signals are drained again after interruption cleanup, but
XSH's capture API coalesces repeats and does not expose arrival order within
one drain. `make test-xsh XSH_AREA=readiness` also cancels four simultaneously
running checks with TERM and verifies that their descendants stop and a
dependent check never starts. A second signal during the final re-raise
window is not independently controlled. No XSH contract or runtime source
is changed.
