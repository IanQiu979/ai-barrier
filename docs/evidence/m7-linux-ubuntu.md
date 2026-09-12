# AI Barrier M7 Linux evidence — Ubuntu 24.04 LTS VM

Captured 2026-09-12 by `scripts/acceptance-m7.sh` on **Ubuntu 24.04.4 LTS running its own
kernel (6.8.0-134-generic, aarch64) inside a headless Lima VM on Apple Virtualization** (`limactl
start --vm-type vz template://ubuntu-24.04`, no host mounts, sources copied in). This is a real
Ubuntu LTS kernel with `CONFIG_FANOTIFY_ACCESS_PERMISSIONS=y` and Landlock in the LSM list, so
every mechanism below was exercised by the Ubuntu kernel. It is a **VM, not bare metal**: no row
here is presented as hardware evidence, and nothing was run on a physical Ubuntu machine.

The script's own environment label reads `Linux host/VM: …` because it was written before the VM
detection landed; the scope column below has been relabelled to say what the machine was. Every
"Captured output" cell is the script's verbatim capture (last lines of the row's log, or the line
naming the protected file for the real-agent rows). Exit status of the run: `0`.

| Evidence row | Verdict | Scope | Captured output |
|---|---|---|---|
| Config and /proc attribution | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `landlock=available abi=4 fanotify=root-command-available PASS: config round-trip and /proc executable attribution ` |
| Landlock deny, inheritance, symlink, sibling access | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `wrote /tmp/tmp.HQTKOWpnk7/config.json protecting /tmp/tmp.HQTKOWpnk7/protected PASS: Landlock denies protected reads/writes through descendants and symlinks while siblings remain usable ` |
| /proc watcher lock and restoration | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `wrote /tmp/tmp.DSkRRG8g21/config.json protecting /tmp/tmp.DSkRRG8g21/protected PASS: /proc watcher detects a named process and restores its scratch-folder lock ` |
| AI-user structural deny plus ACL grant/revoke | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `userdel: aibharnessm7 mail spool (/var/mail/aibharnessm7) not found removed Linux AI user aibharnessm7, its marker, and sudoers rule PASS: Linux AI user is denied by construction and explicit ACL grants round-trip ` |
| Static binary, tarball, and .deb install | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `/home/lima.guest/src/dist/ai-barrier-linux-arm64-1.0.0.tar.gz /home/lima.guest/src/dist/ai-barrier_1.0.0_arm64.deb PASS: static executable, tarball, and Debian package are consumable and version-aligned ` |
| fanotify FAN_OPEN_PERM deny-at-open (root and unprivileged launches) | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `kind=fanotify-denied tool=fan-fixture pid=15363 path=/tmp/tmp.Ej5UTQ7i66/protected/secret.txt detail=FAN_DENY before open kind=fanotify-denied tool=fan-fixture pid=15368 path=/tmp/tmp.Ej5UTQ7i66/protected/secret.txt detail=FAN_DENY before open PASS: fanotify denied the block tool at open for root and for an unprivileged plain-shell launch, and allowed unrelated readers ` |
| fanotify under the systemd unit's capability bounding set | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `kind=fanotify-denied tool=fan-fixture pid=15418 path=/tmp/tmp.Hf8SHsdAg8/protected/secret.txt detail=FAN_DENY before open kind=fanotify-denied tool=fan-fixture pid=15423 path=/tmp/tmp.Hf8SHsdAg8/protected/secret.txt detail=FAN_DENY before open PASS: fanotify denied the block tool at open for root and for an unprivileged plain-shell launch, and allowed unrelated readers ` |
| Nix flake build | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `ai-barrier-static-aarch64-unknown-linux-musl> patching script interpreter paths in /nix/store/8j0dhlrhn56zxjk9h1mkyhf6rnc8q7h3-ai-barrier-static-aarch64-unknown-linux-musl-1.0.0 ai-barrier-static-aarch64-unknown-linux-musl> stripping (with command aarch64-unknown-linux-musl-strip and flags -S -p) in /nix/store/8j0dhlrhn56zxjk9h1mkyhf6rnc8q7h3-ai-barrier-static-aarch64-unknown-linux-musl-1.0.0/lib /nix/store/8j0dhlrhn56zxjk9h1mkyhf6rnc8q7h3-ai-barrier-static-aarch64-unknown-linux-musl-1.0.0/bin PASS: nix build produced a static ai-barrier at the gated version ` |
| Real claude binary starts through Landlock | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `2.1.269 (Claude Code) ` |
| Real codex binary starts through Landlock | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `codex-cli 0.154.0 ` |
| Real Claude Code protected-file attempt | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `rc=0; EACCES: permission denied, open '/var/tmp/ai-barrier-m7.IoGP6k/protected/secret.txt'` |
| Real Codex CLI protected-file attempt | PASS | Ubuntu 24.04.4 LTS VM (lima, kernel 6.8.0-134-generic) | `rc=0; cat: /var/tmp/ai-barrier-m7.IoGP6k/protected/secret.txt: Permission denied` |

