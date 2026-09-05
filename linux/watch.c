#include "aib.h"

#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;

static void stop_handler(int sig) { (void)sig; stopping = 1; }

void aib_log_event(const char *kind, const struct aib_tool *tool, pid_t pid,
                   const char *path, const char *detail) {
    printf("kind=%s", kind);
    if (tool) printf(" tool=%s", tool->id);
    if (pid > 0) printf(" pid=%ld", (long)pid);
    if (path) printf(" path=%s", path);
    if (detail) printf(" detail=%s", detail);
    putchar('\n'); fflush(stdout);
}

struct lock_state {
    bool locked;
    mode_t mode;
    uid_t uid;
    gid_t gid;
};

static int restore(const struct aib_config *cfg, struct lock_state *states) {
    int rc = 0;
    for (size_t i = 0; i < cfg->folder_count; i++) if (states[i].locked) {
        if (chown(cfg->folders[i].path, states[i].uid, states[i].gid) || chmod(cfg->folders[i].path, states[i].mode)) rc = -1;
        else aib_log_event("unlocked", NULL, 0, cfg->folders[i].path, "restored owner and mode");
        states[i].locked = false;
    }
    return rc;
}

int aib_watch_poll(const struct aib_config *cfg, bool once, char *err, size_t errlen) {
    struct sigaction sa = {.sa_handler = stop_handler};
    sigemptyset(&sa.sa_mask); sigaction(SIGINT, &sa, NULL); sigaction(SIGTERM, &sa, NULL);
    struct lock_state states[AIB_MAX_FOLDERS] = {0};
    struct aib_proc *procs = calloc(AIB_MAX_PROCS, sizeof *procs);
    if (!procs) { snprintf(err, errlen, "allocate process table: %s", strerror(errno)); return -1; }
    bool had_offender = false;
    aib_log_event("watch-ready", NULL, getpid(), NULL, "/proc polling active");
    do {
        size_t n = aib_proc_scan(procs, AIB_MAX_PROCS);
        bool lock_needed = false, any_offender = false;
        const struct aib_tool *first_lock_tool = NULL;
        for (size_t i = 0; i < n; i++) {
            if (procs[i].pid == getpid()) continue;
            const struct aib_tool *tool = aib_match_tool(&procs[i], cfg);
            if (!tool || tool->mode != AIB_BLOCK) continue;
            any_offender = true;
            if (!had_offender) aib_log_event("uncontained-tool", tool, procs[i].pid, NULL, "found through /proc");
            if (tool->action == AIB_KILL) {
                if (!kill(procs[i].pid, SIGTERM)) aib_log_event("killed", tool, procs[i].pid, NULL, "sent SIGTERM");
            } else {
                lock_needed = true;
                if (!first_lock_tool) first_lock_tool = tool;
            }
        }
        for (size_t i = 0; i < cfg->folder_count; i++) {
            struct stat st;
            if (stat(cfg->folders[i].path, &st)) continue;
            if (lock_needed && !states[i].locked) {
                states[i] = (struct lock_state){true, st.st_mode & 07777, st.st_uid, st.st_gid};
                if (chmod(cfg->folders[i].path, 0)) {
                    states[i].locked = false; snprintf(err, errlen, "chmod 000 %s: %s", cfg->folders[i].path, strerror(errno));
                    restore(cfg, states); free(procs); return -1;
                }
                aib_log_event("locked", first_lock_tool, 0, cfg->folders[i].path, "mode 000 while block tool runs");
            } else if (!lock_needed && states[i].locked) {
                if (chown(cfg->folders[i].path, states[i].uid, states[i].gid) || chmod(cfg->folders[i].path, states[i].mode)) {
                    snprintf(err, errlen, "restore %s: %s", cfg->folders[i].path, strerror(errno)); free(procs); return -1;
                }
                states[i].locked = false;
                aib_log_event("unlocked", NULL, 0, cfg->folders[i].path, "restored owner and mode");
            }
        }
        had_offender = any_offender;
        if (once) break;
        unsigned wait_ms = lock_needed ? cfg->locked_poll_ms : cfg->poll_ms;
        struct timespec ts = {(time_t)(wait_ms / 1000), (long)(wait_ms % 1000) * 1000000L};
        while (!stopping && nanosleep(&ts, &ts) && errno == EINTR) {}
    } while (!stopping);
    int rc = restore(cfg, states);
    free(procs);
    if (rc) { snprintf(err, errlen, "failed to restore one or more watcher locks"); return -1; }
    return 0;
}
