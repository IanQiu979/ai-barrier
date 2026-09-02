#include "csandbox.h"
#include <libproc.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <sys/proc_info.h>

enum { SANDBOX_FILTER_NONE = 0, SANDBOX_FILTER_PATH = 1 };
#define SANDBOX_CHECK_NO_REPORT 0x40000000
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

int csb_is_sandboxed(int pid) {
    return sandbox_check(pid, NULL, SANDBOX_FILTER_NONE) != 0;
}

int csb_may_read(int pid, const char *path) {
    int denied = sandbox_check(pid, "file-read-data", SANDBOX_FILTER_PATH | SANDBOX_CHECK_NO_REPORT, path);
    return denied == 0;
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
