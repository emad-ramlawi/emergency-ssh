#!/bin/sh
# build.sh - build a fully static, post-quantum capable OpenSSH for Linux.
#
#   ./build.sh                       build for the host arch
#   OPENSSH_VER=10.6p2 ./build.sh    pick a version
#   ARCH=aarch64 ./build.sh          cross-build for ARM64 (needs qemu-user binfmt)
#
# Steps: download sources -> verify GPG signatures against pinned fingerprints
#        -> compile in an Alpine (musl) container -> dist/<name>.tar.gz + .sha256
# Needs: docker or podman, curl, gpg, tar, sha256sum.
set -eu

OPENSSH_VER="${OPENSSH_VER:-10.6p2}"
XCRYPT_VER="${XCRYPT_VER:-4.5.2}"
ALPINE_IMAGE="${ALPINE_IMAGE:-alpine:3.25}"

# Pinned signing keys (the public keys themselves are stored in ./keys)
OPENSSH_FPR=7168B983815A5EEF59A4ADFD2A3F414E736060BA   # Damien Miller, OpenSSH release key
XCRYPT_FPR=678CE3FEE430311596DB8C16F52E98007594C21D    # Björn Esser, libxcrypt

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/src"; DIST="$HERE/dist"
ARCH="${ARCH:-$(uname -m)}"
case $ARCH in
    x86_64|amd64)  ARCH=x86_64;  PLATFORM=linux/amd64 ;;
    aarch64|arm64) ARCH=aarch64; PLATFORM=linux/arm64 ;;
    *) echo "unsupported ARCH $ARCH (x86_64 or aarch64)" >&2; exit 1 ;;
esac
NAME="openssh-${OPENSSH_VER}-linux-${ARCH}-static"

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

if [ -n "${ENGINE:-}" ]; then :
elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then ENGINE=docker
elif command -v podman >/dev/null 2>&1; then ENGINE=podman
else die "need docker or podman"; fi

# ---------------------------------------------------------------- fetch + verify
mkdir -p "$SRC" "$DIST"
fetch() { [ -s "$SRC/$(basename "$1")" ] || curl -fsSL --retry 3 -o "$SRC/$(basename "$1")" "$1"; }

say "downloading sources"
OB=https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable
XB=https://github.com/besser82/libxcrypt/releases/download/v$XCRYPT_VER
fetch "$OB/openssh-$OPENSSH_VER.tar.gz";  fetch "$OB/openssh-$OPENSSH_VER.tar.gz.asc"
fetch "$XB/libxcrypt-$XCRYPT_VER.tar.xz"; fetch "$XB/libxcrypt-$XCRYPT_VER.tar.xz.asc"

# verify each tarball with a throw-away keyring holding ONLY its pinned key
verify() {  # file keyfile fingerprint
    kr="$(mktemp -d)"; chmod 700 "$kr"
    gpg -q --homedir "$kr" --import "$2" 2>/dev/null
    if gpg -q --homedir "$kr" --status-fd 1 --verify "$1.asc" "$1" 2>/dev/null \
         | grep -q "^\[GNUPG:\] VALIDSIG .* $3\$"; then
        rm -rf "$kr"; say "signature OK: $(basename "$1")"
    else
        rm -rf "$kr"; die "BAD SIGNATURE on $(basename "$1") (delete it from src/ and retry)"
    fi
}
verify "$SRC/openssh-$OPENSSH_VER.tar.gz"  "$HERE/keys/openssh-release.asc"   "$OPENSSH_FPR"
verify "$SRC/libxcrypt-$XCRYPT_VER.tar.xz" "$HERE/keys/libxcrypt-release.asc" "$XCRYPT_FPR"

# ---------------------------------------------------------------- compile
say "compiling for $ARCH in $ALPINE_IMAGE with $ENGINE (~1-3 min native, longer under qemu)"
rm -rf "${DIST:?}/$NAME"
"$ENGINE" run --rm -i --network host --platform "$PLATFORM" \
  -v "$SRC:/src:ro" -v "$DIST:/dist" \
  -e VER="$OPENSSH_VER" -e XCRYPT="$XCRYPT_VER" -e OUT="$NAME" \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  "$ALPINE_IMAGE" sh -eu <<'EOF'
