#include "aib.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int read_file(const char *path, char *buf, size_t len) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    size_t n = fread(buf, 1, len - 1, f);
    fclose(f);
    buf[n] = 0;
    return (int)n;
}

static const char *base(const char *p) {
    const char *s = strrchr(p, '/');
    return s ? s + 1 : p;
}

int aib_proc_read(pid_t pid, struct aib_proc *p) {
    memset(p, 0, sizeof *p); p->pid = pid;
    char path[64], buf[8192];
    snprintf(path, sizeof path, "/proc/%ld/stat", (long)pid);
    if (read_file(path, buf, sizeof buf) < 0) return -1;
    char *l = strchr(buf, '('), *r = strrchr(buf, ')');
    if (!l || !r || r[1] != ' ') return -1;
    size_t nn = (size_t)(r - l - 1); if (nn >= sizeof p->name) nn = sizeof p->name - 1;
    memcpy(p->name, l + 1, nn); p->name[nn] = 0;
    if (sscanf(r + 2, "%*c %d", &p->ppid) != 1) return -1;
    snprintf(path, sizeof path, "/proc/%ld/status", (long)pid);
    if (read_file(path, buf, sizeof buf) < 0) return -1;
    char *u = strstr(buf, "\nUid:");
    if (!u || sscanf(u + 5, "%u", &p->uid) != 1) return -1;
    snprintf(path, sizeof path, "/proc/%ld/exe", (long)pid);
    ssize_t n = readlink(path, p->exe, sizeof p->exe - 1);
    if (n < 0) return -1;
    p->exe[n] = 0;
    const char *exe_base = base(p->exe);
    if (!strcmp(exe_base, "node") || !strcmp(exe_base, "bun") || !strcmp(exe_base, "deno") || !strncmp(exe_base, "python", 6)) {
        snprintf(path, sizeof path, "/proc/%ld/cmdline", (long)pid);
        int got = read_file(path, buf, sizeof buf);
        if (got > 0) {
            int off = (int)strlen(buf) + 1;
            while (off < got) {
                char *arg = buf + off;
                size_t an = strlen(arg);
                if (arg[0] == '/') {
                    size_t copy = strnlen(arg, (size_t)(got - off));
                    if (copy >= sizeof p->script) copy = sizeof p->script - 1;
                    memcpy(p->script, arg, copy); p->script[copy] = 0;
                    break;
                }
                off += (int)an + 1;
            }
        }
    }
    return 0;
}

size_t aib_proc_scan(struct aib_proc *procs, size_t cap) {
    DIR *d = opendir("/proc");
    if (!d) return 0;
    size_t n = 0;
    struct dirent *e;
    while ((e = readdir(d)) && n < cap) {
        if (!isdigit((unsigned char)e->d_name[0])) continue;
        char *end = NULL; long pid = strtol(e->d_name, &end, 10);
        if (*end || pid <= 0 || pid > INT_MAX) continue;
        if (!aib_proc_read((pid_t)pid, &procs[n])) n++;
    }
    closedir(d);
    return n;
}

const struct aib_tool *aib_match_tool(const struct aib_proc *p, const struct aib_config *cfg) {
    const char *exe_base = base(p->exe), *script_base = p->script[0] ? base(p->script) : "";
    for (size_t i = 0; i < cfg->tool_count; i++) {
        const struct aib_tool *t = &cfg->tools[i];
        if (t->mode == AIB_OFF) continue;
        for (size_t j = 0; j < t->executable_count; j++)
            if (!strcmp(exe_base, t->executables[j]) || !strcmp(p->name, t->executables[j]) ||
                (script_base[0] && !strcmp(script_base, t->executables[j]))) return t;
        for (size_t j = 0; j < t->pattern_count; j++)
            if (strstr(p->exe, t->patterns[j]) || (p->script[0] && strstr(p->script, t->patterns[j]))) return t;
    }
    return NULL;
}

const struct aib_tool *aib_attribute_pid(pid_t pid, const struct aib_config *cfg, struct aib_proc *matched) {
    for (unsigned depth = 0; pid > 1 && depth < 128; depth++) {
        struct aib_proc p;
        if (aib_proc_read(pid, &p)) return NULL;
        const struct aib_tool *t = aib_match_tool(&p, cfg);
        if (t) { if (matched) *matched = p; return t; }
        if (p.ppid == pid) break;
        pid = p.ppid;
    }
    return NULL;
}
