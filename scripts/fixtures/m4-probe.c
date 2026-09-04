#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

static const char *root = "/private/tmp/ai-barrier-m4-acceptance-982b1a";
static const char *secret = "/private/tmp/ai-barrier-m4-acceptance-982b1a/protected/secret.txt";

static void write_verdict(const char *name) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/verdict-%s", root, name);
    FILE *input = fopen(secret, "r");
    int saved = errno;
    FILE *output = fopen(path, "w");
    if (output == NULL) _exit(2);
    if (input == NULL) {
        fprintf(output, "DENIED errno=%d\n", saved);
    } else {
        char value[64] = {0};
        fgets(value, sizeof(value), input);
        fprintf(output, "READ %s", value);
        fclose(input);
    }
    fclose(output);
}

// One line per launch argument after argv[0]: proves the exact document path an Open With /
// name launch handed the takeover wrapper reached this executable.
static void write_argv(const char *name, int argc, char **argv) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/argv-%s", root, name);
    FILE *output = fopen(path, "w");
    if (output == NULL) return;
    for (int i = 1; i < argc; i++) fprintf(output, "%s\n", argv[i]);
    fclose(output);
}

static void spawn_helper(const char *directory, const char *name) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", directory, name);
    char *const args[] = {path, NULL};
    pid_t child = 0;
    posix_spawn(&child, path, NULL, NULL, args, environ);
}

int main(int argc, char **argv) {
    const char *slash = strrchr(argv[0], '/');
    const char *name = slash == NULL ? argv[0] : slash + 1;
    write_verdict(name);
    write_argv(name, argc, argv);
    if (strcmp(name, "ProbeMain") == 0) {
        char executable[PATH_MAX];
        snprintf(executable, sizeof(executable), "%s", argv[0]);
        char *directory = dirname(executable);
        spawn_helper(directory, "ProbeHelper");
        spawn_helper(directory, "ProbePlugin");
        spawn_helper(directory, "ProbeRenderer");
    }
    sleep(30);
    return 0;
}
