#include "aib.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum jt { JT_UNDEF, JT_OBJECT, JT_ARRAY, JT_STRING, JT_PRIMITIVE };
struct token { enum jt type; int start, end, size, parent; };

static void seterr(char *err, size_t n, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
static void seterr(char *err, size_t n, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, n, fmt, ap);
    va_end(ap);
}

static int tokenize(const char *js, struct token *t, int cap) {
    int count = 0, parent = -1;
    for (int i = 0; js[i];) {
        unsigned char c = (unsigned char)js[i];
        if (isspace(c) || c == ':' || c == ',') { i++; continue; }
        if (c == '{' || c == '[') {
            if (count == cap) return -1;
            t[count] = (struct token){c == '{' ? JT_OBJECT : JT_ARRAY, i, -1, 0, parent};
            if (parent >= 0) t[parent].size++;
            parent = count++;
            i++;
            continue;
        }
        if (c == '}' || c == ']') {
            enum jt want = c == '}' ? JT_OBJECT : JT_ARRAY;
            if (parent < 0 || t[parent].type != want) return -1;
            t[parent].end = ++i;
            parent = t[parent].parent;
            continue;
        }
        if (c == '"') {
            int start = ++i;
            while (js[i] && js[i] != '"') {
                if (js[i] == '\\') {
                    i++;
                    if (!js[i]) return -1;
                }
                i++;
            }
            if (!js[i] || count == cap) return -1;
            t[count] = (struct token){JT_STRING, start, i, 0, parent};
            if (parent >= 0) t[parent].size++;
            count++;
            i++;
            continue;
        }
        int start = i;
        while (js[i] && !isspace((unsigned char)js[i]) && !strchr(",:]}", js[i])) i++;
        if (start == i || count == cap) return -1;
        t[count] = (struct token){JT_PRIMITIVE, start, i, 0, parent};
        if (parent >= 0) t[parent].size++;
        count++;
    }
    if (parent != -1 || count == 0) return -1;
    return count;
}

static int skip(const struct token *t, int i) {
    int end = i + 1;
    while (t[end].parent >= i) end++;
    return end;
}

static bool eq(const char *js, const struct token *t, const char *s) {
    size_t n = (size_t)(t->end - t->start);
    return strlen(s) == n && memcmp(js + t->start, s, n) == 0;
}

static int object_get(const char *js, const struct token *t, int object, const char *key) {
    if (object < 0 || t[object].type != JT_OBJECT) return -1;
    int i = object + 1;
    while (t[i].parent == object) {
        int value = i + 1;
        if (t[i].type != JT_STRING || t[value].parent != object) return -1;
        if (eq(js, &t[i], key)) return value;
        i = skip(t, value);
    }
    return -1;
}

static int copy_string(const char *js, const struct token *t, char *out, size_t n) {
    if (!t || t->type != JT_STRING || n == 0) return -1;
    size_t used = 0;
    for (int i = t->start; i < t->end; i++) {
        char c = js[i];
        if (c == '\\' && i + 1 < t->end) {
            c = js[++i];
            if (c == 'n') c = '\n';
            else if (c == 'r') c = '\r';
            else if (c == 't') c = '\t';
        }
        if (used + 1 >= n) return -1;
        out[used++] = c;
    }
    out[used] = 0;
    return 0;
}

static int token_uint(const char *js, const struct token *t, unsigned *out) {
    char b[32];
    size_t n = (size_t)(t->end - t->start);
    if (t->type != JT_PRIMITIVE || n >= sizeof b) return -1;
    memcpy(b, js + t->start, n); b[n] = 0;
    char *end = NULL;
    unsigned long v = strtoul(b, &end, 10);
    if (!end || *end || v > UINT_MAX) return -1;
    *out = (unsigned)v;
    return 0;
}

static int parse_strings(const char *js, const struct token *t, int array,
                         char *base, size_t stride, size_t item_size, size_t *count) {
    if (array < 0) { *count = 0; return 0; }
    if (t[array].type != JT_ARRAY) return -1;
    size_t n = 0;
    for (int i = array + 1; t[i].parent == array; i = skip(t, i)) {
        if (n == AIB_MAX_MATCHES || copy_string(js, &t[i], base + n * stride, item_size)) return -1;
        n++;
    }
    *count = n;
    return 0;
}

static enum aib_mode parse_mode(const char *js, const struct token *t, int i) {
    if (i >= 0 && eq(js, &t[i], "alert")) return AIB_ALERT;
    if (i >= 0 && eq(js, &t[i], "off")) return AIB_OFF;
    return AIB_BLOCK;
}

static enum aib_action parse_action(const char *js, const struct token *t, int i) {
    return i >= 0 && eq(js, &t[i], "kill") ? AIB_KILL : AIB_LOCK;
}

