#!/bin/sh
# Prepare the guest asset trees for the launch-intensive workloads.
#
#   assets.sh PROFILE [WORK]    PROFILE is xsh, crabc or cargo
#
# Each profile becomes WORK/assets/PROFILE/root, which main.xsh copies under
# the guest init and packs into the initramfs. Inputs are pinned by commit or
# digest; source checkouts are found through XSH_SRC, CRABC_SRC and LEXOPT_SRC.
# Needs git, tar, curl, sha256sum, awk, and for crabc python3 and clang (the
# sealed crabc-cc driver), and for cargo the rustup toolchain below.
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=${here%/*/*}
profile=${1:?profile: xsh, crabc or cargo}
work=${2:-$repo/.work/vm-bench}
out=$work/assets/$profile
cache=$work/cache

CRABC_COMMIT=d783a6435c41f0878d7556039c93f2fdb12867ba
CRABC_URL=https://github.com/joshuarli/crabc/releases/download/release-$CRABC_COMMIT/crabc-static-x86_64-unknown-linux-musl.tar.xz
CRABC_SHA256=2e611be906e0bf2ad5ba00bbcbd7ed9b4cfbbb381ad96c374dcdb9af2a6bd888
RUST_TOOLCHAIN=nightly-2026-11-09-x86_64-unknown-linux-musl
LEXOPT_COMMIT=111127a
MUSL_LOADER=/lib/ld-musl-x86_64.so.1
LIBGCC_S=/usr/lib/libgcc_s.so.1
BUSYBOX=/bin/busybox.static

fail() { printf 'assets: %s\n' "$*" >&2; exit 1; }

need_commit() {
    git -C "$1" cat-file -e "$2^{commit}" 2>/dev/null || fail "$1 does not contain commit $2"
}

digest_of() {
    sum=$(sha256sum "$1") || return 1
    printf '%s\n' "${sum%% *}"
}

fetch() {
    url=$1 digest=$2 dest=$3
    if [ -f "$dest" ]; then
        have=$(digest_of "$dest")
        [ "$have" != "$digest" ] || return 0
    fi
    mkdir -p "$(dirname "$dest")"
    curl --fail --location --retry 3 --output "$dest.part" "$url"
    have=$(digest_of "$dest.part")
    [ "$have" = "$digest" ] || fail "digest mismatch for $url"
    mv "$dest.part" "$dest"
}

lock_field() {
    awk -v target=x86_64-unknown-linux-musl -v field="$2" '$1 == target { print $field }' "$1"
}

busybox_tree() {
    [ -x "$BUSYBOX" ] || fail "$BUSYBOX is required"
    mkdir -p "$1/bin"
    cp "$BUSYBOX" "$1/bin/busybox"
    applets=$("$BUSYBOX" --list)
    for applet in $applets; do
        [ -e "$1/bin/$applet" ] || ln -s busybox "$1/bin/$applet"
    done
}

# archive_into DIR REPO COMMIT PATH...: unpack the pinned paths of REPO at COMMIT into DIR.
archive_into() {
    into=$1 source=$2 commit=$3
    shift 3
    mkdir -p "$cache" "$into"
    git -C "$source" archive --output "$cache/archive.tar" "$commit" "$@"
    tar -x -f "$cache/archive.tar" -C "$into"
    rm -f "$cache/archive.tar"
}

rm -rf "$out"
mkdir -p "$out/root"
root=$out/root

case $profile in
xsh)
    xsh_src=${XSH_SRC:-$HOME/repos/laputa-systems/xsh}
    xsh_lock=$repo/bootstrap/xsh-runtime.lock
    xsht_lock=$repo/bootstrap/xsht-runtime.lock
    commit=$(lock_field "$xsh_lock" 5)
    xsht_commit=$(lock_field "$xsht_lock" 5)
    [ "$commit" = "$xsht_commit" ] || fail 'xsh and xsht locks pin different revisions'
    need_commit "$xsh_src" "$commit"
    xsh_url=$(lock_field "$xsh_lock" 2)
    xsh_digest=$(lock_field "$xsh_lock" 4)
    xsht_url=$(lock_field "$xsht_lock" 2)
    xsht_digest=$(lock_field "$xsht_lock" 4)
    fetch "$xsh_url" "$xsh_digest" "$cache/xsh-$commit"
    fetch "$xsht_url" "$xsht_digest" "$cache/xsht-$commit"
    mkdir -p "$root/opt/xsh/bin" "$root/tmp"
    cp "$cache/xsh-$commit" "$root/opt/xsh/bin/xsh"
    cp "$cache/xsht-$commit" "$root/opt/xsh/bin/xsht"
    chmod 755 "$root/opt/xsh/bin/xsh" "$root/opt/xsh/bin/xsht"
    busybox_tree "$root"
    cp "$here/guest/xsh-shard.list" "$root/opt/xsh/shard.list"
    paths="core/lib xsht-config.ini"
    while read -r module; do
        name=${module##*/test-}
        paths="$paths $module core/${name%.xsh}.xsh"
    done < "$here/guest/xsh-shard.list"
    # shellcheck disable=SC2086 # the unquoted list is the path arguments
    archive_into "$root/opt/xsh" "$xsh_src" "$commit" $paths
    printf 'xsh %s\nxsh-sha256 %s\nxsht-sha256 %s\n' "$commit" "$xsh_digest" "$xsht_digest" > "$out/manifest.txt"
    ;;
