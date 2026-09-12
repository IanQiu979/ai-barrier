#ifndef AI_BARRIER_LINUX_H
#define AI_BARRIER_LINUX_H

#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifndef AIB_VERSION
#error "AIB_VERSION is supplied by the Makefile from scripts/barrier-version.sh; build with make"
#endif
#define AIB_MAX_FOLDERS 32
#define AIB_MAX_TOOLS 64
#define AIB_MAX_MATCHES 16
#define AIB_MAX_PROCS 32768

enum aib_mode { AIB_BLOCK, AIB_ALERT, AIB_OFF };
enum aib_action { AIB_LOCK, AIB_KILL };

struct aib_folder {
    char path[PATH_MAX];
};

struct aib_tool {
    char id[64];
    char name[128];
    enum aib_mode mode;
    enum aib_action action;
    char executables[AIB_MAX_MATCHES][NAME_MAX + 1];
    size_t executable_count;
    char patterns[AIB_MAX_MATCHES][PATH_MAX];
    size_t pattern_count;
    char shims[AIB_MAX_MATCHES][NAME_MAX + 1];
    size_t shim_count;
};

struct aib_config {
    struct aib_folder folders[AIB_MAX_FOLDERS];
    size_t folder_count;
    struct aib_tool tools[AIB_MAX_TOOLS];
    size_t tool_count;
    unsigned poll_ms;
    unsigned locked_poll_ms;
    enum aib_action action;
    bool notify;
    char agent_user[64];
};

struct aib_proc {
    pid_t pid;
    pid_t ppid;
    uid_t uid;
    char name[256];
    char exe[PATH_MAX];
    char script[PATH_MAX];
};

int aib_config_default(struct aib_config *cfg, const char *folder, char *err, size_t errlen);
int aib_config_load(const char *path, struct aib_config *cfg, char *err, size_t errlen);
int aib_config_save(const char *path, const struct aib_config *cfg, char *err, size_t errlen);
const char *aib_default_config_path(char *buf, size_t len);

int aib_proc_read(pid_t pid, struct aib_proc *proc);
size_t aib_proc_scan(struct aib_proc *procs, size_t cap);
const struct aib_tool *aib_match_tool(const struct aib_proc *proc, const struct aib_config *cfg);
const struct aib_tool *aib_attribute_pid(pid_t pid, const struct aib_config *cfg, struct aib_proc *matched);

int aib_landlock_abi(void);
int aib_landlock_apply(const struct aib_config *cfg, char *err, size_t errlen);
int aib_watch_poll(const struct aib_config *cfg, bool once, char *err, size_t errlen);
int aib_fanotify_loop(const struct aib_config *cfg, bool once, char *err, size_t errlen);

int aib_user_command(int argc, char **argv, const char *config_path);
int aib_grant_command(int argc, char **argv, const char *config_path, bool revoke);

bool aib_path_inside(const char *path, const char *folder);
int aib_mkdirs(const char *path, mode_t mode);
void aib_log_event(const char *kind, const struct aib_tool *tool, pid_t pid,
                   const char *path, const char *detail);

#endif