static int canonical_folder(const char *input, char *out, size_t n, char *err, size_t errlen) {
    char expanded[PATH_MAX];
    if (input[0] == '~' && (input[1] == '/' || input[1] == 0)) {
        const char *home = getenv("HOME");
        if (!home || snprintf(expanded, sizeof expanded, "%s%s", home, input + 1) >= (int)sizeof expanded) {
            seterr(err, errlen, "cannot expand folder %s", input); return -1;
        }
    } else {
        if (snprintf(expanded, sizeof expanded, "%s", input) >= (int)sizeof expanded) {
            seterr(err, errlen, "folder path is too long"); return -1;
        }
    }
    if (expanded[0] != '/') { seterr(err, errlen, "protected folder must be absolute: %s", expanded); return -1; }
    char resolved[PATH_MAX];
    if (!realpath(expanded, resolved)) { seterr(err, errlen, "realpath %s: %s", expanded, strerror(errno)); return -1; }
    if (strlen(resolved) >= n) { seterr(err, errlen, "canonical folder path is too long"); return -1; }
    memcpy(out, resolved, strlen(resolved) + 1);
    struct stat st;
    if (stat(out, &st) || !S_ISDIR(st.st_mode)) { seterr(err, errlen, "not a directory: %s", out); return -1; }
    const char *home = getenv("HOME");
    char real_home[PATH_MAX] = "";
    if (home && !realpath(home, real_home)) real_home[0] = 0;
    if (!strcmp(out, "/") || (real_home[0] && !strcmp(out, real_home))) {
        seterr(err, errlen, "refusing to protect %s", out); return -1;
    }
    return 0;
}

static void add_tool(struct aib_config *cfg, const char *id, const char *name,
                     const char *exe, const char *pattern) {
    struct aib_tool *t = &cfg->tools[cfg->tool_count++];
    snprintf(t->id, sizeof t->id, "%s", id);
    snprintf(t->name, sizeof t->name, "%s", name);
    t->mode = AIB_BLOCK;
    t->action = AIB_LOCK;
    if (exe && *exe) {
        snprintf(t->executables[0], sizeof t->executables[0], "%s", exe);
        snprintf(t->shims[0], sizeof t->shims[0], "%s", exe);
        t->executable_count = t->shim_count = 1;
    }
    if (pattern && *pattern) {
        snprintf(t->patterns[0], sizeof t->patterns[0], "%s", pattern);
        t->pattern_count = 1;
    }
}

int aib_config_default(struct aib_config *cfg, const char *folder, char *err, size_t errlen) {
    memset(cfg, 0, sizeof *cfg);
    cfg->poll_ms = 500; cfg->locked_poll_ms = 100; cfg->action = AIB_LOCK; cfg->notify = true;
    if (canonical_folder(folder, cfg->folders[0].path, sizeof cfg->folders[0].path, err, errlen)) return -1;
    cfg->folder_count = 1;
    add_tool(cfg, "claude-code", "Claude Code", "claude", "/.local/share/claude/versions/");
    add_tool(cfg, "codex", "Codex CLI", "codex", "/@openai/codex/");
    add_tool(cfg, "opencode", "OpenCode", "opencode", "");
    add_tool(cfg, "qwen", "Qwen Code", "qwen", "/@qwen-code/qwen-code/");
    add_tool(cfg, "kimi", "Kimi Code", "kimi", "/@moonshot-ai/kimi-code/");
    add_tool(cfg, "pi", "Pi", "pi", "/pi-coding-agent/");
    add_tool(cfg, "gemini", "Gemini CLI", "gemini", "/@google/gemini-cli/");
    add_tool(cfg, "github-copilot", "GitHub Copilot CLI", "copilot", "/@github/copilot/");
    add_tool(cfg, "warp-agent", "Warp agent", "oz", "/.warp/bin/");
    return 0;
}

static int validate(struct aib_config *cfg, char *err, size_t errlen) {
    if (!cfg->folder_count) { seterr(err, errlen, "no protected folders configured"); return -1; }
    for (size_t i = 0; i < cfg->folder_count; i++) {
        char real[PATH_MAX];
        if (canonical_folder(cfg->folders[i].path, real, sizeof real, err, errlen)) return -1;
        snprintf(cfg->folders[i].path, sizeof cfg->folders[i].path, "%s", real);
        for (size_t j = 0; j < i; j++) {
            if (aib_path_inside(real, cfg->folders[j].path) || aib_path_inside(cfg->folders[j].path, real)) {
                seterr(err, errlen, "protected folders overlap: %s and %s", real, cfg->folders[j].path); return -1;
            }
        }
    }
    if (cfg->poll_ms < 25 || cfg->locked_poll_ms < 25) {
        seterr(err, errlen, "watcher intervals must be at least 25ms"); return -1;
    }
    for (size_t i = 0; i < cfg->tool_count; i++) {
        if (!cfg->tools[i].id[0]) { seterr(err, errlen, "tool id cannot be empty"); return -1; }
        for (size_t j = 0; j < i; j++) if (!strcmp(cfg->tools[i].id, cfg->tools[j].id)) {
            seterr(err, errlen, "duplicate tool id %s", cfg->tools[i].id); return -1;
        }
    }
    return 0;
}

