# Buildlib process lifecycle compatibility

An owned `spawn`/`wait` in XSH leaves a same-group descendant alive after a
successful leader exits, and a hook around `process.run` did not reproduce
Python's signal exit status on the tested runtimes. The Python reference's
`run_process` kills the check's process group after waiting for the leader and
re-raises SIGINT or SIGTERM after cleanup.

The CLI
installs explicit INT/TERM capture and delegates to the ordinary imported
[`lifecycle.xsh`](../../src/buildlib/xsh/lifecycle.xsh) shim. The shim starts checks in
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
