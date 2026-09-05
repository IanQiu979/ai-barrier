# AI Barrier M7 Linux evidence — Ubuntu LTS

Captured 2026-09-05 by `scripts/acceptance-m7.sh` in an `ubuntu:24.04` Docker
container. This is Ubuntu 24.04.4 LTS **userland on Docker Desktop's LinuxKit
6.12.76 kernel**, aarch64. It is not an Ubuntu machine or VM, and no row below
is presented as bare-metal Ubuntu evidence.

| Evidence row | Verdict | Scope | Captured output |
|---|---|---|---|
| Config and `/proc` attribution | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `landlock=available abi=6 … PASS: config round-trip and /proc executable attribution` |
| Landlock deny, inheritance, symlink, sibling access | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `PASS: Landlock denies protected reads/writes through descendants and symlinks while siblings remain usable` |
| `/proc` watcher lock and restoration | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `PASS: /proc watcher detects a named process and restores its scratch-folder lock` |
| AI-user structural deny plus ACL grant/revoke | PASS | Docker: Ubuntu userland, LinuxKit host kernel; container root | `PASS: Linux AI user is denied by construction and explicit ACL grants round-trip` |
| Static binary, tarball, and `.deb` scratch install | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `ai-barrier-linux-arm64-1.0.0.tar.gz`; `ai-barrier_1.0.0_arm64.deb`; `PASS: … consumable and version-aligned` |
| Nix flake build | **UNPROVEN** | No Nix installation available; not run | `SKIP: nix is not installed in this Ubuntu environment` |
| Real Claude Code binary starts through Landlock | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `2.1.261 (Claude Code)` |
| Real Codex CLI binary starts through Landlock | PASS | Docker: Ubuntu userland, LinuxKit host kernel | `codex-cli 0.153.4` |
| Real Claude Code protected-file attempt | **UNPROVEN** | No Anthropic credential supplied to the container | `SKIP: … no CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY was provided` |
| Real Codex CLI protected-file attempt | **UNPROVEN** | No OpenAI credential supplied to the container | `SKIP: … no OPENAI_API_KEY was provided` |
| fanotify `FAN_OPEN_PERM` deny-at-open | **UNPROVEN** | Ordinary Docker lacked `CAP_SYS_ADMIN`; privileged Docker reached `fanotify_mark` but LinuxKit rejected both tested filesystems | Overlayfs: `fanotify_mark mount …: Invalid argument`; tmpfs: `fanotify_mark mount …: Invalid argument` |
| Ubuntu LTS on bare metal or in a full VM | **UNPROVEN** | No Ubuntu host/VM was available | Required follow-up: rerun this table on a real Ubuntu LTS kernel, especially fanotify and authenticated real-agent rows. |

## Exact fanotify boundary

The ordinary container returned:

```text
SKIP: Docker/root lacks CAP_SYS_ADMIN for FAN_OPEN_PERM
```

Two additional containers used `--privileged`. One protected a directory on
Docker's overlayfs and one used an executable tmpfs (`TMPDIR=/dev/shm`). Both
had a full effective capability mask and both failed at the same startup call:

```text
ai-barrier: fanotify_mark mount for /tmp/…/protected: Invalid argument
ai-barrier: fanotify_mark mount for /dev/shm/…/protected: Invalid argument
```

Thus the fanotify implementation compiled and reached the kernel API, but its
deny-at-open behavior was **not exercised**. A real Ubuntu LTS host or full VM
must prove the attributed `FAN_DENY` row. This is a known follow-up, not a pass.

## Reproduce

Inside Ubuntu LTS with the build prerequisites from the README:

```sh
scripts/acceptance-m7.sh --output=/tmp/m7-evidence.md
```

For the fanotify row, run the script or `make test-fanotify` as root on a real
Ubuntu filesystem with `CAP_SYS_ADMIN`. For the real-agent file-attempt rows,
install the named CLI versions (or later versions) and supply their documented
noninteractive credentials. The script returns nonzero for a demonstrated
failure, and writes `UNPROVEN` rather than converting a missing prerequisite
into a pass.
