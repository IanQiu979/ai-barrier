#include "csandbox.h"
#include <libproc.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <sys/proc_info.h>
#include <sys/sysctl.h>
#include <sys/stat.h>

enum { SANDBOX_FILTER_NONE = 0, SANDBOX_FILTER_PATH = 1 };
#define SANDBOX_CHECK_NO_REPORT 0x40000000
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

int csb_is_sandboxed(int pid) {
    return sandbox_check(pid, NULL, SANDBOX_FILTER_NONE) != 0;
}

int csb_may_read(int pid, const char *path) {
    // 0 = allowed, 1 = denied, -1 = error (e.g. the pid is exiting). An error is reported as
    // "allowed": for a dying process it changes nothing, and for a live one the watcher then
    // fails closed (locks) instead of silently trusting a verdict it never got.
    int r = sandbox_check(pid, "file-read-data", SANDBOX_FILTER_PATH | SANDBOX_CHECK_NO_REPORT, path);
    return r <= 0;
}

int csb_list_pids(int *buf, int cap) {
    int n = proc_listallpids(buf, cap * (int)sizeof(int));
    return n < 0 ? 0 : n;
}

int csb_pid_path(int pid, char *buf, int cap) {
    char tmp[PROC_PIDPATHINFO_MAXSIZE];
    int n = proc_pidpath(pid, tmp, sizeof tmp);
    if (n <= 0) { buf[0] = 0; return 0; }
    snprintf(buf, cap, "%s", tmp);
    return (int)strlen(buf);
}

int csb_pid_name(int pid, char *buf, int cap) {
    char tmp[2 * MAXCOMLEN + 1];
    int n = proc_name(pid, tmp, sizeof tmp);
    if (n <= 0) { buf[0] = 0; return 0; }
    snprintf(buf, cap, "%s", tmp);
    return (int)strlen(buf);
}

static int bsdinfo(int pid, struct proc_bsdinfo *info) {
    int n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof *info);
    return n == (int)sizeof *info;
}

int csb_pid_uid(int pid) {
    struct proc_bsdinfo info;
    return bsdinfo(pid, &info) ? (int)info.pbi_uid : -1;
}

int csb_pid_ppid(int pid) {
    struct proc_bsdinfo info;
    return bsdinfo(pid, &info) ? (int)info.pbi_ppid : -1;
}

int csb_pid_open_paths(int pid, char *buf, int cap) {
    int used = 0;
    buf[0] = 0;
    struct proc_vnodepathinfo vp;
    if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vp, sizeof vp) == (int)sizeof vp) {
        used += snprintf(buf + used, cap - used, "%s\n", vp.pvi_cdir.vip_path);
    } else {
        used += snprintf(buf + used, cap - used, "\n");
    }
    int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (size <= 0) return used;
    struct proc_fdinfo *fds = malloc(size);
    if (!fds) return used;
    size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);
    int count = size / (int)sizeof(struct proc_fdinfo);
    for (int i = 0; i < count && used < cap - 1; i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
        struct vnode_fdinfowithpath vi;
        int n = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, &vi, sizeof vi);
        if (n != (int)sizeof vi) continue;
        used += snprintf(buf + used, cap - used, "%s\n", vi.pvip.vip_path);
    }
    free(fds);
    return used;
}

int csb_pid_has_thread(int pid, unsigned long long tid) {
    // kdebug (and so fs_usage's "Name.tid") uses the 64-bit unique thread id, the one
    // pthread_threadid_np() reports. PROC_PIDTHREADID64INFO looks a thread up by exactly that id
    // and fails when it does not belong to `pid` (PROC_PIDLISTTHREADS returns port handles, not ids).
    struct proc_threadinfo ti;
    return proc_pidinfo(pid, PROC_PIDTHREADID64INFO, tid, &ti, sizeof ti) == (int)sizeof ti;
}

int csb_path_owner(const char *path, int *uid, int *gid) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    *uid = (int)st.st_uid; *gid = (int)st.st_gid;
    return 0;
}

int csb_pid_args(int pid, char *buf, int cap, int max_args) {
    // KERN_PROCARGS2 layout: int argc; exec_path\0; \0 padding; argv[0]\0 argv[1]\0 ...; envp...
    // Works for same-user processes without privileges. The whole block can be up to KERN_ARGMAX
    // bytes, so it is read into one static buffer (the scanner is single-threaded).
    static char *block = NULL;
    static size_t argmax = 0;
    buf[0] = 0;
    if (!block) {
        int mib[2] = { CTL_KERN, KERN_ARGMAX };
        int am = 0; size_t len = sizeof am;
        if (sysctl(mib, 2, &am, &len, NULL, 0) != 0 || am <= 0) return 0;
        argmax = (size_t)am;
        block = malloc(argmax);
        if (!block) { argmax = 0; return 0; }
    }
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t size = argmax;
    if (sysctl(mib, 3, block, &size, NULL, 0) != 0 || size < sizeof(int)) return 0;
    int argc; memcpy(&argc, block, sizeof argc);
    const char *p = block + sizeof(int), *end = block + size;
    p += strnlen(p, (size_t)(end - p));            // exec path
    while (p < end && *p == 0) p++;               // padding
    int used = 0, n = 0;
    while (p < end && n < argc && n < max_args && used < cap - 1) {
        size_t l = strnlen(p, (size_t)(end - p));
        used += snprintf(buf + used, cap - used, "%s\n", p);
        p += l + 1; n++;
    }
    return used;
}
