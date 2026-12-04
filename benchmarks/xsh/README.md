# X1 prerequisite: owned process completion and cancellation

On the pinned runtime, both `process.run(plan)` in the pilot and the separate
owned `spawn`/`wait` path leave a same-group descendant alive after a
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

Retry X1 when an upstream product can pass both controls, or when an ordinary
XSH solution can clean up and retain the true signal status, including a
second signal. This probe is intentionally diagnostic, not a required passing
XSH test or a timed program.