crabc)
    crabc_src=${CRABC_SRC:-$HOME/repos/joshuarli/crabc}
    need_commit "$crabc_src" "$CRABC_COMMIT"
    fetch "$CRABC_URL" "$CRABC_SHA256" "$cache/crabc-static-x86_64.tar.xz"
    rm -rf "$cache/crabc-sysroot"
    mkdir -p "$cache/crabc-sysroot"
    tar -C "$cache/crabc-sysroot" -xJf "$cache/crabc-static-x86_64.tar.xz"
    cc=$cache/crabc-sysroot/crabc-static-x86_64-unknown-linux-musl/sysroot/bin/crabc-cc
    mkdir -p "$root/opt/crabc" "$root/tmp"
    fixtures=$cache/crabc-fixtures-$CRABC_COMMIT
    rm -rf "$fixtures"
    archive_into "$fixtures" "$crabc_src" "$CRABC_COMMIT" tests/fixtures compat/perf/fixtures include
    while read -r name; do
        "$cc" -static "$fixtures/tests/fixtures/$name.c" -o "$root/opt/crabc/$name" || fail "crabc-cc failed for $name"
        printf '%s\n' "$name" >> "$root/opt/crabc/list"
    done < "$here/guest/crabc.list"
    printf 'crabc %s\ncrabc-sysroot-sha256 %s\n' "$CRABC_COMMIT" "$CRABC_SHA256" > "$out/manifest.txt"
    ;;
cargo)
    lexopt_src=${LEXOPT_SRC:-$HOME/repos/laputa-systems/lexopt}
    need_commit "$lexopt_src" "$LEXOPT_COMMIT"
    toolchain=$HOME/.rustup/toolchains/$RUST_TOOLCHAIN
    [ -x "$toolchain/bin/cargo" ] || fail "rustup toolchain $RUST_TOOLCHAIN is not installed"
    rl=lib/rustlib/x86_64-unknown-linux-musl
    strip=$toolchain/$rl/bin/llvm-strip
    rust=$root/opt/rust
    mkdir -p "$rust/bin" "$rust/$rl/lib" "$rust/$rl/bin" "$root/lib" "$root/tmp" "$root/opt/lexopt"
    cp "$toolchain/bin/rustc" "$toolchain/bin/cargo" "$rust/bin/"
    cp "$toolchain"/lib/librustc_driver-*.so "$rust/lib/"
    for rlib in "$toolchain/$rl"/lib/*.rlib; do
        cp "$rlib" "$rust/$rl/lib/"
        meta=${rlib%.rlib}.rmeta
        [ ! -f "$meta" ] || cp "$meta" "$rust/$rl/lib/"
    done
    cp -r "$toolchain/$rl/lib/self-contained" "$rust/$rl/lib/"
    cp "$toolchain/$rl/bin/rust-lld" "$rust/$rl/bin/"
    for binary in "$rust/bin/rustc" "$rust/bin/cargo" "$rust"/lib/librustc_driver-*.so "$rust/$rl/bin/rust-lld"; do
        "$strip" --strip-all "$binary"
    done
    cp "$MUSL_LOADER" "$root/lib/ld-musl-x86_64.so.1"
    cp "$LIBGCC_S" "$root/lib/libgcc_s.so.1"
    archive_into "$root/opt/lexopt" "$lexopt_src" "$LEXOPT_COMMIT" Cargo.toml src examples
    (cd "$root/opt/lexopt" && "$toolchain/bin/cargo" generate-lockfile --offline)
    rustc_version=$("$toolchain/bin/rustc" --version)
    loader_digest=$(digest_of "$MUSL_LOADER")
    libgcc_digest=$(digest_of "$LIBGCC_S")
    printf 'toolchain %s\nrustc %s\nlexopt %s\nmusl-loader-sha256 %s\nlibgcc_s-sha256 %s\n' \
        "$RUST_TOOLCHAIN" "$rustc_version" "$LEXOPT_COMMIT" "$loader_digest" "$libgcc_digest" > "$out/manifest.txt"
    ;;
*)
    fail "unknown profile: $profile"
    ;;
esac

listing=$(cd "$root" && find . -print)
printf '%s\n' "$listing" | LC_ALL=C sort > "$out/root.list"
printf '%s\n' "$out"
