#!/bin/sh
# install.sh - install a static, post-quantum-only OpenSSH sshd and swap it in
# for the distro sshd, with test mode, auto-revert dead-man switch and rollback.
#
#   ./install.sh install [--port N]   copy to /opt/openssh, create mldsa host key + PQ config
#   ./install.sh test    [--port N]   run a throw-away test sshd (default port 2222)
#   ./install.sh test-stop            stop the test sshd
#   ./install.sh activate [--revert-after SEC] [--force]
#                                     make the system sshd service use this sshd;
#                                     auto-reverts unless 'confirm' is run in time
#   ./install.sh confirm              keep the new sshd (cancel auto-revert)
#   ./install.sh rollback             go back to the distro sshd
#   ./install.sh status
#   ./install.sh uninstall [--yes] [--purge]
#                                     rollback + remove everything (--purge also
#                                     deletes the mldsa44 host key)
#
# POSIX sh; works on systemd, OpenRC and sysvinit systems.
set -eu

PREFIX=/opt/openssh
ETC=/etc/openssh-pq                 # compiled-in sysconfdir of the static build
CONF=$ETC/sshd_config
CLIENT_CONF=$ETC/ssh_config
HOSTKEY=/etc/ssh/ssh_host_mldsa44_ed25519_key
STATE=/var/lib/openssh-pq
DROPIN_NAME=50-openssh-pq.conf
TEST_PID=/run/sshd-pq-test.pid
SRC="$(cd "$(dirname "$0")" && pwd)"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root"; }
is_systemd() { [ -d /run/systemd/system ] && have systemctl; }

# ---------------------------------------------------------------- install
write_config() {
    port="$1"
    cat <<EOF
# Post-quantum-only sshd configuration (OpenSSH 10.6+, static build)
# Used by $PREFIX/sbin/sshd. The distro /etc/ssh/sshd_config is NOT read, so
# distro crypto-policies / distro-patched options cannot affect this file.

Port $port
#ListenAddress 0.0.0.0
#ListenAddress ::

# --- host key: ML-DSA-44 + Ed25519 composite only
HostKey $HOSTKEY
HostKeyAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert

# --- key exchange: hybrid post-quantum only
KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,mlkem768nistp256-sha256

# --- symmetric: 256-bit only (Grover-resistant)
Ciphers aes256-gcm@openssh.com,chacha20-poly1305@openssh.com,aes256-ctr
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com

# --- user authentication: id_mldsa44_ed25519 keys only
PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
CASignatureAlgorithms ssh-mldsa44-ed25519
HostbasedAcceptedAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
AuthenticationMethods publickey
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
HostbasedAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
AuthorizedKeysFile .ssh/authorized_keys

# --- misc
LogLevel VERBOSE
MaxAuthTries 3
LoginGraceTime 30
# no TCP/agent/X11/unix-socket forwarding (-L -R -D -A); shell, scp, sftp still work.
# Need tunnels? set to 'no' (or use a 'Match User' block at the end of this file).
DisableForwarding yes
Subsystem sftp $PREFIX/libexec/sftp-server
EOF
}

write_client_config() {
    cat <<EOF
# System-wide config for the static OpenSSH *client* ($PREFIX/bin/ssh).
# The distro /etc/ssh/ssh_config is deliberately NOT read: distros (RHEL,
# Fedora, Amazon Linux, ...) put patched-only options there that upstream
# ssh rejects. Per-user settings still go in ~/.ssh/config.
#
# Defaults of OpenSSH 10.6 already prefer post-quantum KEX (mlkem768x25519)
# and the ssh-mldsa44-ed25519 host/user keys. To force PQ-only for a host:
#
# Host myserver
#     KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512
#     HostKeyAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
#     PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
#     IdentityFile ~/.ssh/id_mldsa44_ed25519

Host *
    GlobalKnownHostsFile /etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2
EOF
}

