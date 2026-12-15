#!/bin/sh
# Prepare release assets and consumer pins locally from one Git commit.
set -eu

fail() { printf 'stage_xsh_release: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 2 ] || fail 'expected SOURCE_REVISION OUTPUT_DIRECTORY'
revision=$1
out=$2
[ "${#revision}" -eq 40 ] || fail 'source revision must be a full commit SHA'
case "$revision" in *[!0-9a-f]*) fail 'source revision must be a full commit SHA' ;; esac
case "$out" in /*) ;; *) fail 'output must be an absolute path' ;; esac
[ ! -e "$out" ] && [ ! -L "$out" ] || fail "output already exists: $out"
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
[ "$(git -C "$root" rev-parse --verify "$revision^{commit}")" = "$revision" ] || fail 'source commit is unavailable'

temp=$(mktemp -d "$(dirname -- "$out")/.xsh-release.XXXXXXXX")
trap 'rm -rf "$temp"' 0
trap 'exit 1' HUP INT TERM
source=$temp/source
stage=$temp/stage
mkdir -p "$source" "$stage/assets"
git -C "$root" archive --format=tar --output="$temp/source.tar" "$revision" scripts/package_xsh.py src/buildlib/xsh bootstrap/xsh-runtime.lock
tar -xf "$temp/source.tar" -C "$source"

tag=release-$revision
url=https://github.com/laputa-systems/buildlib/releases/download/$tag/buildlib-xsh.zip
library_lock=$stage/.xsh-library.lock
"${PYTHON:-python3}" "$source/scripts/package_xsh.py" "$stage/assets/buildlib-xsh.zip" --url "$url" > "$library_lock"
cat "$source/bootstrap/xsh-runtime.lock" "$library_lock" > "$stage/xsh-library.lock"
rm "$library_lock"
(cd "$stage/assets" && sha256sum buildlib-xsh.zip > SHA256SUMS && sha256sum -c SHA256SUMS)
archive_sum=$(sha256sum < "$stage/assets/buildlib-xsh.zip")
archive_bytes=$(wc -c < "$stage/assets/buildlib-xsh.zip")
lock_sum=$(sha256sum < "$stage/xsh-library.lock")
{
    printf 'state staged-only\nsource_revision %s\nrelease_tag %s\n' "$revision" "$tag"
    printf 'archive_url %s\narchive_bytes %s\narchive_sha256 %s\n' "$url" "$((archive_bytes + 0))" "${archive_sum%% *}"
    printf 'library_lock_sha256 %s\n' "${lock_sum%% *}"
} > "$stage/promotion-receipt.txt"

mkdir "$out"
cp -R "$stage/." "$out"
