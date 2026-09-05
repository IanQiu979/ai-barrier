#include "aib.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static const char *opt(int argc, char **argv, const char *name) {
    for (int i = 2; i + 1 < argc; i++) if (!strcmp(argv[i], name)) return argv[i + 1];
    return NULL;
}

static int runv(char *const argv[]) {
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (!pid) { execvp(argv[0], argv); _exit(127); }
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static bool valid_name(const char *s) {
    if (!s || !*s || strlen(s) >= 64 || !(islower((unsigned char)*s) || *s == '_')) return false;
    for (; *s; s++) if (!(islower((unsigned char)*s) || isdigit((unsigned char)*s) || *s == '_' || *s == '-')) return false;
    return true;
}

static bool passwd_entry(const char *wanted_name, uid_t wanted_uid, bool by_uid, char *name, size_t name_len) {
    FILE *f = fopen("/etc/passwd", "r");
    if (!f) return false;
    char line[4096]; bool found = false;
    while (fgets(line, sizeof line, f)) {
        char *save = NULL;
        char *entry_name = strtok_r(line, ":", &save);
        (void)strtok_r(NULL, ":", &save);
        char *uid_text = strtok_r(NULL, ":", &save);
        if (!entry_name || !uid_text) continue;
        char *end = NULL; unsigned long parsed = strtoul(uid_text, &end, 10);
        if (!end || *end || parsed > UINT_MAX) continue;
        if ((by_uid && (uid_t)parsed == wanted_uid) || (!by_uid && !strcmp(entry_name, wanted_name))) {
            if (name && name_len) snprintf(name, name_len, "%s", entry_name);
            found = true; break;
        }
    }
    fclose(f); return found;
}

static bool user_exists(const char *name) { return passwd_entry(name, 0, false, NULL, 0); }

static const char *config_path(const char *given, char *buf, size_t n) {
    if (given) { snprintf(buf, n, "%s", given); return buf; }
    return aib_default_config_path(buf, n);
}

static const char *captain_name(int argc, char **argv) {
    const char *c = opt(argc, argv, "--captain");
    if (c) return c;
    c = getenv("SUDO_USER");
    if (c && *c && strcmp(c, "root")) return c;
    static char local_name[64];
    return passwd_entry(NULL, getuid(), true, local_name, sizeof local_name) ? local_name : NULL;
}

static int resolve(const char *name, char *out, size_t n) {
    if (strchr(name, '/')) {
        char real[PATH_MAX]; if (!realpath(name, real) || access(real, X_OK) || strlen(real) >= n) return -1;
        memcpy(out, real, strlen(real) + 1); return 0;
    }
    const char *path = getenv("PATH"); if (!path) path = "/usr/local/bin:/usr/bin:/bin";
    char *copy = strdup(path), *save = NULL;
    if (!copy) return -1;
    for (char *dir = strtok_r(copy, ":", &save); dir; dir = strtok_r(NULL, ":", &save)) {
        char candidate[PATH_MAX], real[PATH_MAX];
        if (snprintf(candidate, sizeof candidate, "%s/%s", dir, name) >= (int)sizeof candidate) continue;
        if (!access(candidate, X_OK) && realpath(candidate, real) && strlen(real) < n) {
            memcpy(out, real, strlen(real) + 1); free(copy); return 0;
        }
    }
    free(copy); return -1;
}

static int write_sudoers(const struct aib_config *cfg, const char *captain, const char *user, char *err, size_t errlen) {
    char path[PATH_MAX], temp[PATH_MAX];
    snprintf(path, sizeof path, "/etc/sudoers.d/ai-barrier-%s", user);
    snprintf(temp, sizeof temp, "/etc/sudoers.d/.ai-barrier-%s.%ld", user, (long)getpid());
    FILE *f = fopen(temp, "wx");
    if (!f) { snprintf(err, errlen, "create sudoers temp: %s", strerror(errno)); return -1; }
    fprintf(f, "# Managed by AI Barrier Linux; user marker: /var/lib/ai-barrier/users/%s\n", user);
    fprintf(f, "Cmnd_Alias AI_BARRIER_%ld = ", (long)getpid());
    bool any = false;
    for (size_t i = 0; i < cfg->tool_count; i++) if (cfg->tools[i].mode != AIB_OFF) {
        for (size_t j = 0; j < cfg->tools[i].executable_count; j++) {
            char real[PATH_MAX];
            if (resolve(cfg->tools[i].executables[j], real, sizeof real)) continue;
            fprintf(f, "%s%s", any ? ", " : "", real); any = true;
        }
    }
    if (!any) { fclose(f); unlink(temp); snprintf(err, errlen, "no configured AI tool executable is installed"); return -1; }
    fprintf(f, "\n%s ALL=(%s) NOPASSWD:SETENV: AI_BARRIER_%ld\n", captain, user, (long)getpid());
    if (fflush(f) || fsync(fileno(f)) || fclose(f) || chmod(temp, 0440)) {
        snprintf(err, errlen, "write sudoers temp: %s", strerror(errno)); unlink(temp); return -1;
    }
    char *check[] = {"visudo", "-cf", temp, NULL};
    if (runv(check)) { unlink(temp); snprintf(err, errlen, "visudo rejected generated rule"); return -1; }
    if (rename(temp, path)) { snprintf(err, errlen, "install generated sudoers rule: %s", strerror(errno)); unlink(temp); return -1; }
    return 0;
}

static int create_user(int argc, char **argv, const char *cp) {
    if (geteuid()) { fprintf(stderr, "ai-barrier: user create requires root\n"); return 1; }
    const char *name = opt(argc, argv, "--name"); if (!name) name = "ai";
    const char *captain = captain_name(argc, argv);
    if (!valid_name(name) || !captain || !user_exists(captain)) { fprintf(stderr, "ai-barrier: invalid user or captain\n"); return 1; }
    if (user_exists(name)) { fprintf(stderr, "ai-barrier: account %s already exists\n", name); return 1; }
    char path[PATH_MAX], err[512]; struct aib_config cfg;
    if (aib_config_load(config_path(cp, path, sizeof path), &cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); return 1; }
    char *add[] = {"useradd", "--create-home", "--user-group", "--shell", "/bin/bash", "--comment", "AI Barrier agent", (char *)name, NULL};
    if (runv(add)) { fprintf(stderr, "ai-barrier: useradd %s failed\n", name); return 1; }
    char *lock[] = {"passwd", "--lock", (char *)name, NULL};
    if (runv(lock)) { fprintf(stderr, "ai-barrier: passwd --lock %s failed\n", name); goto rollback; }
    if (write_sudoers(&cfg, captain, name, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); goto rollback; }
    for (size_t i = 0; i < cfg.folder_count; i++) {
        struct stat st;
        if (stat(cfg.folders[i].path, &st) || chmod(cfg.folders[i].path, st.st_mode & 0700)) {
            fprintf(stderr, "ai-barrier: seal %s: %s\n", cfg.folders[i].path, strerror(errno)); goto rollback_sudo;
        }
    }
    if (aib_mkdirs("/var/lib/ai-barrier/users", 0700)) { fprintf(stderr, "ai-barrier: create marker directory: %s\n", strerror(errno)); goto rollback_sudo; }
    char marker[PATH_MAX]; snprintf(marker, sizeof marker, "/var/lib/ai-barrier/users/%s", name);
    int mfd = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (mfd < 0) { fprintf(stderr, "ai-barrier: create user marker: %s\n", strerror(errno)); goto rollback_sudo; }
    bool marker_ok = dprintf(mfd, "name=%s\ncaptain=%s\n", name, captain) >= 0;
    if (close(mfd)) marker_ok = false;
    if (!marker_ok) {
        unlink(marker);
        fprintf(stderr, "ai-barrier: write user marker: %s\n", strerror(errno));
        goto rollback_sudo;
    }
    snprintf(cfg.agent_user, sizeof cfg.agent_user, "%s", name);
    if (aib_config_save(path, &cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); unlink(marker); goto rollback_sudo; }
    printf("created Linux AI user %s; protected folders are mode 700; sudoers is limited to installed configured tools\n", name);
    return 0;
rollback_sudo: {
    char sudoers[PATH_MAX]; snprintf(sudoers, sizeof sudoers, "/etc/sudoers.d/ai-barrier-%s", name); unlink(sudoers);
}
rollback: {
    char *del[] = {"userdel", "--remove", (char *)name, NULL}; (void)runv(del); return 1;
}
}

static int remove_user(int argc, char **argv, const char *cp) {
    if (geteuid()) { fprintf(stderr, "ai-barrier: user remove requires root\n"); return 1; }
    const char *name = opt(argc, argv, "--name"); if (!name) name = "ai";
    char marker[PATH_MAX]; snprintf(marker, sizeof marker, "/var/lib/ai-barrier/users/%s", name);
    if (access(marker, F_OK)) { fprintf(stderr, "ai-barrier: refusing to remove unmarked account %s\n", name); return 1; }
    char sudoers[PATH_MAX]; snprintf(sudoers, sizeof sudoers, "/etc/sudoers.d/ai-barrier-%s", name); unlink(sudoers);
    if (user_exists(name)) { char *del[] = {"userdel", "--remove", (char *)name, NULL}; if (runv(del)) return 1; }
    unlink(marker);
    char path[PATH_MAX], err[512]; struct aib_config cfg;
    if (aib_config_load(config_path(cp, path, sizeof path), &cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); return 1; }
    cfg.agent_user[0] = 0;
    if (aib_config_save(path, &cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); return 1; }
    printf("removed Linux AI user %s, its marker, and sudoers rule\n", name); return 0;
}

int aib_user_command(int argc, char **argv, const char *cp) {
    if (argc < 3) { fprintf(stderr, "ai-barrier: user requires create|status|remove\n"); return 2; }
    if (!strcmp(argv[2], "create")) return create_user(argc, argv, cp);
    if (!strcmp(argv[2], "remove")) return remove_user(argc, argv, cp);
    if (!strcmp(argv[2], "status")) {
        const char *name = opt(argc, argv, "--name"); if (!name) name = "ai";
        char marker[PATH_MAX]; snprintf(marker, sizeof marker, "/var/lib/ai-barrier/users/%s", name);
        printf("user=%s exists=%s marked=%s\n", name, user_exists(name) ? "yes" : "no", access(marker, F_OK) ? "no" : "yes");
        return 0;
    }
    fprintf(stderr, "ai-barrier: user requires create|status|remove\n"); return 2;
}

static char acl_user[64], acl_captain[64];
static bool acl_revoke;
static int acl_failed;

static int acl_visit(const char *path, const struct stat *st, int type, struct FTW *ftw) {
    (void)st; (void)ftw;
    bool dir = type == FTW_D || type == FTW_DP;
    char access[256], defaults[256];
    if (acl_revoke) {
        snprintf(access, sizeof access, "u:%s,u:%s", acl_user, acl_captain);
        char *rm[] = {"setfacl", "-x", access, (char *)path, NULL}; if (runv(rm)) acl_failed = 1;
        if (dir) { snprintf(defaults, sizeof defaults, "d:u:%s,d:u:%s", acl_user, acl_captain); char *rd[] = {"setfacl", "-x", defaults, (char *)path, NULL}; if (runv(rd)) acl_failed = 1; }
    } else {
        snprintf(access, sizeof access, "u:%s:rwx,u:%s:rwx", acl_user, acl_captain);
        char *add[] = {"setfacl", "-m", access, (char *)path, NULL}; if (runv(add)) acl_failed = 1;
        if (dir) { snprintf(defaults, sizeof defaults, "d:u:%s:rwx,d:u:%s:rwx", acl_user, acl_captain); char *ad[] = {"setfacl", "-m", defaults, (char *)path, NULL}; if (runv(ad)) acl_failed = 1; }
    }
    return 0;
}

int aib_grant_command(int argc, char **argv, const char *cp, bool revoke) {
    char config[PATH_MAX], err[512]; struct aib_config cfg;
    if (aib_config_load(config_path(cp, config, sizeof config), &cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); return 1; }
    if (!cfg.agent_user[0] || !user_exists(cfg.agent_user)) { fprintf(stderr, "ai-barrier: create the configured AI user first\n"); return 1; }
    const char *captain = captain_name(argc, argv); if (!captain) return 1;
    int first = 2;
    while (first < argc && !strcmp(argv[first], "--config")) first += 2;
    while (first < argc && !strcmp(argv[first], "--captain")) first += 2;
    if (first >= argc) { fprintf(stderr, "ai-barrier: %s requires a directory\n", revoke ? "revoke" : "grant"); return 2; }
    snprintf(acl_user, sizeof acl_user, "%s", cfg.agent_user); snprintf(acl_captain, sizeof acl_captain, "%s", captain);
    acl_revoke = revoke; acl_failed = 0;
    for (int i = first; i < argc; i++) {
        char real[PATH_MAX]; if (!realpath(argv[i], real)) { fprintf(stderr, "ai-barrier: realpath %s: %s\n", argv[i], strerror(errno)); return 1; }
        if (!strcmp(real, "/")) { fprintf(stderr, "ai-barrier: refusing %s on /\n", revoke ? "revoke" : "grant"); return 1; }
        for (size_t j = 0; j < cfg.folder_count; j++) if (aib_path_inside(real, cfg.folders[j].path) || aib_path_inside(cfg.folders[j].path, real)) {
            fprintf(stderr, "ai-barrier: refusing ACL change overlapping protected folder %s\n", cfg.folders[j].path); return 1;
        }
        if (nftw(real, acl_visit, 32, FTW_PHYS | FTW_DEPTH)) { fprintf(stderr, "ai-barrier: walk %s: %s\n", real, strerror(errno)); return 1; }
        if (acl_failed) { fprintf(stderr, "ai-barrier: setfacl failed under %s\n", real); return 1; }
        printf("%s %s for %s\n", revoke ? "revoked" : "granted", real, cfg.agent_user);
    }
    return 0;
}