ensure_privsep() {
    mkdir -p /var/empty && chown 0:0 /var/empty && chmod 755 /var/empty
    if ! id sshd >/dev/null 2>&1; then
        say "creating privilege-separation user 'sshd'"
        nologin=/usr/sbin/nologin; [ -x $nologin ] || nologin=/sbin/nologin
        [ -x $nologin ] || nologin=/bin/false
        if have useradd; then
            useradd -r -M -d /var/empty -s "$nologin" -c "sshd privsep" sshd
        elif have adduser; then   # busybox
            adduser -S -D -H -h /var/empty -s "$nologin" -g "sshd privsep" sshd
        else
            die "cannot create user 'sshd' (no useradd/adduser)"
        fi
    fi
}

cmd_install() {
    need_root
    port=22
    while [ $# -gt 0 ]; do case $1 in --port) port=$2; shift 2;; *) die "unknown arg $1";; esac; done
    [ -x "$SRC/sbin/sshd" ] || die "run this from the extracted openssh-*-static directory"
    "$SRC/bin/ssh" -V >/dev/null 2>&1 || die "binaries do not run on this machine (wrong arch?)"

    if [ "$SRC" != "$PREFIX" ]; then
        say "installing $("$SRC/bin/ssh" -V 2>&1) to $PREFIX"
        rm -rf "$PREFIX.new"; mkdir -p "$PREFIX.new"
        cp -a "$SRC/." "$PREFIX.new/"
        chown -R 0:0 "$PREFIX.new"
        chmod u-s "$PREFIX.new/libexec/ssh-keysign" 2>/dev/null || true  # hostbased auth unused
        if [ -d "$PREFIX" ]; then rm -rf "$PREFIX.old"; mv "$PREFIX" "$PREFIX.old"; fi
        mv "$PREFIX.new" "$PREFIX"      # rename: running sshd keeps its old inodes
    fi

    ensure_privsep
    mkdir -p /etc/ssh "$ETC" "$STATE"; chmod 755 /etc/ssh "$ETC"

    if [ ! -f "$HOSTKEY" ]; then
        say "generating host key $HOSTKEY"
        "$PREFIX/bin/ssh-keygen" -q -t mldsa44-ed25519 -N '' -C "$(hostname 2>/dev/null || echo host)" -f "$HOSTKEY"
    fi

    if [ -f "$CONF" ]; then
        write_config "$port" > "$CONF.new"
        warn "$CONF exists, kept it; fresh template written to $CONF.new"
    else
        write_config "$port" > "$CONF"; chmod 644 "$CONF"
        say "wrote $CONF"
    fi

    if [ ! -f "$CLIENT_CONF" ]; then
        write_client_config > "$CLIENT_CONF"; chmod 644 "$CLIENT_CONF"
        say "wrote $CLIENT_CONF"
    fi

    say "validating config"
    "$PREFIX/sbin/sshd" -t -f "$CONF" || die "config test failed"

    # client tools in /usr/local/bin (normally ahead of /usr/bin in PATH)
    mkdir -p /usr/local/bin
    for b in ssh scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan; do
        t=/usr/local/bin/$b
        if [ -e "$t" ] && [ ! -L "$t" ]; then warn "$t exists, not linking"; continue; fi
        ln -sf "$PREFIX/bin/$b" "$t"
    done

    say "done. host key fingerprint (give this to clients):"
    "$PREFIX/bin/ssh-keygen" -l -f "$HOSTKEY.pub"
    cat <<EOF

Next steps:
  1. On each CLIENT (needs OpenSSH >= 10.6):  ssh-keygen -t mldsa44-ed25519
     and append ~/.ssh/id_mldsa44_ed25519.pub to ~/.ssh/authorized_keys here.
  2. $PREFIX/install.sh test            # test sshd on port 2222, try logging in
  3. $PREFIX/install.sh activate        # switch the real service (auto-reverts in 5 min)
  4. $PREFIX/install.sh confirm         # after verifying a NEW login works
EOF
}

# ---------------------------------------------------------------- test
cmd_test() {
    need_root; port=2222
    while [ $# -gt 0 ]; do case $1 in --port) port=$2; shift 2;; *) die "unknown arg $1";; esac; done
    cmd_test_stop >/dev/null 2>&1 || true
    "$PREFIX/sbin/sshd" -f "$CONF" -o Port="$port" -o PidFile="$TEST_PID" \
        -E "$STATE/test.log" || die "test sshd failed, see $STATE/test.log"
    say "test sshd running on port $port (log: $STATE/test.log)"
    echo "    from a client:  ssh -p $port -i ~/.ssh/id_mldsa44_ed25519 USER@HOST"
    echo "    stop it with:   $PREFIX/install.sh test-stop"
}
cmd_test_stop() {
    need_root
    [ -f "$TEST_PID" ] || { say "no test sshd running"; return 0; }
    kill "$(cat "$TEST_PID")" 2>/dev/null || true; rm -f "$TEST_PID"; say "test sshd stopped"
}

# ---------------------------------------------------------------- activate
find_unit() {
    for u in ssh.service sshd.service; do
        if systemctl cat "$u" >/dev/null 2>&1; then echo "$u"; return; fi
    done
}

check_authorized_keys() {
    found=""
    for h in $(awk -F: '$7 !~ /(nologin|false)$/ {print $6}' /etc/passwd | sort -u); do
        f="$h/.ssh/authorized_keys"
        [ -f "$f" ] && grep -q 'ssh-mldsa44-ed25519 ' "$f" && found="$found $f"
    done
    [ -n "$found" ] || return 1
    say "mldsa44-ed25519 keys found in:$found"
}

restart_service() {
    if is_systemd; then
        systemctl daemon-reload; systemctl restart "$1"
    elif have rc-service; then rc-service "$1" restart
    elif have service; then service "$1" restart
    else "/etc/init.d/$1" restart; fi
}

schedule_revert() {
    secs=$1
    touch "$STATE/pending"
    run="/bin/sh $PREFIX/install.sh auto-revert"
    if is_systemd && have systemd-run; then
        systemctl stop openssh-pq-revert.timer >/dev/null 2>&1 || true
        systemctl reset-failed openssh-pq-revert.timer openssh-pq-revert.service >/dev/null 2>&1 || true
        # AccuracySec: timers otherwise may fire up to 1 min late.
        # Old systemd (<229) lacks --timer-property, so retry without it.
        if systemd-run --quiet --unit=openssh-pq-revert --on-active="$secs" \
               --timer-property=AccuracySec=1s $run 2>/dev/null \
           || systemd-run --quiet --unit=openssh-pq-revert --on-active="$secs" $run 2>/dev/null; then
            return 0
        fi
        warn "systemd-run failed, using a background sleep for the auto-revert"
    fi
    # never let a failure here leave the new sshd active without a revert
    cmd="sleep $secs; [ -f $STATE/pending ] && $run"
    if have setsid; then setsid sh -c "$cmd" >/dev/null 2>&1 </dev/null &
    else nohup sh -c "$cmd" >/dev/null 2>&1 </dev/null & fi
}

cmd_activate() {
    need_root; revert=300; force=0
    while [ $# -gt 0 ]; do case $1 in
        --revert-after) revert=$2; shift 2;; --force) force=1; shift;;
        *) die "unknown arg $1";; esac; done
    [ -x "$PREFIX/sbin/sshd" ] && [ -f "$CONF" ] || die "run 'install' first"
    [ -f "$STATE/mode" ] && die "already active ($(cat "$STATE/mode")); use rollback first"
    "$PREFIX/sbin/sshd" -t -f "$CONF" || die "config test failed"
    if ! check_authorized_keys; then
        [ $force = 1 ] || die "no ssh-mldsa44-ed25519 key in any ~/.ssh/authorized_keys - you would be locked out (use --force to override)"
        warn "no mldsa44-ed25519 authorized keys found, continuing due to --force"
    fi
    cmd_test_stop >/dev/null 2>&1 || true

    if is_systemd; then
        unit=$(find_unit)
        if [ -z "$unit" ]; then
            unit=sshd.service
            say "no distro sshd unit found, creating /etc/systemd/system/$unit"
            cat > /etc/systemd/system/$unit <<EOF
[Unit]
Description=OpenSSH server (static, post-quantum)
After=network.target
[Service]
ExecStart=$PREFIX/sbin/sshd -D -f $CONF
[Install]
WantedBy=multi-user.target
EOF
            echo "created" > "$STATE/unit-created"
        fi
        echo "$unit" > "$STATE/unit"
        # Ubuntu socket activation needs a distro patch; use the plain service
        sock=${unit%.service}.socket
        if systemctl is-enabled "$sock" >/dev/null 2>&1 || systemctl is-active "$sock" >/dev/null 2>&1; then
            say "disabling $sock (socket activation not supported by upstream sshd)"
            echo "$sock" > "$STATE/socket"
            systemctl disable --now "$sock" >/dev/null 2>&1 || true
        fi
        mkdir -p "/etc/systemd/system/$unit.d"
        cat > "/etc/systemd/system/$unit.d/$DROPIN_NAME" <<EOF
# managed by $PREFIX/install.sh - remove with '$PREFIX/install.sh rollback'
[Service]
Type=notify
EnvironmentFile=
ExecStartPre=
ExecStartPre=$PREFIX/sbin/sshd -t -f $CONF
ExecStart=
ExecStart=$PREFIX/sbin/sshd -D -f $CONF
ExecReload=
ExecReload=$PREFIX/sbin/sshd -t -f $CONF
ExecReload=/bin/kill -HUP \$MAINPID
KillMode=process
Restart=on-failure
RestartSec=5
EOF
        echo systemd > "$STATE/mode"
        systemctl enable "$unit" >/dev/null 2>&1 || true
        say "restarting $unit (existing sessions stay alive)"
        if ! restart_service "$unit" || ! systemctl is-active --quiet "$unit"; then
            warn "new sshd failed to start - rolling back"; journalctl -u "$unit" -n 20 --no-pager 2>/dev/null || true
            cmd_rollback; exit 1
        fi
    else
        bin=$(command -v sshd 2>/dev/null || true)
        [ -n "$bin" ] || for b in /usr/sbin/sshd /usr/bin/sshd /sbin/sshd; do [ -x $b ] && bin=$b && break; done
        [ -n "$bin" ] || die "no distro sshd found; start manually: $PREFIX/sbin/sshd -f $CONF"
        svc=sshd; [ -x /etc/init.d/ssh ] && svc=ssh
        mv "$bin" "$bin.distro-orig"
        cat > "$bin" <<EOF
#!/bin/sh
# wrapper managed by $PREFIX/install.sh; original is $bin.distro-orig
# drops any '-f file' given by the init script and uses the PQ config
for a; do shift; if [ "\${skip:-}" = 1 ]; then skip=; continue; fi
  case \$a in -f) skip=1; continue;; -f?*) continue;; esac; set -- "\$@" "\$a"; done
