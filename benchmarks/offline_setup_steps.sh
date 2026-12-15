#!/bin/sh
# The setup action's steps after the runner inputs are resolved (setup/action.yml).
set -eu
run=$1 lock=$2 cache=$3 receipt=$4
shift 4
"$run" tools cache-key --lock "$lock" "$@" >/dev/null
directories=$("$run" tools install "$@" --lock "$lock" --cache "$cache")
for directory in $directories; do PATH=$directory:$PATH; done
export PATH
"$run" tools receipt "$@" --lock "$lock" --cache "$cache" --receipt "$receipt"
