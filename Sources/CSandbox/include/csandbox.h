#ifndef CSANDBOX_H
#define CSANDBOX_H

/// 1 if the process runs inside a Seatbelt sandbox (ours, App Sandbox, or its own), else 0.
int csb_is_sandboxed(int pid);

/// Ask the kernel whether `pid` may perform `file-read-data` on `path`.
/// Returns 1 = allowed, 0 = denied. Reflects Seatbelt profiles and TCC, not POSIX mode bits.
int csb_may_read(int pid, const char *path);

/// Fill `buf` with up to `cap` pids of all processes. Returns the count written.
int csb_list_pids(int *buf, int cap);

/// Executable path / short name of a process. Return length, 0 if unavailable.
int csb_pid_path(int pid, char *buf, int cap);
int csb_pid_name(int pid, char *buf, int cap);

/// Owner uid and parent pid; -1 if unavailable.
int csb_pid_uid(int pid);
int csb_pid_ppid(int pid);

/// Newline-separated vnode paths currently open by `pid` (regular files and directories),
/// prefixed by its current working directory on the first line. Returns bytes written.
int csb_pid_open_paths(int pid, char *buf, int cap);

/// 1 if `tid` (a 64-bit kernel thread id, the number `fs_usage -w` appends to a process name)
/// belongs to `pid`, else 0. Same user only unless root.
int csb_pid_has_thread(int pid, unsigned long long tid);

/// Owner uid/gid of a path (-1 on error).
int csb_path_owner(const char *path, int *uid, int *gid);

/// Newline-separated argv of `pid` (at most `max_args` entries, same user only). Returns bytes
/// written, 0 if unavailable. This is how interpreter processes (`node …/bin/qwen`) get attributed.
int csb_pid_args(int pid, char *buf, int cap, int max_args);

#endif
