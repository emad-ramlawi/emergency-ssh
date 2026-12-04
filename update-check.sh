#!/bin/sh
# update-check.sh - is there a newer OpenSSH / OpenSSL / libxcrypt than what we ship?
#
#   ./update-check.sh        run from the repo (reads the pinned versions in build.sh)
#
# Read-only: changes nothing, prints what to do.
# Exit: 0 = up to date, 1 = update available, 2 = check failed (network etc.)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
B="$HERE/build.sh"
[ -f "$B" ] || { echo "build.sh not found next to this script"; exit 2; }

pinned() { sed -n "s/^$1=\"\${$1:-\(.*\)}\"/\1/p" "$B"; }
OPENSSH_PIN=$(pinned OPENSSH_VER)
XCRYPT_PIN=$(pinned XCRYPT_VER)
ALPINE_PIN=$(pinned ALPINE_IMAGE); ALPINE_BRANCH="v${ALPINE_PIN#alpine:}"

# true if $2 is a newer version than $1
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$2" ]; }
get() { curl -fsSL --max-time 20 "$1"; }

failed=0; updates=0
row() { printf '%-10s %-12s %-12s %s\n' "$1" "$2" "$3" "$4"; }

# --- OpenSSH: newest portable tarball on the OpenBSD mirror
OPENSSH_NEW=$(get https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/ \
    | grep -o 'openssh-[0-9][0-9.]*p[0-9]*\.tar\.gz' | sed 's/^openssh-//; s/\.tar\.gz$//' | sort -uV | tail -1)

# --- OpenSSL: what Alpine (the build image) currently ships; a rebuild picks it up
OPENSSL_NEW=$(get "https://dl-cdn.alpinelinux.org/alpine/$ALPINE_BRANCH/main/x86_64/APKINDEX.tar.gz" \
    | tar xzO APKINDEX 2>/dev/null \
    | awk '/^P:/{p=substr($0,3)} /^V:/{if(p=="openssl-libs-static"){print substr($0,3); exit}}')
OPENSSL_NEW=${OPENSSL_NEW%-r*}
# OpenSSL inside our binary: installed copy, else newest local build
bin=""
[ -x /opt/openssh/bin/ssh ] && bin=/opt/openssh/bin/ssh
[ -z "$bin" ] && bin=$(ls -d "$HERE"/dist/openssh-*-linux-"$(uname -m)"-static/bin/ssh 2>/dev/null | sort -V | tail -1)
OPENSSL_HAVE=""
[ -n "$bin" ] && OPENSSL_HAVE=$("$bin" -V 2>&1 | sed -n 's/.*OpenSSL \([0-9][0-9.]*\).*/\1/p')

# --- libxcrypt
XCRYPT_NEW=$(get https://api.github.com/repos/besser82/libxcrypt/releases/latest \
    | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)

echo
row COMPONENT SHIPPED LATEST STATUS
check() {  # name have new
    if [ -z "$3" ]; then row "$1" "${2:-?}" "?" "check failed"; failed=1
    elif [ -z "$2" ]; then row "$1" "?" "$3" "unknown (no local build/install to compare)"
    elif newer "$2" "$3"; then row "$1" "$2" "$3" "UPDATE AVAILABLE"; updates=1
    else row "$1" "$2" "$3" "ok"; fi
}
check OpenSSH  "$OPENSSH_PIN"  "$OPENSSH_NEW"
check OpenSSL  "$OPENSSL_HAVE" "$OPENSSL_NEW"
check libxcrypt "$XCRYPT_PIN"  "$XCRYPT_NEW"
[ -x /opt/openssh/bin/ssh ] && echo && echo "installed here: $(/opt/openssh/bin/ssh -V 2>&1)"

if [ $updates = 1 ]; then
    echo
    echo "To update:"
    if [ -n "$OPENSSH_NEW" ] && newer "$OPENSSH_PIN" "$OPENSSH_NEW"; then
        echo "  sed -i 's/$OPENSSH_PIN/$OPENSSH_NEW/g' build.sh README.md"
        echo "  # read the release notes first: https://www.openssh.com/releasenotes.html"
    fi
    if [ -n "$XCRYPT_NEW" ] && newer "$XCRYPT_PIN" "$XCRYPT_NEW"; then
        echo "  sed -i 's/$XCRYPT_PIN/$XCRYPT_NEW/g' build.sh README.md"
    fi
    echo "  ./build.sh && tests/run.sh debian13 rocky9      # quick local test"
    echo "  git commit -am 'Update' && git push"
    echo "  git tag vNEW && git push origin vNEW              # GitHub builds + releases both arches"
    echo "  then on each server: download, ./install.sh install, systemctl restart ssh"
    [ -z "$OPENSSL_NEW" ] || ! newer "${OPENSSL_HAVE:-$OPENSSL_NEW}" "$OPENSSL_NEW" \
        || echo "  (OpenSSL-only update: no file changes needed, just tag a new release)"
fi
[ $failed = 1 ] && exit 2
[ $updates = 1 ] && exit 1
echo; echo "everything is up to date"; exit 0
