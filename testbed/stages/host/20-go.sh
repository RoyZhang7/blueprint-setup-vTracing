#!/bin/bash
#
# Host stage: the Go toolchain (profile parameter goVersion) in /usr/local/go,
# on every node.  The tarball is checked against a pinned checksum for the
# default version, otherwise against the checksum go.dev publishes.
#
set -Eeuo pipefail
# shellcheck source=../../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../../lib/common.sh"
tb_require_root "$@"
tb_init go "$@"

ver=$(tb_param GOVERSION 1.26.4)
[[ $ver =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "goVersion '$ver' is not a Go release number like 1.26.4"
arch=$(dpkg --print-architecture)
dest=/usr/local/go

have=$("$dest/bin/go" env GOVERSION 2>/dev/null || true)
if [ "$have" = "go$ver" ]; then
    log "Go $ver already installed in $dest"
    exit 0
fi

file=go$ver.linux-$arch.tar.gz
case "$ver/$arch" in
    1.26.4/amd64) sum=1153d3d50e0ac764b447adfe05c2bcf08e889d42a02e0fe0259bd47f6733ad7f ;;
    1.26.4/arm64) sum=ef758ae7c6cf9267c9c0ef080b8965f453d89ab2d25d9eb22de4405925238768 ;;
    *) sum=$(curl -fsSL --retry 5 'https://go.dev/dl/?mode=json&include=all' \
                 | jq -r --arg f "$file" '[.[].files[] | select(.filename == $f) | .sha256][0] // empty') ;;
esac
[ -n "$sum" ] || die "go.dev publishes no checksum for $file; is goVersion '$ver' a real release?"

tb_tmpdir
log "downloading $file"
curl -fsSL --retry 5 -o "$TB_TMP/$file" "https://go.dev/dl/$file"
echo "$sum  $TB_TMP/$file" | sha256sum -c --quiet - || die "checksum mismatch for $file"
mkdir "$TB_TMP/go"
tar -C "$TB_TMP/go" --strip-components=1 -xzf "$TB_TMP/$file"
rm -rf "$dest.old"
if [ -e "$dest" ]; then mv "$dest" "$dest.old"; fi
mv "$TB_TMP/go" "$dest"
rm -rf "$dest.old"
# shellcheck disable=SC2016  # expanded at login, not here
echo 'export PATH="$PATH:/usr/local/go/bin"' > /etc/profile.d/testbed-go.sh

[ "$("$dest/bin/go" env GOVERSION)" = "go$ver" ] || die "installed Go does not report go$ver"
log "installed Go $ver in $dest (PATH set in /etc/profile.d/testbed-go.sh)"
