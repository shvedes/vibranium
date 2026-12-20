#pragma once

#include <QString>

#include <cstddef>
#include <cstdint>

struct wl_buffer;
struct wl_shm;

namespace vb {

struct ShmBuffer {
    wl_buffer *buffer = nullptr;
    void *data = nullptr;
    size_t size = 0;
};

// Allocates an anonymous (memfd) shared-memory wl_buffer in the requested
// wl_shm format. The caller owns the wl_buffer protocol lifecycle.
bool createShmBuffer(wl_shm *shm, int width, int height, int stride, uint32_t format,
                     ShmBuffer *out, QString *error);
void destroyShmBuffer(ShmBuffer *buffer);

} // namespace vb
