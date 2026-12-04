#!/bin/sh
# tests/run.sh - run tests/suite.sh against many distros in disposable containers.
#
#   tests/run.sh                 all distros (parallel)
#   tests/run.sh debian13 rocky9 selected distros
#
# Needs podman (systemd-in-container support). Containers run with
# --network none: nothing is exposed, nothing touches the host's sshd.
# Logs: tests/logs/<distro>.log
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
PKG="$(ls -d "$ROOT"/dist/openssh-*-linux-"$(uname -m)"-static 2>/dev/null | sort -V | tail -1)"
[ -d "$PKG" ] || { echo "no package in dist/ - run ./build.sh first"; exit 1; }
cp "$ROOT/install.sh" "$PKG/install.sh"      # always test the current install.sh
LOGS="$HERE/logs"; mkdir -p "$LOGS"

# stable / LTS server distros only (no rolling or bleeding-edge releases)
ALL="debian12 debian13 ubuntu2204 ubuntu2404 rocky8 rocky9 alma10 amzn2023 centos7"
DISTROS="${*:-$ALL}"

# name -> "base-image|kind"   kind: deb rpm none
spec() { case $1 in
    debian12)   echo "docker.io/library/debian:12|deb" ;;
    debian13)   echo "docker.io/library/debian:13|deb" ;;
    ubuntu2204) echo "docker.io/library/ubuntu:22.04|deb" ;;
    ubuntu2404) echo "docker.io/library/ubuntu:24.04|deb" ;;
    rocky8)     echo "docker.io/rockylinux/rockylinux:8|rpm" ;;
    rocky9)     echo "docker.io/rockylinux/rockylinux:9|rpm" ;;
    alma10)     echo "docker.io/library/almalinux:10|rpm" ;;
    amzn2023)   echo "docker.io/library/amazonlinux:2023|rpm" ;;
    centos7)    echo "docker.io/library/centos:7|none" ;;
    *) return 1 ;;
esac; }

containerfile() {  # image kind
    echo "FROM $1"
    case $2 in
    deb)    echo 'RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv openssh-server openssh-client procps && apt-get clean'
            echo 'CMD ["/sbin/init"]' ;;
    rpm)    echo 'RUN dnf -y install systemd openssh-server openssh-clients procps-ng shadow-utils util-linux && dnf clean all && systemctl enable sshd'
            echo 'CMD ["/sbin/init"]' ;;
    none)   echo 'CMD ["sleep","infinity"]' ;;
    esac
}

run_one() {
    d=$1; s=$(spec "$d") || { echo "unknown distro $d" > "$LOGS/$d.log"; return 1; }
    img=${s%|*}; kind=${s#*|}; tag="localhost/pqssh-test-$d"; ctr="pqssh-test-$d"
    {
        if ! podman image exists "$tag"; then
            containerfile "$img" "$kind" | podman build --network host -q -t "$tag" -f - "$HERE" || { echo "### IMAGE BUILD FAILED"; return 1; }
        fi
        podman rm -f "$ctr" >/dev/null 2>&1
        sysd="--systemd=always"; [ "$kind" = none ] && sysd=""
        podman run -d --name "$ctr" --network none $sysd -v "$PKG:/pkg:ro" -v "$HERE:/tests:ro" "$tag" >/dev/null
        sleep 4
        flag=""; [ "$kind" = none ] && flag=--no-activate
        podman exec "$ctr" sh /tests/suite.sh $flag
        rc=$?
        podman rm -f "$ctr" >/dev/null 2>&1
        return $rc
    } > "$LOGS/$d.log" 2>&1
}

echo "package: $(basename "$PKG")"
echo "testing: $DISTROS"
for d in $DISTROS; do ( run_one "$d" ) & done
wait

echo
printf '%-12s %-8s %s\n' DISTRO RESULT DETAIL
fails=0
for d in $DISTROS; do
    r=$(grep '^### RESULT' "$LOGS/$d.log" 2>/dev/null | sed 's/### RESULT: //')
    if grep -q '^### RESULT: .* 0 failed' "$LOGS/$d.log" 2>/dev/null; then st=PASS; else st=FAIL; fails=$((fails+1)); fi
    printf '%-12s %-8s %s\n' "$d" "$st" "${r:-$(tail -1 "$LOGS/$d.log")}"
done
[ $fails = 0 ] && echo "ALL PASSED" || { echo "$fails distro(s) failed - see tests/logs/"; exit 1; }
