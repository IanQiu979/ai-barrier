#include "aib.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

static void usage(FILE *f) {
    fprintf(f, "AI Barrier %s (Linux)\nusage: ai-barrier <init|status|run|watch|user|grant|revoke|version> [options]\n", AIB_VERSION);
}

static const char *value(int argc, char **argv, const char *name) {
    for (int i = 2; i + 1 < argc; i++) if (!strcmp(argv[i], name)) return argv[i + 1];
    return NULL;
}

static bool flag(int argc, char **argv, const char *name) {
    for (int i = 2; i < argc; i++) if (!strcmp(argv[i], name)) return true;
    return false;
}

static int passthrough(int argc, char **argv) {
    for (int i = 2; i < argc; i++) if (!strcmp(argv[i], "--")) return i + 1;
    return argc;
}

static int load(int argc, char **argv, struct aib_config *cfg, char *path, size_t n) {
    const char *p = value(argc, argv, "--config");
    if (p) snprintf(path, n, "%s", p); else aib_default_config_path(path, n);
    char err[512];
    if (aib_config_load(path, cfg, err, sizeof err)) { fprintf(stderr, "ai-barrier: %s\n", err); return -1; }
    return 0;
}

static int cmd_init(int argc, char **argv) {
    const char *folder = value(argc, argv, "--folder"), *cp = value(argc, argv, "--config");
    char path[PATH_MAX], err[512];
    if (!folder) { fprintf(stderr, "ai-barrier: init requires --folder <path>\n"); return 2; }
    if (cp) snprintf(path, sizeof path, "%s", cp); else aib_default_config_path(path, sizeof path);
    if (!flag(argc, argv, "--force") && access(path, F_OK) == 0) { fprintf(stderr, "ai-barrier: config exists at %s\n", path); return 1; }
    struct aib_config cfg;
    if (aib_config_default(&cfg, folder, err, sizeof err) || aib_config_save(path, &cfg, err, sizeof err)) {
        fprintf(stderr, "ai-barrier: %s\n", err); return 1;
    }
    printf("wrote %s\nprotecting %s\n", path, cfg.folders[0].path);
    return 0;
}

static int cmd_status(int argc, char **argv) {
    struct aib_config cfg; char path[PATH_MAX];
    if (load(argc, argv, &cfg, path, sizeof path)) return 1;
    printf("AI Barrier %s Linux\nconfig=%s\n", AIB_VERSION, path);
    for (size_t i = 0; i < cfg.folder_count; i++) printf("folder=%s\n", cfg.folders[i].path);
    struct aib_proc *procs = calloc(AIB_MAX_PROCS, sizeof *procs);
    if (!procs) return 1;
    size_t n = aib_proc_scan(procs, AIB_MAX_PROCS);
    for (size_t i = 0; i < n; i++) {
        const struct aib_tool *t = aib_match_tool(&procs[i], &cfg);
        if (t) printf("tool=%s pid=%ld uid=%u exe=%s\n", t->id, (long)procs[i].pid, procs[i].uid, procs[i].exe);
    }
    free(procs);
    int abi = aib_landlock_abi();
    printf("landlock=%s", abi > 0 ? "available" : "unavailable");
    if (abi > 0) printf(" abi=%d", abi);
    putchar('\n');
    printf("fanotify=%s\n", geteuid() == 0 ? "root-command-available" : "requires-root");
    return 0;
}

static int resolve_command(const char *name, char *out, size_t n) {
    char resolved[PATH_MAX];
    if (strchr(name, '/')) {
        if (access(name, X_OK)) return -1;
        if (!realpath(name, resolved) || strlen(resolved) >= n) return -1;
        memcpy(out, resolved, strlen(resolved) + 1);
        return 0;
    }
    const char *path = getenv("PATH"); if (!path) path = "/usr/local/bin:/usr/bin:/bin";
    char *copy = strdup(path), *save = NULL;
    if (!copy) return -1;
    for (char *d = strtok_r(copy, ":", &save); d; d = strtok_r(NULL, ":", &save)) {
        char p[PATH_MAX];
        if (snprintf(p, sizeof p, "%s/%s", d, name) >= (int)sizeof p) continue;
        if (!access(p, X_OK) && realpath(p, resolved) && strlen(resolved) < n) {
            memcpy(out, resolved, strlen(resolved) + 1); free(copy); return 0;
        }
    }
    free(copy); return -1;
}

