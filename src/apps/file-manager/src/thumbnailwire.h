#pragma once

#include <cstdint>

namespace ThumbnailWire {
enum class Kind { Image, Video, Audio, Cover };
constexpr char workerOption[] = "--thumbnail-worker";
// Reserved response length for a worker without a usable codec.
constexpr std::uint32_t unavailable = UINT32_MAX;
constexpr int minEdge = 32;
constexpr int maxEdge = 512;

// Decoded sizes are quantized to one of these edges. A zoom step therefore
// reuses the raster decoded for a nearby step instead of creating a new exact
// cache entry per zoom level, and the worker decodes at the bucket edge so a
// smaller request is never upscaled from a bucket that is too small.
constexpr int edgeBuckets[] = {32, 48, 64, 96, 128, 192, 256, 384, 512};

inline int bucketEdge(int edge)
{
    for (const int bucket : edgeBuckets) {
        if (edge <= bucket)
            return bucket;
    }
    return maxEdge;
}
constexpr int maxMessage = 32 * 1024;
constexpr int maxImage = 2 * 1024 * 1024;
constexpr int imageAddressSpace = 640 * 1024 * 1024;
constexpr int mediaAddressSpace = 768 * 1024 * 1024;
}
