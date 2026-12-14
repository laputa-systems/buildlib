#!/bin/sh
# Producer canary: make accidental distro provisioning fail, then prove tools run.
set -eu
case "${1:?usage: setup-static-smoke.sh guard|check}" in
    guard)
        bin="${RUNNER_TEMP:?}/no-distro-install"
        mkdir -p "$bin"
        for tool in apt apt-get apk sudo; do
            printf '#!/bin/sh\necho "unexpected distro provisioning" >&2\nexit 99\n' > "$bin/$tool"
            chmod +x "$bin/$tool"
        done
        printf '%s\n' "$bin" >> "${GITHUB_PATH:?}" ;;
    check)
        for tool in kache kache-engine; do
            path=$(command -v "$tool")
            case "$path" in "${RUNNER_TEMP:?}"/laputa-tools/*) ;; *) exit 1 ;; esac
            test -x "$path"
            readelf -lW "$path" >"$RUNNER_TEMP/$tool.program-headers"
            readelf -dW "$path" >"$RUNNER_TEMP/$tool.dynamic-section"
            if grep -q INTERP "$RUNNER_TEMP/$tool.program-headers" ||
                grep -q NEEDED "$RUNNER_TEMP/$tool.dynamic-section"; then
                printf '%s\n' "$path is not static" >&2
                exit 1
            fi
        done
        kache --version ;;
    *) exit 2 ;;
esac
