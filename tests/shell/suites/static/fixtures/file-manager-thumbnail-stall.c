#define _GNU_SOURCE

#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static int is_thumbnail_worker(void)
{
    const int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    char args[256] = {0};
    const ssize_t size = read(fd, args, sizeof(args) - 1);
    close(fd);
    const size_t first = strlen(args) + 1;
    return size > 0 && first < (size_t)size && strcmp(args + first, "--thumbnail-worker") == 0;
}

static void gate(const char *path)
{
    const char *separator = strrchr(path, '/');
    if (!separator)
        return;

    const char *name = separator + 1;
    const int exits = strncmp(name, "retry.", 6) == 0;
    if (!exits && strncmp(name, "slow.", 5) != 0 && strncmp(name, "held-", 5) != 0)
        return;
    if (!is_thumbnail_worker())
        return;

    char marker[PATH_MAX];
    if (snprintf(marker, sizeof(marker), "%s.started", path) >= (int)sizeof(marker))
        return;
    const int fd = open(marker, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        dprintf(fd, "%ld\n", (long)getpid());
        close(fd);
        if (exits)
            _exit(1);
    }
    if (!exits) {
        char release[PATH_MAX];
        snprintf(release, sizeof(release), "%.*s/release", (int)(separator - path), path);
        const struct timespec interval = {0, 5 * 1000 * 1000};
        for (int i = 0; i < 2000 && access(release, F_OK) != 0; ++i)
            nanosleep(&interval, NULL);
    }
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
