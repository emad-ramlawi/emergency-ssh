#!/bin/sh
# tests/suite.sh - end-to-end test, runs INSIDE a disposable container as root.
#   /pkg   = extracted release directory (read-only)
#   usage: suite.sh [--no-activate]     (--no-activate: no init system / no distro sshd)
set -u
NO_ACTIVATE=0; [ "${1:-}" = "--no-activate" ] && NO_ACTIVATE=1
PASS=0; FAIL=0
I=/opt/openssh/install.sh
ok()   { echo "PASS: $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
expect_ok()   { d=$1; shift; if "$@" >/tmp/o 2>&1; then ok "$d"; else bad "$d"; sed 's/^/      /' /tmp/o | tail -8; fi; }
expect_fail() { d=$1; shift; if "$@" >/tmp/o 2>&1; then bad "$d (unexpectedly succeeded)"; sed 's/^/      /' /tmp/o | tail -4; else ok "$d"; fi; }
# command must FAIL *and* print the given error (so it failed for the right reason)
expect_err()  { d=$1; pat=$2; shift 2
    if "$@" >/tmp/o 2>&1; then bad "$d (unexpectedly succeeded)"
    elif grep -q "$pat" /tmp/o; then ok "$d"
    else bad "$d (wrong error, wanted: $pat)"; sed 's/^/      /' /tmp/o | tail -4; fi; }
as_tester() { su tester -s /bin/sh -c "$*"; }

NEWSSH="/opt/openssh/bin/ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o IdentitiesOnly=yes"
OLDSSH="/usr/bin/ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o IdentitiesOnly=yes"
pq_login()      { as_tester "$NEWSSH -p $1 -i ~/.ssh/id_mldsa44_ed25519 127.0.0.1 echo PQ-OK" | grep -q PQ-OK; }
classic_login() { as_tester "$OLDSSH -p $1 -i ~/.ssh/id_ed25519 127.0.0.1 echo CLASSIC-OK" | grep -q CLASSIC-OK; }
new_classic()   { as_tester "$NEWSSH -p $1 -i ~/.ssh/id_ed25519 127.0.0.1 true"; }
pq_try()        { p=$1; shift; as_tester "$NEWSSH -p $p $* -i ~/.ssh/id_mldsa44_ed25519 127.0.0.1 true"; }
wait_port()     { n=0; while [ $n -lt 40 ]; do pq_login "$1" 2>/dev/null && return 0; n=$((n+1)); sleep 0.5; done; return 1; }
wait_classic()  { n=0; while [ $n -lt 40 ]; do classic_login "$1" 2>/dev/null && return 0; n=$((n+1)); sleep 0.5; done; return 1; }
is_inactive()   { $I status | grep -q "mode   : inactive"; }

echo "### $(. /etc/os-release; echo "$PRETTY_NAME") | init: $(cat /proc/1/comm)"

# ---------------------------------------------------------------- setup
if ! id tester >/dev/null 2>&1; then
    useradd -m -s /bin/sh tester 2>/dev/null || adduser -D -s /bin/sh tester
fi
sed -i 's/^tester:!*:/tester:*:/' /etc/shadow     # unlocked, but no password
as_tester 'mkdir -p ~/.ssh && chmod 700 ~/.ssh'

# ---------------------------------------------------------------- install
expect_ok   "install.sh install"                 /pkg/install.sh install
expect_ok   "install is idempotent (2nd run)"    /pkg/install.sh install
expect_ok   "binaries have no shared-lib deps"   sh -c '! grep -q "ld-linux\|libc.so" /opt/openssh/sbin/sshd'
expect_ok   "ssh -V is 10.6+"                    sh -c '/opt/openssh/bin/ssh -V 2>&1 | grep -q "OpenSSH_10\.[6-9]\|OpenSSH_1[1-9]"'
expect_ok   "mldsa44 host key exists"            grep -q '^ssh-mldsa44-ed25519 ' /etc/ssh/ssh_host_mldsa44_ed25519_key.pub
expect_ok   "host key is private (0600)"         sh -c '[ "$(stat -c %a /etc/ssh/ssh_host_mldsa44_ed25519_key)" = 600 ]'
expect_ok   "sshd -t accepts config"             /opt/openssh/sbin/sshd -t -f /etc/openssh-pq/sshd_config
expect_ok   "client tools linked in /usr/local/bin" sh -c '[ "$(readlink /usr/local/bin/ssh)" = /opt/openssh/bin/ssh ]'
expect_ok   "ssh-keysign has no setuid bit"      sh -c '[ ! -u /opt/openssh/libexec/ssh-keysign ]'

expect_ok   "user creates mldsa44-ed25519 key"   as_tester '/opt/openssh/bin/ssh-keygen -q -t mldsa44-ed25519 -N "" -f ~/.ssh/id_mldsa44_ed25519'
expect_ok   "user creates ed25519 key"           as_tester '/opt/openssh/bin/ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519'
as_tester 'cat ~/.ssh/id_mldsa44_ed25519.pub ~/.ssh/id_ed25519.pub > ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys'

# ---------------------------------------------------------------- test mode
expect_ok   "test sshd starts on 2222"           $I test --port 2222
expect_ok   "PQ login works on 2222"             wait_port 2222
expect_ok   "kex used is mlkem768x25519"         sh -c "su tester -s /bin/sh -c '$NEWSSH -v -p 2222 -i ~/.ssh/id_mldsa44_ed25519 127.0.0.1 true' 2>&1 | grep -q 'kex: algorithm: mlkem768x25519-sha256'"
expect_ok   "server host key is mldsa44"         sh -c "su tester -s /bin/sh -c '$NEWSSH -v -p 2222 -i ~/.ssh/id_mldsa44_ed25519 127.0.0.1 true' 2>&1 | grep -q 'Server host key: ssh-mldsa44-ed25519'"
expect_ok   "sftp works"                         as_tester "echo pwd | /opt/openssh/bin/sftp -b - -P 2222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i ~/.ssh/id_mldsa44_ed25519 127.0.0.1"
expect_err  "ed25519 user key rejected"          "Permission denied (publickey)"     new_classic 2222
expect_err  "curve25519 (non-PQ) kex rejected"   "no matching key exchange method"   pq_try 2222 -o KexAlgorithms=curve25519-sha256
expect_err  "ed25519 host key not offered"       "no matching host key type"         pq_try 2222 -o HostKeyAlgorithms=ssh-ed25519
expect_err  "aes128 cipher rejected"             "no matching cipher"                pq_try 2222 -o Ciphers=aes128-ctr
expect_err  "password auth not offered"          "Permission denied (publickey)"     pq_try 2222 -o PubkeyAuthentication=no
cp /etc/ssh/ssh_config /tmp/ssh_config.bak 2>/dev/null || true
echo "SomeDistroPatchedOption yes" >> /etc/ssh/ssh_config
expect_ok   "client ignores distro /etc/ssh/ssh_config" pq_login 2222
cp /tmp/ssh_config.bak /etc/ssh/ssh_config 2>/dev/null || sed -i '/SomeDistroPatchedOption/d' /etc/ssh/ssh_config
expect_ok   "test sshd stops"                    $I test-stop

if [ $NO_ACTIVATE = 1 ]; then
    echo "### RESULT: $PASS passed, $FAIL failed (activate tests skipped)"; [ $FAIL = 0 ]; exit
fi

# ---------------------------------------------------------------- activate / revert / rollback
expect_ok   "distro sshd works before activate"  wait_classic 22
mv /home/tester/.ssh/authorized_keys /tmp/ak
expect_fail "activate refuses w/o mldsa authorized key" $I activate
mv /tmp/ak /home/tester/.ssh/authorized_keys

# a session opened BEFORE the switch must survive it
as_tester "$OLDSSH -p 22 -i ~/.ssh/id_ed25519 127.0.0.1 'sleep 12; echo SURVIVED'" > /tmp/survive 2>&1 &
sleep 2
expect_ok   "activate (auto-revert 20s)"         $I activate --revert-after 20
expect_ok   "PQ login works on port 22"          wait_port 22
expect_err  "ed25519 key rejected on port 22"    "Permission denied (publickey)" new_classic 22
expect_ok   "status shows pending revert"        sh -c "$I status | grep -q pending"
wait; expect_ok "pre-existing session survived restart" grep -q SURVIVED /tmp/survive

sleep 22
expect_ok   "auto-revert happened (not confirmed)" is_inactive
expect_ok   "distro sshd back on 22 after revert" wait_classic 22

expect_ok   "activate again"                     $I activate --revert-after 15
expect_ok   "confirm"                            $I confirm
sleep 17
expect_ok   "still active after revert deadline" sh -c "$I status | grep -q 'mode   : \(systemd\|sysv\)'"
expect_ok   "PQ login on 22 after confirm"       wait_port 22
if [ -d /run/systemd/system ]; then
    u=$(sed -n 1p /var/lib/openssh-pq/unit)
    expect_ok "systemctl reload $u"              systemctl reload "$u"
    expect_ok "PQ login after reload"            wait_port 22
fi
expect_ok   "re-install (upgrade) while active"  /pkg/install.sh install
expect_ok   "PQ login after upgrade"             wait_port 22
expect_fail "activate twice is refused"          $I activate

expect_ok   "rollback"                           $I rollback
expect_ok   "distro sshd back on 22"             wait_classic 22
expect_ok   "uninstall"                          $I uninstall --yes
expect_ok   "/opt/openssh removed"               sh -c '[ ! -e /opt/openssh ] && [ ! -L /usr/local/bin/ssh ]'
expect_ok   "distro sshd still works"            wait_classic 22

echo "### RESULT: $PASS passed, $FAIL failed"
[ $FAIL = 0 ]