exec $PREFIX/sbin/sshd -f $CONF "\$@"
EOF
        chmod 755 "$bin"
        echo "$bin" > "$STATE/wrapped"; echo "$svc" > "$STATE/unit"; echo sysv > "$STATE/mode"
        say "restarting $svc"
        restart_service "$svc" || { warn "restart failed - rolling back"; cmd_rollback; exit 1; }
        warn "a distro openssh package upgrade will overwrite $bin; re-run activate afterwards"
    fi

    schedule_revert "$revert"
    say "ACTIVE. host key: $("$PREFIX/bin/ssh-keygen" -l -f "$HOSTKEY.pub")"
    echo
    echo "  Open a NEW ssh connection now. If it works run:  $PREFIX/install.sh confirm"
    echo "  Otherwise it auto-reverts to the distro sshd in ${revert}s."
}

cmd_confirm() {
    need_root
    rm -f "$STATE/pending"
    if is_systemd; then systemctl stop openssh-pq-revert.timer openssh-pq-revert.service >/dev/null 2>&1 || true; fi
    say "confirmed; auto-revert cancelled"
}

cmd_auto_revert() {
    [ -f "$STATE/pending" ] || exit 0
    logger -t openssh-pq "not confirmed in time, reverting to distro sshd" 2>/dev/null || true
    cmd_rollback
}