apk add --no-cache -q build-base linux-headers perl file \
    openssl-dev openssl-libs-static zlib-dev zlib-static
mkdir /build && cd /build

# libxcrypt: lets password auth verify yescrypt ($y$) hashes used by modern
# distros (musl's crypt() can't). Only matters if you enable passwords.
tar xJf /src/libxcrypt-$XCRYPT.tar.xz && cd libxcrypt-$XCRYPT
./configure -q --prefix=/opt/xcrypt --disable-shared --enable-static \
    --enable-hashes=all --enable-obsolete-api=no --disable-werror
make -s -j"$(nproc)" >/dev/null && make -s install >/dev/null
cd /build

tar xzf /src/openssh-$VER.tar.gz && cd openssh-$VER
export CPPFLAGS="-I/opt/xcrypt/include" LIBS="-L/opt/xcrypt/lib -lcrypt"
# Paths are compiled in: programs in /opt/openssh, config in /etc/openssh-pq
# (NOT /etc/ssh: distro ssh_config files contain distro-patched options that
# upstream OpenSSH rejects, e.g. GSSAPIKexAlgorithms on RHEL/Amazon Linux).
./configure -q \
    --prefix=/opt/openssh \
    --sysconfdir=/etc/openssh-pq \
    --libexecdir=/opt/openssh/libexec \
    --with-privsep-path=/var/empty \
    --with-privsep-user=sshd \
    --with-pid-dir=/run \
    --with-default-path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --with-superuser-path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --with-ldflags=-static \
    --with-cflags="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2" \
    --without-pam --without-selinux --without-kerberos5 --without-security-key-builtin \
    --disable-lastlog --disable-utmp --disable-wtmp --disable-utmpx --disable-wtmpx
make -s -j"$(nproc)" >/dev/null 2>&1 || make   # rerun verbosely on error
make -s install-nokeys DESTDIR=/stage STRIP_OPT=-s >/dev/null

D=/dist/$OUT
mkdir -p "$D/share/examples" "$D/share/licenses"
cp -a /stage/opt/openssh/. "$D/"
cp /stage/etc/openssh-pq/sshd_config /stage/etc/openssh-pq/ssh_config /stage/etc/openssh-pq/moduli "$D/share/examples/"
cp LICENCE "$D/share/licenses/openssh-LICENCE"
cp /build/libxcrypt-$XCRYPT/COPYING.LIB "$D/share/licenses/libxcrypt-COPYING.LIB"
echo "Statically linked: $(apk list -I openssl-libs-static 2>/dev/null | cut -d' ' -f1)
OpenSSL is licensed under the Apache License 2.0: https://www.openssl.org/source/license.html
zlib: https://zlib.net/zlib_license.html   musl libc (MIT): https://musl.libc.org/" \
  > "$D/share/licenses/THIRD-PARTY.txt"

# sanity checks
for f in "$D"/bin/* "$D"/sbin/* "$D"/libexec/*; do
    file "$f" | grep -q "static" || { echo "NOT STATIC: $f"; exit 1; }
done
"$D/bin/ssh" -Q key | grep -qx ssh-mldsa44-ed25519 || { echo "no mldsa44 support"; exit 1; }
grep -q NOTIFY_SOCKET "$D/sbin/sshd" || { echo "no sd_notify support"; exit 1; }
"$D/bin/ssh" -V
chown -R "$HOST_UID:$HOST_GID" "$D"
EOF

# ---------------------------------------------------------------- package
cp "$HERE/install.sh" "$DIST/$NAME/install.sh"
[ -f "$HERE/README.md" ] && cp "$HERE/README.md" "$DIST/$NAME/README.md"
chmod 755 "$DIST/$NAME/install.sh"
( cd "$DIST" && tar --owner=0 --group=0 -czf "$NAME.tar.gz" "$NAME" \
  && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )
say "built $DIST/$NAME.tar.gz"
cat "$DIST/$NAME.tar.gz.sha256"
