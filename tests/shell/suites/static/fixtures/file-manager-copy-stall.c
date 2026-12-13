/* Deterministic stall for the File Manager's local copy lane.
 *
 * Interposes copy_file_range(2) — the call the backend's copy worker
 * makes per 1 MiB chunk (native/apps/file-manager/src/filetree.cpp) —
 * and, on the first qualifying chunk only, holds the worker after the
 * kernel copy that issued it, until the test removes the gate file.
 *
 * This replaces any dependence on copy duration: on filesystems where
 * copy_file_range reflinks or otherwise completes a sparse multi-MiB
 * file in milliseconds, the old fixture's assumption that a large copy
 * would still be running when the cancel arrived no longer held. Here
 * the operation is observably in flight (the entered marker exists and
 * the control ping reports busy) for exactly as long as the test
 * chooses, on any filesystem, with a small fixture file. Removing the
 * gate lets the chunk return; the copy loop then observes the cancel
 * flag before its next chunk, cleans up the partial target, and
 * reports the operation cancelled — the production contract under
 * test. The stall is bounded even if the test never opens the gate.
 *
 * Environment:
 *   VB_FM_COPY_GATE     gate file; while it exists the worker is held
 *   VB_FM_COPY_ENTERED  marker created when the worker is held
 */
#define _GNU_SOURCE

#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static int stalled_once;

static void wait_at_copy(void)
{
    const char *gate = getenv("VB_FM_COPY_GATE");
    const char *entered = getenv("VB_FM_COPY_ENTERED");
    if (!gate || !entered || access(gate, F_OK) != 0)
        return;

    int marker = open(entered, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
    if (marker >= 0)
        close(marker);

    const struct timespec interval = {0, 10 * 1000 * 1000};
    for (int i = 0; i < 600 && access(gate, F_OK) == 0; ++i)
        nanosleep(&interval, NULL);
}

ssize_t copy_file_range(int fd_in, off64_t *off_in, int fd_out, off64_t *off_out,
                        size_t len, unsigned int flags)
{
    ssize_t (*real_copy)(int, off64_t *, int, off64_t *, size_t, unsigned int) =
        dlsym(RTLD_NEXT, "copy_file_range");
    const ssize_t copied = real_copy(fd_in, off_in, fd_out, off_out, len, flags);
    // Capability-sized and larger chunks only; the backend copies in
    // 1 MiB chunks, and the first one is the deterministic hold point.
    if (!stalled_once && len >= 32 * 1024) {
        stalled_once = 1;
        wait_at_copy();
    }
    return copied;
}