static int cmd_run(int argc, char **argv) {
    struct aib_config cfg; char path[PATH_MAX], err[512];
    if (load(argc, argv, &cfg, path, sizeof path)) return 1;
    int pi = passthrough(argc, argv);
    if (pi == argc) { fprintf(stderr, "ai-barrier: run requires -- <command> [args]\n"); return 2; }
    char real[PATH_MAX];
    if (resolve_command(argv[pi], real, sizeof real)) { fprintf(stderr, "ai-barrier: command not found: %s\n", argv[pi]); return 1; }
    const char *tool_id = value(argc, argv, "--tool");
    const struct aib_tool *tool = NULL;
    if (tool_id) for (size_t i = 0; i < cfg.tool_count; i++) if (!strcmp(tool_id, cfg.tools[i].id)) tool = &cfg.tools[i];
    if (tool_id && !tool) { fprintf(stderr, "ai-barrier: unknown tool %s\n", tool_id); return 1; }
    enum aib_mode mode = tool ? tool->mode : AIB_BLOCK;
    if (mode == AIB_BLOCK && cfg.agent_user[0]) {
        /* Landlock is deliberately not applied on this path: landlock_restrict_self
         * requires PR_SET_NO_NEW_PRIVS, which disables the setuid bit sudo needs
         * below. This launch relies instead on the separate-account isolation
         * (protected folders sealed mode 700 plus explicit POSIX ACL grants). */
        char **args = calloc((size_t)(argc - pi + 8), sizeof *args);
        if (!args) return 1;
        int j = 0;
        args[j++] = "sudo"; args[j++] = "-n"; args[j++] = "-H"; args[j++] = "-u";
        args[j++] = cfg.agent_user; args[j++] = "--"; args[j++] = real;
        for (int i = pi + 1; i < argc; i++) args[j++] = argv[i];
        execvp("sudo", args);
        fprintf(stderr, "ai-barrier: exec sudo: %s\n", strerror(errno)); return 1;
    }
    if (mode == AIB_BLOCK && aib_landlock_apply(&cfg, err, sizeof err)) {
        fprintf(stderr, "ai-barrier: Landlock refused launch: %s\n", err); return 1;
    }
    setenv("AI_BARRIER", mode == AIB_BLOCK ? "landlock" : "0", 1);
    argv[pi] = real;
    execve(real, &argv[pi], environ);
    fprintf(stderr, "ai-barrier: exec %s: %s\n", real, strerror(errno)); return 1;
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(stderr); return 2; }
    if (!strcmp(argv[1], "version")) { puts(AIB_VERSION); return 0; }
    if (!strcmp(argv[1], "help") || !strcmp(argv[1], "--help")) { usage(stdout); return 0; }
    if (!strcmp(argv[1], "init")) return cmd_init(argc, argv);
    if (!strcmp(argv[1], "status")) return cmd_status(argc, argv);
    if (!strcmp(argv[1], "run")) return cmd_run(argc, argv);
    if (!strcmp(argv[1], "watch")) {
        struct aib_config cfg; char path[PATH_MAX], err[512];
        if (load(argc, argv, &cfg, path, sizeof path)) return 1;
        int rc = flag(argc, argv, "--system")
            ? aib_fanotify_loop(&cfg, flag(argc, argv, "--once"), err, sizeof err)
            : aib_watch_poll(&cfg, flag(argc, argv, "--once"), err, sizeof err);
        if (rc) fprintf(stderr, "ai-barrier: %s\n", err);
        return rc ? 1 : 0;
    }
    if (!strcmp(argv[1], "user")) return aib_user_command(argc, argv, value(argc, argv, "--config"));
    if (!strcmp(argv[1], "grant") || !strcmp(argv[1], "revoke"))
        return aib_grant_command(argc, argv, value(argc, argv, "--config"), !strcmp(argv[1], "revoke"));
    usage(stderr); return 2;
}
