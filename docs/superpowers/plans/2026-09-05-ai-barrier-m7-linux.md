# AI Barrier M7 Linux Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship Linux enforcement for developer machines and CI with Landlock, an AI user, fanotify, `/proc`, and static/deb/Nix packages.

**Architecture:** Keep the macOS Swift product unchanged and add a focused C11 Linux product. Share the on-disk JSON schema and command vocabulary while making Linux kernel mechanisms explicit and fail-closed at their entry points.

**Tech Stack:** C11, Linux UAPI (`landlock`, `fanotify`, `/proc`), POSIX ACL tools, GNU make, dpkg, Nix.

**Spec:** `docs/superpowers/specs/2026-09-05-ai-barrier-m7-linux-design.md`

## Global Constraints

- Linux kernel floor is 5.13; block-mode `run` must refuse when Landlock is unavailable.
- Fanotify permission enforcement is root-only and must answer every permission event.
- Acceptance evidence must distinguish Docker from bare-metal/VM proof and never overclaim.
- Keep free disk space above 15 GB and delete the borrowed Ubuntu image after evidence capture.
- Do not touch `/Applications/Cursor.app`, do not publish the private repository, and do not implement M8.
- Tests use scratch configs that name only the process launched by that test.

---

### Task 1: Linux config and `/proc` process model

**Files:**
- Create: `linux/include/aib.h`
- Create: `linux/config.c`
- Create: `linux/proc.c`
- Create: `linux/main.c`
- Create: `linux/tests/test_config_proc.sh`
- Create: `Makefile`

**Interfaces:**
- Produces: `aib_config_load`, `aib_config_save`, `aib_config_default`, `aib_proc_read`, `aib_match_tool`, and the `init`, `status`, and `version` commands.

- [ ] Write a shell test that initializes a scratch config, validates its normalized observable output, launches a uniquely named executable, and proves `status` identifies it through `/proc`.
- [ ] Run `make test-config-proc` and verify it fails because the Linux binary does not exist.
- [ ] Implement a bounded JSON tokenizer/parser, validation, atomic persistence, `/proc` stat/status/exe/cmdline readers, direct/interpreter matching, and command dispatch.
- [ ] Run `make test-config-proc` and verify the test passes.
- [ ] Commit the independently usable config/process slice.

### Task 2: Landlock `run`

**Files:**
- Create: `linux/landlock.c`
- Create: `linux/tests/test_landlock.sh`
- Modify: `linux/include/aib.h`
- Modify: `linux/main.c`
- Modify: `Makefile`

**Interfaces:**
- Consumes: canonical protected folders from `aib_config_load`.
- Produces: `aib_landlock_abi`, `aib_landlock_apply`, and block/alert/off behavior for `run`.

- [ ] Write an integration test whose control reads a protected probe, whose block run fails to read it in both the direct process and a child, and whose sibling read and write succeed.
- [ ] Run `make test-landlock` and verify the protected read still succeeds or the command is missing.
- [ ] Implement ABI negotiation, supported-right masking, protected-path trie complement rules, `PR_SET_NO_NEW_PRIVS`, `landlock_restrict_self`, and `execve`.
- [ ] Run `make test-landlock`, then mutate the policy to omit one protected branch and confirm the test fails before restoring it.
- [ ] Commit Landlock enforcement and its executable proof.

### Task 3: Root fanotify deny and `/proc` watcher

**Files:**
- Create: `linux/fanotify.c`
- Create: `linux/watch.c`
- Create: `linux/tests/test_watcher.sh`
- Create: `linux/tests/test_fanotify.sh`
- Modify: `linux/include/aib.h`
- Modify: `linux/main.c`
- Modify: `Makefile`

**Interfaces:**
- Consumes: process/ancestor attribution and configured folders/tools.
- Produces: `aib_watch_poll`, `aib_fanotify_loop`, `watch --once`, and `watch --system`.

- [ ] Write a scratch-only watcher test proving an outside tool is detected and a folder lock is restored after exit.
- [ ] Write a capability-aware fanotify test proving an attributed child gets `EACCES` before open and an unrelated process reads the same file; return an explicit skip when the kernel/container refuses permission events.
- [ ] Run both tests and verify their expected pre-implementation failures.
- [ ] Implement `/proc` polling, recorded mode/owner restoration, mount marks, fd-path filtering, ancestor attribution, permission responses, and structured event lines.
- [ ] Run both tests and verify pass or the fanotify test’s explicit environment skip.
- [ ] Commit watcher and fanotify enforcement.

### Task 4: Linux AI-user deny by construction

**Files:**
- Create: `linux/user.c`
- Create: `linux/tests/test_user.sh`
- Modify: `linux/include/aib.h`
- Modify: `linux/main.c`
- Modify: `Makefile`

**Interfaces:**
- Produces: `user create|status|remove`, `grant`, `revoke`, and agent-user dispatch from `run`.

- [ ] Write a root-only scratch test using a unique harness account. Prove direct read/write denial with no watcher, grant/default-ACL collaboration, captain access to agent-created files, revoke, and complete account/sudoers cleanup.
- [ ] Run `make test-user` and verify it fails because the commands are absent.
- [ ] Implement account markers, locked-password user creation, root-owned sudoers validation, folder sealing, ACL grant/revoke, and `sudo -n -H -u` run dispatch.
- [ ] Run the test and verify pass or an explicit skip when root/setfacl/sudo prerequisites are absent.
- [ ] Commit the AI-user port.

### Task 5: Static, Debian, Nix, and system service packaging

**Files:**
- Create: `scripts/package-linux.sh`
- Create: `packaging/linux/ai-barrier.service`
- Create: `packaging/linux/postinst`
- Create: `packaging/linux/prerm`
- Create: `flake.nix`
- Create: `linux/tests/test_packaging.sh`
- Modify: `Makefile`

**Interfaces:**
- Produces: `build/ai-barrier`, `dist/ai-barrier-linux-<arch>.tar.gz`, `dist/ai-barrier_<version>_<deb-arch>.deb`, and `nix build` output.

- [ ] Write a packaging test that executes the built binary, rejects dynamic linkage, inspects the `.deb` ownership/modes/control metadata, and installs into a scratch dpkg root without starting systemd.
- [ ] Run `make test-packaging` and verify it fails before packaging exists.
- [ ] Add static linker gates, deterministic archive/deb construction, systemd unit lifecycle scripts, and a Nix derivation/check phase.
- [ ] Run the packaging test and `nix flake check` when Nix is available.
- [ ] Commit packaging.

### Task 6: Ubuntu LTS evidence and documentation

**Files:**
- Create: `scripts/acceptance-m7.sh`
- Create: `docs/evidence/m7-linux-ubuntu.md`
- Modify: `docs/FINDINGS.md`
- Modify: `README.md`
- Modify: `AGENTS.md`

**Interfaces:**
- Consumes: all shipped Linux commands/packages.
- Produces: reproducible evidence table with environment-qualified verdicts.

- [ ] Write the acceptance script so every row is generated from an exit status and captured output, with `PASS`, `FAIL`, or `UNPROVEN` and a Docker/bare-metal column.
- [ ] Run the host test suite, then run the script in Ubuntu LTS if Docker is available without opening its UI; capture kernel, capability, Claude Code, and Codex CLI facts.
- [ ] Immediately remove the Ubuntu test container/image and verify host free space remains above 15 GB.
- [ ] Document exact verified behavior and explicit unproven rows in README, FINDINGS, and the evidence artifact.
- [ ] Run all tests and package gates, run `fm-ensure-agents-md.sh .`, inspect the diff, and commit the finished milestone.

