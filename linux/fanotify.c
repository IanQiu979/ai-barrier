#include "aib.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/fanotify.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;
static void stop_handler(int sig) { (void)sig; stopping = 1; }

static bool protected_path(const struct aib_config *cfg, const char *path) {
    for (size_t i = 0; i < cfg->folder_count; i++) if (aib_path_inside(path, cfg->folders[i].path)) return true;
    return false;
}

int aib_fanotify_loop(const struct aib_config *cfg, bool once, char *err, size_t errlen) {
    if (geteuid() != 0) { snprintf(err, errlen, "watch --system requires root and CAP_SYS_ADMIN"); return -1; }
    int fd = fanotify_init(FAN_CLASS_CONTENT | FAN_CLOEXEC, O_RDONLY | O_LARGEFILE | O_CLOEXEC);
    if (fd < 0) { snprintf(err, errlen, "fanotify_init FAN_OPEN_PERM: %s", strerror(errno)); return -1; }
    for (size_t i = 0; i < cfg->folder_count; i++) {
        if (fanotify_mark(fd, FAN_MARK_ADD | FAN_MARK_MOUNT, FAN_OPEN_PERM,
                         AT_FDCWD, cfg->folders[i].path)) {
            snprintf(err, errlen, "fanotify_mark mount for %s: %s", cfg->folders[i].path, strerror(errno));
            close(fd); return -1;
        }
    }
    struct sigaction sa = {.sa_handler = stop_handler}; sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL); sigaction(SIGTERM, &sa, NULL);
    aib_log_event("fanotify-ready", NULL, getpid(), NULL, "FAN_OPEN_PERM active");
    char buf[64 * 1024];
    bool denied_once = false;
    while (!stopping && !denied_once) {
        ssize_t got = read(fd, buf, sizeof buf);
        if (got < 0) {
            if (errno == EINTR) continue;
            snprintf(err, errlen, "read fanotify events: %s", strerror(errno)); close(fd); return -1;
        }
        struct fanotify_event_metadata *m;
        for (m = (struct fanotify_event_metadata *)buf; FAN_EVENT_OK(m, got); m = FAN_EVENT_NEXT(m, got)) {
            if (m->vers != FANOTIFY_METADATA_VERSION) {
                snprintf(err, errlen, "fanotify metadata version %u != %u", m->vers, FANOTIFY_METADATA_VERSION);
                close(fd); return -1;
            }
            if (m->fd == FAN_NOFD) continue;
            char link[64], path[PATH_MAX];
            snprintf(link, sizeof link, "/proc/self/fd/%d", m->fd);
            ssize_t n = readlink(link, path, sizeof path - 1);
            bool deny = false;
            const struct aib_tool *tool = NULL;
            struct aib_proc matched;
            if (n >= 0) {
                path[n] = 0;
                if (protected_path(cfg, path)) {
                    tool = aib_attribute_pid(m->pid, cfg, &matched);
                    deny = tool && tool->mode == AIB_BLOCK;
                    if (tool && tool->mode == AIB_ALERT)
                        aib_log_event("fanotify-alert", tool, m->pid, path, "allowed alert-mode open");
                }
            } else {
                aib_log_event("fanotify-unresolved", NULL, m->pid, NULL, "allowed event whose fd path could not be resolved");
            }
            struct fanotify_response response = {.fd = m->fd, .response = deny ? FAN_DENY : FAN_ALLOW};
            ssize_t wrote;
            do { wrote = write(fd, &response, sizeof response); } while (wrote < 0 && errno == EINTR);
            int saved = errno;
            close(m->fd);
            if (wrote != (ssize_t)sizeof response) {
                snprintf(err, errlen, "write fanotify response: %s", strerror(saved)); close(fd); return -1;
            }
            if (deny) {
                aib_log_event("fanotify-denied", tool, m->pid, path, "FAN_DENY before open");
                if (once) denied_once = true;
            }
        }
    }
    close(fd);
    return 0;
}

