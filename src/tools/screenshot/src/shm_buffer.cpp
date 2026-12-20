#include "shm_buffer.h"

#include <QByteArray>

#include <cerrno>
#include <cstring>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

namespace vb {

namespace {

int makeAnonymousFile(size_t size, QString *error)
{
    int fd = ::memfd_create("vibranium-shm", MFD_CLOEXEC);
    if (fd < 0) {
        // Older libc headers may not expose memfd_create; the syscall is the
        // same Linux primitive and needs no filesystem path.
        fd = static_cast<int>(::syscall(319 /* SYS_memfd_create on x86_64*/, "vibranium-shm", MFD_CLOEXEC));
    }
    if (fd < 0) {
        if (error)
            *error = QStringLiteral("memfd_create failed: %1").arg(QString::fromLocal8Bit(std::strerror(errno)));
        return -1;
    }
    if (::ftruncate(fd, static_cast<off_t>(size)) != 0) {
        if (error)
            *error = QStringLiteral("ftruncate failed: %1").arg(QString::fromLocal8Bit(std::strerror(errno)));
        ::close(fd);
        return -1;
    }
    return fd;
}

} // namespace

bool createShmBuffer(wl_shm *shm, int width, int height, int stride, uint32_t format,
                     ShmBuffer *out, QString *error)
{
    if (!shm || !out || width <= 0 || height <= 0 || stride < width * 4) {
        if (error)
            *error = QStringLiteral("invalid shared-memory buffer geometry");
        return false;
    }
    const size_t size = static_cast<size_t>(stride) * static_cast<size_t>(height);
    const int fd = makeAnonymousFile(size, error);
    if (fd < 0)
        return false;
    void *data = ::mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED) {
        if (error)
            *error = QStringLiteral("mmap failed: %1").arg(QString::fromLocal8Bit(std::strerror(errno)));
        ::close(fd);
        return false;
    }
    wl_shm_pool *pool = wl_shm_create_pool(shm, fd, static_cast<int32_t>(size));
    if (!pool) {
        if (error)
            *error = QStringLiteral("wl_shm_create_pool failed");
        ::munmap(data, size);
        ::close(fd);
        return false;
    }
    wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, stride, format);
    wl_shm_pool_destroy(pool);
    ::close(fd);
    if (!buffer) {
        if (error)
            *error = QStringLiteral("wl_shm_pool_create_buffer failed");
        ::munmap(data, size);
        return false;
    }
    *out = ShmBuffer{buffer, data, size};
    return true;
}

void destroyShmBuffer(ShmBuffer *buffer)
{
    if (!buffer)
        return;
    if (buffer->buffer)
        wl_buffer_destroy(buffer->buffer);
    if (buffer->data)
        ::munmap(buffer->data, buffer->size);
    *buffer = ShmBuffer{};
}

} // namespace vb
