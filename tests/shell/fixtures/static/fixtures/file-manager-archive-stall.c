#define _GNU_SOURCE

#include <archive.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static void wait_at_codec(void)
{
    const char *gate = getenv("VB_FM_ARCHIVE_GATE");
    const char *entered = getenv("VB_FM_ARCHIVE_ENTERED");
    if (!gate || !entered || access(gate, F_OK) != 0)
        return;

    int marker = open(entered, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
    if (marker >= 0)
        close(marker);

    const struct timespec interval = {0, 10 * 1000 * 1000};
    for (int i = 0; i < 250 && access(gate, F_OK) == 0; ++i)
        nanosleep(&interval, NULL);
}

la_ssize_t archive_write_data(struct archive *archive, const void *data, size_t size)
{
    la_ssize_t (*real_write)(struct archive *, const void *, size_t) =
        dlsym(RTLD_NEXT, "archive_write_data");
    const la_ssize_t written = real_write(archive, data, size);
    // Capability probes write a single byte.
    if (size >= 32 * 1024)
        wait_at_codec();
    return written;
}

int archive_read_data_block(struct archive *archive, const void **data,
                            size_t *size, la_int64_t *offset)
{
    int (*real_read)(struct archive *, const void **, size_t *, la_int64_t *) =
        dlsym(RTLD_NEXT, "archive_read_data_block");
    const int status = real_read(archive, data, size, offset);
    if (status == ARCHIVE_OK && *offset > 0)
        wait_at_codec();
    return status;
}