# ---------------------------------------------------------------- rollback
cmd_rollback() {
    need_root
    rm -f "$STATE/pending"
    mode=$(cat "$STATE/mode" 2>/dev/null || echo none)
    unit=$(cat "$STATE/unit" 2>/dev/null || true)
    case $mode in
    systemd)
        rm -f "/etc/systemd/system/$unit.d/$DROPIN_NAME"
        rmdir "/etc/systemd/system/$unit.d" 2>/dev/null || true
        if [ -f "$STATE/unit-created" ]; then
            systemctl disable --now "$unit" >/dev/null 2>&1 || true
            rm -f "/etc/systemd/system/$unit" "$STATE/unit-created"
            systemctl daemon-reload
        elif [ -f "$STATE/socket" ]; then           # Ubuntu: hand port back to the socket
            sock=$(cat "$STATE/socket"); systemctl daemon-reload
            systemctl stop "$unit" >/dev/null 2>&1 || true
            systemctl enable --now "$sock" >/dev/null 2>&1 || warn "could not re-enable $sock"
            rm -f "$STATE/socket"
        else
            restart_service "$unit" || warn "restart of $unit failed"
        fi ;;
    sysv)
        bin=$(cat "$STATE/wrapped")
        [ -e "$bin.distro-orig" ] && mv -f "$bin.distro-orig" "$bin"
        rm -f "$STATE/wrapped"
        restart_service "$unit" || warn "restart of $unit failed" ;;
    *) say "not active, nothing to roll back"; return 0 ;;
    esac
    rm -f "$STATE/mode" "$STATE/unit"
    say "rolled back to distro sshd"
}