int aib_config_load(const char *path, struct aib_config *cfg, char *err, size_t errlen) {
    FILE *f = fopen(path, "rb");
    if (!f) { seterr(err, errlen, "open %s: %s", path, strerror(errno)); return -1; }
    if (fseek(f, 0, SEEK_END)) { fclose(f); seterr(err, errlen, "seek %s failed", path); return -1; }
    long sz = ftell(f);
    if (sz < 2 || sz > 1024 * 1024 || fseek(f, 0, SEEK_SET)) { fclose(f); seterr(err, errlen, "invalid config size"); return -1; }
    char *js = calloc((size_t)sz + 1, 1);
    struct token *t = calloc(8192, sizeof *t);
    if (!js || !t || fread(js, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(js); free(t); seterr(err, errlen, "read config failed"); return -1; }
    fclose(f);
    int nt = tokenize(js, t, 8191);
    if (nt < 1 || t[0].type != JT_OBJECT) { free(js); free(t); seterr(err, errlen, "invalid JSON config"); return -1; }
    memset(cfg, 0, sizeof *cfg);
    cfg->poll_ms = 500; cfg->locked_poll_ms = 100; cfg->action = AIB_LOCK; cfg->notify = true;
    int folders = object_get(js, t, 0, "folders");
    if (folders >= 0 && t[folders].type == JT_ARRAY) {
        for (int i = folders + 1; t[i].parent == folders; i = skip(t, i)) {
            if (cfg->folder_count == AIB_MAX_FOLDERS || t[i].type != JT_OBJECT) goto bad;
            int p = object_get(js, t, i, "path");
            if (p < 0 || copy_string(js, &t[p], cfg->folders[cfg->folder_count].path, PATH_MAX)) goto bad;
            cfg->folder_count++;
        }
    } else {
        int p = object_get(js, t, 0, "protectedFolder");
        if (p < 0 || copy_string(js, &t[p], cfg->folders[0].path, PATH_MAX)) goto bad;
        cfg->folder_count = 1;
    }
    int watcher = object_get(js, t, 0, "watcher");
    if (watcher >= 0) {
        int v = object_get(js, t, watcher, "pollIntervalMs"); if (v >= 0 && token_uint(js, &t[v], &cfg->poll_ms)) goto bad;
        v = object_get(js, t, watcher, "lockedPollIntervalMs"); if (v >= 0 && token_uint(js, &t[v], &cfg->locked_poll_ms)) goto bad;
        v = object_get(js, t, watcher, "blockAction"); cfg->action = parse_action(js, t, v);
        v = object_get(js, t, watcher, "notify"); if (v >= 0) cfg->notify = eq(js, &t[v], "true");
    }
    int agent = object_get(js, t, 0, "agentUser");
    if (agent >= 0) {
        int n = object_get(js, t, agent, "name");
        if (n >= 0 && copy_string(js, &t[n], cfg->agent_user, sizeof cfg->agent_user)) goto bad;
    }
    int tools = object_get(js, t, 0, "tools");
    if (tools >= 0 && t[tools].type == JT_ARRAY) {
        for (int i = tools + 1; t[i].parent == tools; i = skip(t, i)) {
            if (cfg->tool_count == AIB_MAX_TOOLS || t[i].type != JT_OBJECT) goto bad;
            struct aib_tool *tool = &cfg->tools[cfg->tool_count];
            int v = object_get(js, t, i, "id"); if (v < 0 || copy_string(js, &t[v], tool->id, sizeof tool->id)) goto bad;
            v = object_get(js, t, i, "name");
            if (v >= 0) { if (copy_string(js, &t[v], tool->name, sizeof tool->name)) goto bad; }
            else {
                size_t idlen = strlen(tool->id);
                if (idlen >= sizeof tool->name) goto bad;
                memcpy(tool->name, tool->id, idlen + 1);
            }
            tool->mode = parse_mode(js, t, object_get(js, t, i, "mode"));
            v = object_get(js, t, i, "blockAction"); tool->action = v >= 0 ? parse_action(js, t, v) : cfg->action;
            if (parse_strings(js, t, object_get(js, t, i, "executables"), (char *)tool->executables,
                              sizeof tool->executables[0], sizeof tool->executables[0], &tool->executable_count) ||
                parse_strings(js, t, object_get(js, t, i, "pathPatterns"), (char *)tool->patterns,
                              sizeof tool->patterns[0], sizeof tool->patterns[0], &tool->pattern_count) ||
                parse_strings(js, t, object_get(js, t, i, "shims"), (char *)tool->shims,
                              sizeof tool->shims[0], sizeof tool->shims[0], &tool->shim_count)) goto bad;
            cfg->tool_count++;
        }
    }
    free(js); free(t);
    return validate(cfg, err, errlen);
bad:
    free(js); free(t); seterr(err, errlen, "invalid or oversized config field in %s", path); return -1;
}

static void json_string(FILE *f, const char *s) {
    fputc('"', f);
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') fputc('\\', f);
        if (*s == '\n') fputs("\\n", f); else fputc(*s, f);
    }
    fputc('"', f);
}

