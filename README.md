# emergency-ssh: post-quantum-only OpenSSH for any Linux server

A **static OpenSSH 10.6p2** build (no shared-library dependencies, runs on any
x86_64 or ARM64 Linux) plus an installer that swaps it in for the distro `sshd`, with
**post-quantum-only** crypto, a test mode, an automatic dead-man revert and a
one-command rollback.

The server accepts **only `id_mldsa44_ed25519` keys** (ML-DSA-44 + Ed25519 hybrid
signatures) and **only post-quantum key exchange** (ML-KEM / sntrup hybrids).

## Quick start (quick and dirty)

On the server, logged in as the user you'll SSH in as:

```sh
# 1. add your PQ public key (contents of ~/.ssh/id_mldsa44_ed25519.pub on your client)
echo 'ssh-mldsa44-ed25519 AAAA... you@laptop' >> ~/.ssh/authorized_keys

# 2. download + install (doesn't touch the running sshd yet)
curl -fL https://github.com/emad-ramlawi/emergency-ssh/releases/latest/download/openssh-10.6p2-linux-$(uname -m)-static.tar.gz | tar xz
sudo ./openssh-10.6p2-linux-$(uname -m)-static/install.sh install

# 3. switch the system sshd to the PQ one (auto-reverts in 5 min unless confirmed)
sudo /opt/openssh/install.sh activate

# 4. from a NEW terminal on your client, check you get in:  ssh user@server
#    then make it permanent:
sudo /opt/openssh/install.sh confirm
```

Locked out? Wait 5 minutes and the old sshd comes back by itself. To undo the
whole thing later, run `sudo /opt/openssh/install.sh rollback`. The step-by-step
tutorial below explains each stage and adds a side-port test.

---

## Tutorial: switch an existing server to post-quantum SSH

You are logged into the server with your current (RSA/Ed25519) key. These steps
move it to PQ-only without ever losing access.

### Step 0: on your client: have a PQ key and OpenSSH ≥ 10.6

```sh
ssh -V                                        # must say OpenSSH_10.6 or newer
ls ~/.ssh/id_mldsa44_ed25519.pub || ssh-keygen -t mldsa44-ed25519
cut -d' ' -f1 ~/.ssh/id_mldsa44_ed25519.pub   # must print exactly: ssh-mldsa44-ed25519
```

If it prints `ssh-mldsa44-ed25519@openssh.com`, the key was made with 10.4/10.5
and won't work: generate a new one.

### Step 1: add the PQ public key to the server **first** (using your old key)

```sh
ssh-copy-id -i ~/.ssh/id_mldsa44_ed25519.pub user@server
# or: cat ~/.ssh/id_mldsa44_ed25519.pub | ssh user@server 'cat >> ~/.ssh/authorized_keys'
```

The old distro sshd doesn't understand this key type and simply skips that line.
Your old key keeps working. (If you log in as root, it goes in
`/root/.ssh/authorized_keys`.)

### Step 2: copy the package to the server and install

```sh
# on the server
A=$(uname -m)        # x86_64 or aarch64
curl -fLO https://github.com/emad-ramlawi/emergency-ssh/releases/latest/download/openssh-10.6p2-linux-$A-static.tar.gz
curl -fLO https://github.com/emad-ramlawi/emergency-ssh/releases/latest/download/openssh-10.6p2-linux-$A-static.tar.gz.sha256
sha256sum -c openssh-10.6p2-linux-$A-static.tar.gz.sha256
tar xzf openssh-10.6p2-linux-$A-static.tar.gz
cd openssh-10.6p2-linux-$A-static
sudo ./install.sh install
```

No internet on the server? `scp` the `.tar.gz` there from your machine instead.
`install` does **not** touch the running sshd. Write down the host key
fingerprint it prints (`SHA256:...  (MLDSA44-ED25519)`).

### Step 3: test on a side port (old sshd keeps running on 22)

```sh
sudo /opt/openssh/install.sh test               # on the server: test sshd on port 2222
ssh -p 2222 user@server                         # on the client, NEW terminal
```

