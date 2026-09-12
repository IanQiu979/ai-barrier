# AI Barrier M7 Linux Design

## Approved milestone

This design implements the binding “M7 — Linux” milestone from
`/Users/Guestyyyyyyyy/Desktop/Test/ai-barrier-progression.md`: Landlock-backed
`ai-barrier run`, the M3 separate AI-user model, root fanotify
`FAN_OPEN_PERM` denial with PID attribution, a `/proc` watcher, and static,
Debian, and Nix packaging. M8 and every Apple Endpoint Security concern are
outside this milestone.

## Architecture

The existing Swift package remains the macOS product. Linux is a native C11
program under `linux/`, built separately by `Makefile`. This avoids pulling
AppKit, Security, CryptoKit, LocalAuthentication, libproc, and Seatbelt into a
Linux build and produces a genuinely static executable with the host C
toolchain.

The Linux binary reads the same `folders`, `tools`, `watcher`, and `agentUser`
JSON fields as macOS. Its components are deliberately narrow:

- `config` owns parsing, validation, default catalog creation, and atomic JSON
  persistence.
- `proc` reads `/proc/<pid>/{stat,status,exe,cmdline}` and attributes a process
  or any ancestor to a configured tool.
- `landlock` builds an allow-list complement around each protected subtree,
  then restricts the current process before `execve`. The policy handles all
  filesystem rights supported by the running Landlock ABI and is inherited by
  descendants. Directory enumeration is intentionally not handled because a
  parent rule granting `READ_DIR` would also grant it inside a protected child;
  file reads, execution, mutation, creation, removal, rename/refer, and
  supported truncate/ioctl operations are handled.
- `fanotify` runs as root, marks every mount containing a protected folder,
  resolves permission-event file descriptors, attributes the event PID through
  its ancestor chain, and sends `FAN_DENY` before a block-mode open completes.
  Alert and unrelated opens receive `FAN_ALLOW`. Every permission event gets a
  response, including error paths.
- `watch` uses `/proc` for the unprivileged detect-and-react fallback. It locks
  plain folders while a block-mode tool runs and restores recorded ownership
  and mode when the last offender exits. `watch --system` uses fanotify instead
  of polling.
- `user`, `grant`, and `revoke` create a locked-password Linux account in its
  own group, constrain passwordless sudo to configured agent executables, seal
  protected folders to the captain, and use POSIX default ACLs for explicit
  collaboration directories.

## Security invariants

- A block-mode `run` refuses to execute if Landlock is unavailable or any rule
  cannot be installed. It never silently falls back to an unsandboxed launch.
- Canonical existing paths are policy inputs. Duplicate or nested protected
  folders are rejected, and `/` or the user’s home cannot be protected.
- Landlock complement rules are derived from directory entries outside the
  protected path trie. A sibling outside a protected folder stays usable; a
  protected file and a symlink or bind alias to the same governed hierarchy do
  not.
- The root fanotify loop defaults to allow only for unrelated processes. Once
  a block tool or descendant is attributed and its target is inside a protected
  folder, the response is deny. Failure to resolve a permission event’s path
  is logged and allowed because denying unknown paths could freeze the host;
  startup fails if marks cannot be installed.
- Tests use scratch folders and uniquely named sleeper/probe executables. They
  never watch or kill the captain’s real agent processes.
- Docker evidence is labelled Docker evidence. Rows blocked by seccomp,
  capabilities, credentials, or the absence of real hardware/VM conditions are
  explicitly unproven outside Docker.

## Packaging and acceptance

`make linux-static` links `build/ai-barrier` with `-static`; the build fails if
`file` or `ldd` reports a dynamic executable. `scripts/package-linux.sh`
creates a root-owned filesystem tree, builds a `.deb` with `dpkg-deb`, and
emits a tarball containing the static binary. `flake.nix` builds the same C
sources with Nix and runs the non-privileged test suite.

`scripts/acceptance-m7.sh` produces a FINDINGS-shaped Markdown table from real
commands. It proves Landlock denial/inheritance and outside-folder access,
AI-user structural denial and grant/revoke, `/proc` matching, and fanotify
deny-at-open when the environment grants `CAP_SYS_ADMIN`. Real Claude Code and
Codex CLI rows run only when the tools and credentials are present; otherwise
the rows are `UNPROVEN` with the exact missing prerequisite. The committed
evidence records the Ubuntu LTS release, kernel, container status, capabilities,
tool versions, and command outputs. The Ubuntu image is deleted immediately
after evidence capture.

