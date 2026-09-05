#include "aib.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/landlock.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef LANDLOCK_ACCESS_FS_REFER
#define LANDLOCK_ACCESS_FS_REFER (1ULL << 13)
#endif
#ifndef LANDLOCK_ACCESS_FS_TRUNCATE
#define LANDLOCK_ACCESS_FS_TRUNCATE (1ULL << 14)
#endif
#ifndef LANDLOCK_ACCESS_FS_IOCTL_DEV
#define LANDLOCK_ACCESS_FS_IOCTL_DEV (1ULL << 15)
#endif

static void seterr(char *err, size_t n, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); vsnprintf(err, n, fmt, ap); va_end(ap);
}

static int ll_create(const struct landlock_ruleset_attr *attr, size_t size, uint32_t flags) {
#ifdef __NR_landlock_create_ruleset
    return (int)syscall(__NR_landlock_create_ruleset, attr, size, flags);
#else
    (void)attr; (void)size; (void)flags; errno = ENOSYS; return -1;
#endif
}

static int ll_add(int fd, const struct landlock_path_beneath_attr *attr) {
#ifdef __NR_landlock_add_rule
    return (int)syscall(__NR_landlock_add_rule, fd, LANDLOCK_RULE_PATH_BENEATH, attr, 0);
#else
    (void)fd; (void)attr; errno = ENOSYS; return -1;
#endif
}

static int ll_restrict(int fd) {
#ifdef __NR_landlock_restrict_self
    return (int)syscall(__NR_landlock_restrict_self, fd, 0);
#else
    (void)fd; errno = ENOSYS; return -1;
#endif
}

int aib_landlock_abi(void) {
    return ll_create(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
}

static uint64_t rights_for_abi(int abi) {
    uint64_t rights = LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE |
        LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_REMOVE_DIR |
        LANDLOCK_ACCESS_FS_REMOVE_FILE | LANDLOCK_ACCESS_FS_MAKE_CHAR |
        LANDLOCK_ACCESS_FS_MAKE_DIR | LANDLOCK_ACCESS_FS_MAKE_REG |
        LANDLOCK_ACCESS_FS_MAKE_SOCK | LANDLOCK_ACCESS_FS_MAKE_FIFO |
        LANDLOCK_ACCESS_FS_MAKE_BLOCK | LANDLOCK_ACCESS_FS_MAKE_SYM;
    /* READ_DIR is deliberately not handled. Granting it on an ancestor also grants
       it inside a protected descendant; file contents and mutations remain denied. */
    if (abi >= 2) rights |= LANDLOCK_ACCESS_FS_REFER;
    if (abi >= 3) rights |= LANDLOCK_ACCESS_FS_TRUNCATE;
    if (abi >= 5) rights |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
    return rights;
}

static uint64_t file_rights(uint64_t rights) {
    return rights & (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE |
                     LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_TRUNCATE |
                     LANDLOCK_ACCESS_FS_IOCTL_DEV);
}

static int add_allow(int ruleset, const char *path, bool directory, uint64_t rights,
                     char *err, size_t errlen) {
    int fd = open(path, O_PATH | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { seterr(err, errlen, "open policy path %s: %s", path, strerror(errno)); return -1; }
    struct landlock_path_beneath_attr rule = {
        .allowed_access = directory ? rights : file_rights(rights),
        .parent_fd = fd,
    };
    int rc = ll_add(ruleset, &rule);
    int saved = errno;
    close(fd);
    if (rc) { seterr(err, errlen, "landlock_add_rule %s: %s", path, strerror(saved)); return -1; }
    return 0;
}

static bool protected_below(const struct aib_config *cfg, const char *path, bool *exact) {
    *exact = false;
    for (size_t i = 0; i < cfg->folder_count; i++) {
        if (!strcmp(cfg->folders[i].path, path)) { *exact = true; return true; }
        if (aib_path_inside(cfg->folders[i].path, path)) return true;
    }
    return false;
}

static int allow_complement(int ruleset, const struct aib_config *cfg, const char *dir,
                            uint64_t rights, char *err, size_t errlen) {
    DIR *d = opendir(dir);
    if (!d) { seterr(err, errlen, "enumerate policy directory %s: %s", dir, strerror(errno)); return -1; }
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char child[PATH_MAX];
        if (!strcmp(dir, "/")) {
            if (snprintf(child, sizeof child, "/%s", e->d_name) >= (int)sizeof child) continue;
        } else if (snprintf(child, sizeof child, "%s/%s", dir, e->d_name) >= (int)sizeof child) continue;
        struct stat st;
        if (lstat(child, &st)) {
            if (errno == ENOENT) continue;
            seterr(err, errlen, "lstat policy path %s: %s", child, strerror(errno)); closedir(d); return -1;
        }
        if (S_ISLNK(st.st_mode)) continue; /* Never let an outside symlink grant its protected target. */
        bool exact = false;
        if (protected_below(cfg, child, &exact)) {
            if (!exact) {
                if (!S_ISDIR(st.st_mode)) { seterr(err, errlen, "protected path traverses non-directory %s", child); closedir(d); return -1; }
                if (allow_complement(ruleset, cfg, child, rights, err, errlen)) { closedir(d); return -1; }
            }
            continue;
        }
        if (add_allow(ruleset, child, S_ISDIR(st.st_mode), rights, err, errlen)) { closedir(d); return -1; }
    }
    closedir(d);
    return 0;
}

int aib_landlock_apply(const struct aib_config *cfg, char *err, size_t errlen) {
    int abi = aib_landlock_abi();
    if (abi < 1) {
        seterr(err, errlen, errno == ENOSYS ? "kernel has no Landlock support (requires Linux 5.13+)" :
               "Landlock ABI query failed: %s", strerror(errno));
        return -1;
    }
    uint64_t rights = rights_for_abi(abi);
    struct landlock_ruleset_attr attr = {.handled_access_fs = rights};
    int ruleset = ll_create(&attr, sizeof attr, 0);
    if (ruleset < 0) { seterr(err, errlen, "landlock_create_ruleset ABI %d: %s", abi, strerror(errno)); return -1; }
    if (allow_complement(ruleset, cfg, "/", rights, err, errlen)) { close(ruleset); return -1; }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) {
        seterr(err, errlen, "PR_SET_NO_NEW_PRIVS: %s", strerror(errno)); close(ruleset); return -1;
    }
    if (ll_restrict(ruleset)) { seterr(err, errlen, "landlock_restrict_self: %s", strerror(errno)); close(ruleset); return -1; }
    close(ruleset);
    return 0;
}