Check that the fingerprint shown matches step 2 and that you get a shell. If port
2222 is blocked by a firewall or cloud security group, tunnel through the old sshd
instead: `ssh -L 2222:127.0.0.1:2222 user@server`, then `ssh -p 2222 user@127.0.0.1`.
Then `sudo /opt/openssh/install.sh test-stop`.

### Step 4: switch port 22 over (with a safety net)

**Keep your current session open**, then on the server:

```sh
sudo /opt/openssh/install.sh activate
```

From the client, in a **new** terminal:

```sh
ssh user@server
```

ssh will ask you to accept the server's new host key (its type changed). Compare the
fingerprint with step 2 and accept. If you get a shell:

```sh
sudo /opt/openssh/install.sh confirm
```

**If anything went wrong, do nothing.** After 5 minutes the distro sshd comes
back by itself, and your open session survives the switch either way.

### Step 5 (recommended): disable your old RSA/ECDSA/Ed25519 keys

We recommend commenting out (putting `#` in front of) the old `ssh-rsa`,
`ecdsa-sha2-*` and `ssh-ed25519` lines in `~/.ssh/authorized_keys` once step 4
is **confirmed**. The PQ sshd already ignores them, but they would still let
someone in if the server ever goes back to the distro sshd.

> ⚠️ Comment them out, don't delete them. Before any `rollback`, remove the `#`
> again, because a distro sshd older than 10.6 can't use your PQ key.

---

## Commands

| Command | What it does |
|---|---|
| `install.sh install [--port N]` | Copies the programs to `/opt/openssh`, creates the mldsa44 host key, writes the PQ config, links client tools into `/usr/local/bin`. Safe to re-run (also used for upgrades). |
| `install.sh test [--port N]` | Starts a temporary sshd on port 2222 (default) next to the real one. |
| `install.sh test-stop` | Stops the test sshd. |
| `install.sh activate [--revert-after SEC] [--force]` | Points the system's sshd service at the new sshd. **Refuses** if no `authorized_keys` contains an mldsa44 key (`--force` overrides). Auto-reverts after 300 s unless confirmed. If the new sshd fails to start, rolls back immediately. |
| `install.sh confirm` | Keeps the new sshd (cancels the auto-revert). |
| `install.sh rollback` | Goes back to the distro sshd. |
| `install.sh status` | Shows version, mode, pending revert, host key fingerprint. |
| `install.sh uninstall [--yes] [--purge]` | Rollback + removes everything. `--purge` also deletes the host key. |

After `install`, the script lives at `/opt/openssh/install.sh`.

---

## What the server accepts

| | Allowed | Notes |
|---|---|---|
| User keys | `ssh-mldsa44-ed25519`, `ssh-mldsa44-ed25519-cert` | RSA/ECDSA/Ed25519 user keys are rejected |
| Host key | `ssh-mldsa44-ed25519` | `/etc/ssh/ssh_host_mldsa44_ed25519_key` |
| Key exchange | `mlkem768x25519-sha256`, `sntrup761x25519-sha512`, `mlkem768nistp256-sha256` | all hybrid post-quantum |
| Ciphers | `aes256-gcm`, `chacha20-poly1305`, `aes256-ctr` | 256-bit only (Grover halves key strength) |
| MACs | `hmac-sha2-512-etm`, `hmac-sha2-256-etm` | only used with `aes256-ctr` |
| Passwords | **disabled** | public key only (`AuthenticationMethods publickey`) |
| Forwarding | **disabled** | `DisableForwarding yes`: no `-L`/`-R`/`-D`/`-A`/X11 (see below) |

