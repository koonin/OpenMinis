// Only syscall/route stubs surround the actual fakefs hook branches. No DB.
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include <assert.h>
#include <errno.h>
#include <limits.h>
#define MAX_PATH PATH_MAX
#define ISH_SIGNPOST_SCOPE_BEGIN(...)
#define ISH_SIGNPOST_SCOPE_END(...)
struct fakefs_db { int unused; };
struct mount { struct fakefs_db fakefs; };
struct fd { struct mount *mount; int real_fd; };
struct statbuf {
    uint64_t dev, inode, nlink, blksize, mode, uid, gid, rdev, size, blocks;
    int64_t mtime, mtime_nsec, atime, atime_nsec, ctime, ctime_nsec;
};
static const char *host_path;
static bool hooked = true;
static int errno_map(void) { return -errno; }
static uint64_t dev_fake_from_real(dev_t dev) { return dev; }
static bool bind_mount_translate_path_ex(const char *p, char *out, size_t n, bool *via) {
    *via = hooked;
    snprintf(out, n, "%s", host_path);
    return hooked;
}
static int realfs_getpath(struct fd *fd, char *out) {
    strcpy(out, "/var/minis/offloads/probe"); return 0;
}
static int host_fstat(struct fd *fd, struct statbuf *out) {
    struct stat st;
    if (fstat(fd->real_fd, &st) != 0) return -errno;
    memset(out, 0, sizeof(*out));
    out->mode = st.st_mode; out->size = st.st_size;
    return 0;
}
static struct { int (*fstat)(struct fd *, struct statbuf *); } realfs = { host_fstat };
/* ACTUAL_HOOK_BRANCHES */
int main(int argc, char **argv) {
    assert(argc == 2);
    host_path = argv[1];
    struct mount mount = {0};
    int real_fd = open(host_path, O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(real_fd >= 0);
    struct fd fd = { .mount = &mount, .real_fd = real_fd };
    const mode_t modes[] = {0600, 0644, 0755};
    for (int i = 0; i < 3; i++) {
        assert(fchmod(real_fd, modes[i]) == 0);
        struct statbuf by_path, by_fd;
        assert(fakefs_stat(&mount, "/var/minis/offloads/probe", &by_path) == 0);
        assert(fakefs_fstat(&fd, &by_fd) == 0);
        assert((by_path.mode & 0777) == modes[i]);
        assert((by_fd.mode & 0777) == modes[i]);
    }
    hooked = false;
    struct statbuf out;
    assert(fakefs_stat(&mount, "/tmp/global", &out) == -999);
    assert(fakefs_fstat(&fd, &out) == -999);
    close(real_fd); unlink(host_path);
    return 0;
}
