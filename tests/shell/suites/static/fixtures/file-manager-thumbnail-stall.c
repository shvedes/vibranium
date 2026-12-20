#define _GNU_SOURCE

#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static int has_backend_arg(void)
{
    const int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    char args[512] = {0};
    const ssize_t size = read(fd, args, sizeof(args) - 1);
    close(fd);
    if (size <= 0)
        return 0;
    for (ssize_t offset = 0; offset < size;) {
        const char *arg = args + offset;
        const size_t length = strlen(arg);
        if (length == 0)
            break;
        if (strcmp(arg, "--vb-backend") == 0 || strcmp(arg, "--thumbnail-worker") == 0)
            return 1;
        offset += (ssize_t)length + 1;
    }
    return 0;
}

// The fingerprint stat runs on a dispatcher lane thread (fm-thumbnail-N);
// only the bounded decoder pool's stat of the request path is gated so the
// deadline and concurrency tests observe the decode itself.
static int on_thumbnail_lane(void)
{
    char path[96] = {0};
    char comm[64] = {0};
    snprintf(path, sizeof(path), "/proc/self/task/%ld/comm", (long)gettid());
    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    const ssize_t size = read(fd, comm, sizeof(comm) - 1);
    close(fd);
    return size > 0 && strncmp(comm, "fm-thumbnail", 12) == 0;
}

static void gate(const char *path)
{
    const char *separator = strrchr(path, '/');
    if (!separator)
        return;

    const char *name = separator + 1;
    if (strncmp(name, "slow.", 5) != 0 && strncmp(name, "held-", 5) != 0)
        return;
    if (!has_backend_arg() || on_thumbnail_lane())
        return;

    char marker[PATH_MAX];
    if (snprintf(marker, sizeof(marker), "%s.started", path) >= (int)sizeof(marker))
        return;
    const int fd = open(marker, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        dprintf(fd, "%ld\n", (long)getpid());
        close(fd);
    }
    char release[PATH_MAX];
    snprintf(release, sizeof(release), "%.*s/release", (int)(separator - path), path);
    const struct timespec interval = {0, 5 * 1000 * 1000};
    for (int i = 0; i < 2000 && access(release, F_OK) != 0; ++i)
        nanosleep(&interval, NULL);
}

int stat(const char *path, struct stat *info)
{
    int (*real_stat)(const char *, struct stat *) = dlsym(RTLD_NEXT, "stat");
    const int result = real_stat(path, info);
    if (result == 0)
        gate(path);
    return result;
}

#ifdef __GLIBC__
int stat64(const char *path, struct stat64 *info)
{
    int (*real_stat)(const char *, struct stat64 *) = dlsym(RTLD_NEXT, "stat64");
    const int result = real_stat(path, info);
    if (result == 0)
        gate(path);
    return result;
}
#endif