**Why `mldsa44-ed25519`?** Each signature contains an ML-DSA-44 (FIPS 204,
post-quantum) signature *and* an Ed25519 signature, and both must verify. To forge
one, an attacker has to break both schemes. As of OpenSSH 10.6 it is the only
post-quantum signature algorithm OpenSSH has (there's no ML-DSA-65/87 yet).

The config is `/etc/openssh-pq/sshd_config`. Edit it like any `sshd_config`
(e.g. `Port`, `AllowUsers`), then check it with `/opt/openssh/sbin/sshd -t` and
reload with `systemctl reload ssh` / `sshd`.

**Forwarding is off by default.** Shell, `scp`, `sftp` and `rsync` work, but
port forwarding (`-L`, `-R`, `-D`), jump hosts (`ssh -J` through this server),
agent forwarding (`-A`) and X11 are refused. With it on, a stolen key would also
give a tunnel into everything the server can reach. If you need tunnels, change it
to `DisableForwarding no`, or allow it for one user by adding this at the **end**
of the file:

```
Match User alice
    DisableForwarding no
```

Upgrading an existing install keeps your `sshd_config` (the new template goes to
`sshd_config.new`), so add `DisableForwarding yes` yourself if you want it.

---

## Client side

- The client must be **OpenSSH ≥ 10.6**. The package includes one: after
  `install`, `/usr/local/bin/ssh` (and `scp`, `sftp`, `ssh-keygen`, `ssh-agent`, ...)
  point to it.
- Keys made with OpenSSH **10.4 / 10.5** use the old name
  `ssh-mldsa44-ed25519@openssh.com` and **don't work** with 10.6. Generate new ones.
- The first connection after `activate` shows a new host key prompt (the host key
  type changed). Compare it with the fingerprint printed by `install`/`status`.
- To force PQ-only from the client side for a host, put this in `~/.ssh/config`:
  ```
  Host myserver
      KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512
      HostKeyAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
      PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519,ssh-mldsa44-ed25519-cert
      IdentityFile ~/.ssh/id_mldsa44_ed25519
  ```
- GitHub/GitLab and most libraries don't accept mldsa44 keys yet. Keep your
  regular key for those.

---

## What gets changed on the server

| Path | Purpose |
|---|---|
| `/opt/openssh/` | programs (`bin/`, `sbin/sshd`, `libexec/`). On upgrade the previous copy is kept as `/opt/openssh.old` |
| `/etc/openssh-pq/sshd_config` | server config (PQ-only) |
| `/etc/openssh-pq/ssh_config` | config for the bundled client |
| `/etc/ssh/ssh_host_mldsa44_ed25519_key{,.pub}` | host key |
| `/var/empty`, user `sshd` | privilege-separation chroot and user (created if missing) |
| `/usr/local/bin/ssh` etc. | symlinks to the static client tools (never overwrites real files) |
| `/var/lib/openssh-pq/` | state used by `rollback`/`status` |
| `/etc/systemd/system/<ssh\|sshd>.service.d/50-openssh-pq.conf` | **only while activated**: a drop-in that points the distro service at `/opt/openssh/sbin/sshd` |

The distro `openssh-server` package and `/etc/ssh/sshd_config` are **not
modified**. Rollback just removes the drop-in. Because the static build reads its
own `/etc/openssh-pq/`, distro crypto-policies (RHEL/Rocky/Alma/Amazon Linux) and
distro-patched config options can't break or weaken it.

On **Ubuntu 22.10+**, `ssh.socket` (socket activation needs an Ubuntu-only patch)
is disabled during `activate` and re-enabled by `rollback`.

---

## Tested distros

All tests run in disposable containers with real systemd and networking turned off.

| Distro | Result |
|---|---|
| Debian 12, Debian 13 | ✅ full suite |
| Ubuntu 22.04 LTS, Ubuntu 24.04 LTS (with `ssh.socket`) | ✅ full suite |
| Rocky Linux 8, Rocky Linux 9, AlmaLinux 10 | ✅ full suite |
| Amazon Linux 2023 | ✅ full suite |
| CentOS 7 (EOL) | ✅ install + test mode (no distro sshd to swap) |

The full suite has 46 checks: install and re-install; the binaries are static; the
host key and its permissions; PQ login, sftp, kex = `mlkem768x25519`, host key =
mldsa44; ed25519 key / curve25519 kex / ed25519 host key / aes128 / password are
all **rejected for the right reason**; the client ignores distro `ssh_config`;
activate refuses without an mldsa key; a pre-existing session survives the switch;
auto-revert; confirm; `systemctl reload`; upgrade while active; rollback;
uninstall; the distro sshd works again.

Run them yourself (needs `podman`):

```sh
./build.sh
tests/run.sh                    # all distros in parallel, logs in tests/logs/
tests/run.sh debian13 rocky9    # just some
```

**Not tested:** non-systemd init systems (OpenRC / sysvinit), SELinux in
enforcing mode on real RHEL hosts, ARM.

---

## Building from source

```sh
./build.sh        # needs docker or podman, curl, gpg
```

1. Downloads OpenSSH 10.6p2 and libxcrypt 4.5.2.
2. Verifies their GPG signatures against **pinned fingerprints**. The public
   keys are in [`keys/`](keys/):
   - OpenSSH: `7168 B983 815A 5EEF 59A4  ADFD 2A3F 414E 7360 60BA` (Damien Miller)
   - libxcrypt: `678C E3FE E430 3115 96DB  8C16 F52E 9800 7594 C21D` (Björn Esser)
3. Compiles in an Alpine (musl) container, statically linked against
   OpenSSL 3.5 and libxcrypt.
4. Checks that every binary is static and supports mldsa44, then writes
   `dist/openssh-<ver>-linux-<arch>-static.tar.gz` and a `.sha256`.

Other version: `OPENSSH_VER=10.6p2 ./build.sh`. ARM64 on an x86 machine:
`ARCH=aarch64 ./build.sh` (needs qemu-user binfmt, slow).

**Releases are built by GitHub Actions** ([`.github/workflows/release.yml`](.github/workflows/release.yml))
on native x86_64 and ARM64 runners: push a tag (`git tag v10.6p2-2 && git push --tags`)
and both tarballs + `.sha256` files get attached to that release.

---

## Staying up to date

The binary has OpenSSH, OpenSSL and libxcrypt built in, so distro updates
(`apt`/`dnf upgrade`) **don't** patch it. Check now and then:

```sh
./update-check.sh      # exit 0 = up to date, 1 = update available, 2 = check failed
```

It compares the versions pinned in `build.sh` (and the OpenSSL inside your
build/install) with the newest OpenSSH release, Alpine's current OpenSSL and the
newest libxcrypt, and prints the exact steps if something is newer. It changes
nothing itself. An OpenSSL-only update needs no file changes: just tag a new
release so GitHub rebuilds against the new OpenSSL.

---

## Limitations, read before deploying

- **x86_64 and aarch64 (ARM64) only.** The test suite runs on x86_64; the ARM build
  is checked (static, mldsa44 support) but not run through the distro suite.
- **Only users in `/etc/passwd` can log in.** The static build has no PAM/NSS, so
  LDAP / SSSD / FreeIPA / AD users can't log in through it.
- **No PAM**, so no PAM session modules (`pam_limits`, `pam_systemd`, MOTD via PAM,
  …). `/etc/motd` is still shown.
- **No `lastlog`/`wtmp` records** (`last`, `lastlog` won't show these logins).
  Logins are logged to syslog/journal (`LogLevel VERBOSE` includes the key
  fingerprint).
- **No hardware security keys (FIDO/`sk-` keys).** Those aren't post-quantum anyway.
- **Distro package upgrades:** with systemd, the drop-in survives `openssh-server`
  upgrades. Without systemd, the `/usr/sbin/sshd` wrapper gets overwritten by an
  upgrade, so re-run `activate`.
- Keep **console / out-of-band access** (cloud serial console, KVM, IPMI) for
  any server where you change sshd. The auto-revert covers most mistakes, not all.

## Recovery

- Locked out but the 5-minute revert hasn't fired yet: wait.
- With console access: `sudo /opt/openssh/install.sh rollback`.
- By hand (systemd):
  ```sh
  rm -f /etc/systemd/system/ssh*.service.d/50-openssh-pq.conf /var/lib/openssh-pq/mode /var/lib/openssh-pq/pending
  systemctl daemon-reload
  systemctl restart ssh || systemctl restart sshd
  ```

## Licenses

OpenSSH (BSD), OpenSSL (Apache-2.0), libxcrypt (LGPL-2.1+), zlib, musl (MIT).
License texts ship in `share/licenses/` inside the package. libxcrypt is LGPL and
statically linked: `build.sh` together with the pinned sources lets anyone
rebuild and relink it.