cmd_uninstall() {
    need_root; yes=0; purge=0
    while [ $# -gt 0 ]; do case $1 in --yes|-y) yes=1; shift;; --purge) purge=1; shift;;
        *) die "unknown arg $1";; esac; done
    if [ $yes = 0 ]; then
        printf 'Remove %s, its config and symlinks? [y/N] ' "$PREFIX"; read -r a
        case $a in y|Y|yes) ;; *) die "aborted";; esac
    fi
    cmd_test_stop >/dev/null 2>&1 || true
    cmd_rollback
    if is_systemd; then systemctl stop openssh-pq-revert.timer openssh-pq-revert.service >/dev/null 2>&1 || true; fi
    for b in ssh scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan; do
        case $(readlink "/usr/local/bin/$b" 2>/dev/null) in "$PREFIX"/*) rm -f "/usr/local/bin/$b";; esac
    done
    rm -rf "$ETC" "$STATE"
    if [ $purge = 1 ]; then rm -f "$HOSTKEY" "$HOSTKEY.pub"
    else say "kept host key $HOSTKEY (use --purge to delete)"; fi
    cd /; rm -rf "$PREFIX" "$PREFIX.old" "$PREFIX.new"
    say "uninstalled"
}

cmd_status() {
    echo "binary : $("$PREFIX/bin/ssh" -V 2>&1 || echo 'not installed')"
    echo "config : $CONF"
    echo "mode   : $(cat "$STATE/mode" 2>/dev/null || echo inactive) $(cat "$STATE/unit" 2>/dev/null || true)"
    [ -f "$STATE/pending" ] && echo "pending: NOT confirmed - will auto-revert"
    [ -f "$TEST_PID" ] && echo "test   : running (pid $(cat "$TEST_PID"))"
    [ -f "$HOSTKEY.pub" ] && echo "hostkey: $("$PREFIX/bin/ssh-keygen" -l -f "$HOSTKEY.pub")"
    return 0
}

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

c=${1:-}; [ $# -gt 0 ] && shift
case $c in
    install)     cmd_install "$@" ;;
    test)        cmd_test "$@" ;;
    test-stop)   cmd_test_stop ;;
    activate)    cmd_activate "$@" ;;
    confirm)     cmd_confirm ;;
    auto-revert) cmd_auto_revert ;;
    rollback)    cmd_rollback ;;
    status)      cmd_status ;;
    uninstall)   cmd_uninstall "$@" ;;
    *)           usage; exit 1 ;;
esac