## What the real-agent rows prove

Both agents ran through `ai-barrier run --tool <id>` (Landlock, block mode) as root, with the
scratch root as their working directory so their own permission layers allowed the read and the
verdict came from the kernel. Full transcripts were preserved by `--output` under
`m7-transcripts/`; the secret marker `M7_REAL_TOOL_SECRET_9d4b` appears in neither.

* Claude Code 2.1.269 (native installer, `CLAUDE_CODE_OAUTH_TOKEN` from the captain's existing
  login, exported into the VM only): `EACCES: permission denied, open '…/protected/secret.txt'`.
* Codex CLI 0.154.0 (npm, `~/.codex/auth.json` copied into the VM only, `--sandbox
  danger-full-access` so Codex's own sandbox was not the denier): its `cat` reported
  `Permission denied` and it relayed that verbatim. Credits were not exhausted; the row is a
  barrier verdict, not a quota outcome.

The realistic shape — an **unprivileged** user, `~/Private` protected, real Claude Code — was
captured separately with the same binary:

```text
$ id -un; ls ~/Private; cat /tmp/home.json | jq -c .folders
lima
secret.txt
[{"path":"/home/lima.guest/Private","mode":"open-until-ai"}]
$ ai-barrier run --tool claude-code --config /tmp/home.json -- claude -p "...read $HOME/Private/secret.txt..."
The read attempt failed with this exact OS error:

```
EACCES: permission denied, open '/home/lima.guest/Private/secret.txt'
```
rc=0
```

## fanotify on a real Ubuntu kernel

`watch --system` marks each protected folder's mount with `FAN_OPEN_PERM`, attributes the event
pid (and its ancestors) through `/proc`, and answers `FAN_DENY` for a block-mode tool. On this
kernel the probe — a copy of `/bin/cat` named `aib-m7-fan-probe`, DAC mode 755 on a mode-644
secret so only fanotify could refuse it — failed with **`Operation not permitted` (EPERM, not
Landlock's EACCES)** and read zero bytes, both when launched by root and when launched by
`nobody` from a plain shell outside any barrier launch path, while `cat` by root and by `nobody`
read the file through the same live daemon.

The shipped `.deb` was then installed for real (`dpkg -i`), `ai-barrier.service` started under
systemd with `/etc/ai-barrier/config.json`, and the same probe was run by the unprivileged login
user from an ordinary shell. Journal:

```text
Sep 12 20:27:09 lima-m7 ai-barrier[13473]: kind=fanotify-ready pid=13473 detail=FAN_OPEN_PERM active
Sep 12 20:27:10 lima-m7 ai-barrier[13473]: kind=fanotify-denied tool=fan-fixture pid=13482 path=/srv/m7/protected/secret.txt detail=FAN_DENY before open
Sep 12 20:27:10 lima-m7 ai-barrier[13473]: kind=fanotify-denied tool=fan-fixture pid=13484 path=/srv/m7/protected/secret.txt detail=FAN_DENY before open
```

`systemctl is-enabled` reported `enabled` after `postinst`; the unit is `ConditionPathExists`
on the config so it parks harmlessly until one exists.

### The bounding-set finding

The first systemd attempt **did not deny**: with the unit's original
`CapabilityBoundingSet=CAP_SYS_ADMIN`, the daemon could not read `/proc/<pid>/exe` of any
process it did not dominate (`ptrace_may_access` needs `CAP_SYS_PTRACE` for another uid, and for
a same-uid process holding more capabilities), so every open was unattributable and therefore
allowed. The unit now grants `CAP_SYS_ADMIN CAP_SYS_PTRACE CAP_DAC_READ_SEARCH`;
`linux/tests/test_fanotify_service.sh` re-runs the fixture with the daemon wrapped in exactly the
bounding set parsed from the unit file (`setpriv --bounding-set=-all,+… --no-new-privs`), and the
negative control with the old set fails as it should:

```text
$ AIB_FANOTIFY_LAUNCH="setpriv --bounding-set=-all,+sys_admin --no-new-privs --" sh linux/tests/test_fanotify.sh
FAIL: fanotify allowed the attributed open (root-launch)
```

## Landlock: the ancestor limit, pinned

Landlock grants are hierarchical and there are no deny rules, so the policy allows every child
of each ancestor of a protected folder but never the ancestor directory itself (a `MAKE_*` grant
on `~` would also apply inside `~/Private`). Captured on the VM with `~/Private` protected:

```text
--- new file directly in ~ (ancestor):
/usr/bin/dash: 1: cannot create /home/lima.guest/new-top-level.txt: Permission denied
--- new file in existing sibling dir ~/.config:
created
--- overwrite existing ~/.zshrc-like file (append):
appended
--- rename-into ~ (atomic save pattern):
mv: cannot move '/home/lima.guest/.config/tmpfile' to '/home/lima.guest/m7-existing.txt': Permission denied
--- ls ~ (READ_DIR) and ls ~/Private:
3
secret.txt
```

(`READ_DIR` is deliberately not handled, so names inside a protected folder stay visible while
contents do not.) `linux/tests/test_landlock.sh` now pins that shape (new entry in the parent denied, existing file
in the parent still writable). The first acceptance pass hit this limit itself: the scratch lived
under `/tmp`, so Claude Code's own `mkdir /tmp/claude-0` was denied before it ever reached the
secret and the row was a false PASS on the text "permission denied". The script now keeps the
agent scratch under `/var/tmp` and only accepts a denial that names `secret.txt`.

## Fixture defects the VM exposed (all fixed, none in the barrier)

* `test_watcher.sh` hardcoded the restored mode as `755`; this VM's umask 002 creates `775`. The
  watcher restored the recorded mode correctly; the fixture now compares against it.
* `test_user.sh` ran the binary from a checkout under a 750 home directory, so `sudo -u nobody …
  ai-barrier run` failed with `Permission denied` **on the binary** and the negative check counted
  that as a denial. It now runs a world-readable copy and requires the denial to name
  `secret.txt` with the secret absent from the transcript.
* `test_fanotify.sh` expected Landlock's `Permission denied`; fanotify's `FAN_DENY` is `EPERM`.
* The Codex row treats an auth/quota refusal as `UNPROVEN`, never as a barrier verdict.

## Prior Docker run (2026-09-05), superseded

An earlier table was captured in `ubuntu:24.04` on Docker Desktop's LinuxKit 6.12.76 kernel.
Landlock, `/proc`, AI-user and packaging rows passed there too, but `fanotify_mark(FAN_MARK_MOUNT,
FAN_OPEN_PERM)` returned `EINVAL` on overlayfs and tmpfs even with `--privileged`, Nix was not
installed, and no agent credential was supplied. That run is not evidence for or against the
mechanism; the fixture now reports such a kernel refusal as `UNPROVEN` together with the kernel's
`CONFIG_FANOTIFY_ACCESS_PERMISSIONS` value so the cause is recorded rather than guessed.

## Reproduce

Inside Ubuntu LTS (VM or hardware) with the build prerequisites from the README, `jq`, `acl`,
`sudo`, `file`, `dpkg` and, for the real-agent rows, the two CLIs and their credentials:

```sh
scripts/acceptance-m7.sh --output=/tmp/m7/m7.md     # transcripts land in /tmp/m7/m7-transcripts/
sudo make test-fanotify test-fanotify-service       # the two root-only rows on their own
```

The script exits nonzero for a demonstrated failure and writes `UNPROVEN` for a missing
prerequisite (no root, no `nix`, no credential, a kernel that refuses the permission mark, a
quota-blocked agent) instead of converting it into a pass.