int aib_mkdirs(const char *path, mode_t mode) {
    char b[PATH_MAX];
    if (snprintf(b, sizeof b, "%s", path) >= (int)sizeof b) return -1;
    for (char *p = b + 1; *p; p++) if (*p == '/') { *p = 0; if (mkdir(b, mode) && errno != EEXIST) return -1; *p = '/'; }
    return mkdir(b, mode) && errno != EEXIST ? -1 : 0;
}

int aib_config_save(const char *path, const struct aib_config *cfg, char *err, size_t errlen) {
    char dir[PATH_MAX], tmp[PATH_MAX];
    if (snprintf(dir, sizeof dir, "%s", path) >= (int)sizeof dir) return -1;
    char *slash = strrchr(dir, '/');
    if (!slash) { seterr(err, errlen, "config path must contain a directory"); return -1; }
    *slash = 0;
    if (aib_mkdirs(dir, 0700)) { seterr(err, errlen, "mkdir %s: %s", dir, strerror(errno)); return -1; }
    if (snprintf(tmp, sizeof tmp, "%s.tmp.%ld", path, (long)getpid()) >= (int)sizeof tmp) return -1;
    FILE *f = fopen(tmp, "wx");
    if (!f) { seterr(err, errlen, "create %s: %s", tmp, strerror(errno)); return -1; }
    fputs("{\n  \"folders\": [", f);
    for (size_t i = 0; i < cfg->folder_count; i++) { if (i) fputs(",", f); fputs("{\"path\":", f); json_string(f, cfg->folders[i].path); fputs(",\"mode\":\"open-until-ai\"}", f); }
    fprintf(f, "],\n  \"watcher\": {\"pollIntervalMs\":%u,\"lockedPollIntervalMs\":%u,\"blockAction\":\"%s\",\"notify\":%s},\n",
            cfg->poll_ms, cfg->locked_poll_ms, cfg->action == AIB_KILL ? "kill" : "lock", cfg->notify ? "true" : "false");
    fputs("  \"tools\": [", f);
    for (size_t i = 0; i < cfg->tool_count; i++) {
        const struct aib_tool *t = &cfg->tools[i];
        if (i) fputc(',', f);
        fputs("{\"id\":", f); json_string(f, t->id); fputs(",\"name\":", f); json_string(f, t->name);
        fprintf(f, ",\"mode\":\"%s\",\"executables\":[", t->mode == AIB_BLOCK ? "block" : t->mode == AIB_ALERT ? "alert" : "off");
        for (size_t j = 0; j < t->executable_count; j++) { if (j) fputc(',', f); json_string(f, t->executables[j]); }
        fputs("],\"pathPatterns\":[", f); for (size_t j = 0; j < t->pattern_count; j++) { if (j) fputc(',', f); json_string(f, t->patterns[j]); }
        fputs("],\"shims\":[", f); for (size_t j = 0; j < t->shim_count; j++) { if (j) fputc(',', f); json_string(f, t->shims[j]); }
        fputs("]}", f);
    }
    fputs("]", f);
    if (cfg->agent_user[0]) { fputs(",\n  \"agentUser\":{\"name\":", f); json_string(f, cfg->agent_user); fputc('}', f); }
    fputs("\n}\n", f);
    if (fflush(f) || fsync(fileno(f)) || fclose(f) || rename(tmp, path)) {
        seterr(err, errlen, "write %s: %s", path, strerror(errno)); unlink(tmp); return -1;
    }
    chmod(path, 0600);
    return 0;
}

const char *aib_default_config_path(char *buf, size_t len) {
    const char *e = getenv("AI_BARRIER_CONFIG");
    if (e && *e) { snprintf(buf, len, "%s", e); return buf; }
    const char *home = getenv("HOME");
    snprintf(buf, len, "%s/.config/ai-barrier/config.json", home ? home : "/tmp");
    return buf;
}

bool aib_path_inside(const char *path, const char *folder) {
    size_t n = strlen(folder);
    while (n > 1 && folder[n - 1] == '/') n--;
    return !strncmp(path, folder, n) && (path[n] == 0 || path[n] == '/');
}
