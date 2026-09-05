#include "aib.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void usage(FILE *f) {
    fprintf(f, "AI Barrier %s (Linux)\nusage: ai-barrier <init|status|version> [options]\n", AIB_VERSION);
}

static const char *value(int argc, char **argv, const char *name) {
    for (int i = 2; i + 1 < argc; i++) if (!strcmp(argv[i], name)) return argv[i + 1];
    return NULL;
}

static bool flag(int argc, char **argv, const char *name) {
    for (int i = 2; i < argc; i++) if (!strcmp(argv[i], name)) return true;
    return false;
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
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(stderr); return 2; }
    if (!strcmp(argv[1], "version")) { puts(AIB_VERSION); return 0; }
    if (!strcmp(argv[1], "help") || !strcmp(argv[1], "--help")) { usage(stdout); return 0; }
    if (!strcmp(argv[1], "init")) return cmd_init(argc, argv);
    if (!strcmp(argv[1], "status")) return cmd_status(argc, argv);
    usage(stderr); return 2;
}
