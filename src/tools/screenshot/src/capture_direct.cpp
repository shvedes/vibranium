#include "capture_direct.h"

#include "shm_buffer.h"
#include "wlr-screencopy-unstable-v1-client-protocol.h"

#include <QImage>
#include <QString>
#include <QTransform>

#include <wayland-client.h>

#include <algorithm>
#include <climits>
#include <cstring>
#include <limits>

namespace vb {

namespace {

struct FrameState {
    WaylandClient *client = nullptr;
    zwlr_screencopy_frame_v1 *frame = nullptr;
    uint32_t frameVersion = 0;

    bool gotShm = false;
    uint32_t format = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t stride = 0;

    bool requestedCopy = false;
    bool ready = false;
    bool done = false;
    bool yInvert = false;
    QString localError;

    ShmBuffer shm;
    bool released = false;
    wl_buffer_listener bufferListener{};
};

void destroyFrame(FrameState *state)
{
    if (state->frame) {
        zwlr_screencopy_frame_v1_destroy(state->frame);
        state->frame = nullptr;
    }
}

void failFrame(FrameState *state, const QString &detail)
{
    if (state->localError.isEmpty())
        state->localError = detail;
    state->done = true;
    destroyFrame(state);
}

void bufferReleased(void *data, wl_buffer *)
{
    static_cast<FrameState *>(data)->released = true;
}

void sendCopy(FrameState *state)
{
    if (!state || state->done || state->requestedCopy || !state->frame)
        return;
    if (!state->gotShm) {
        failFrame(state, QStringLiteral("wl_shm buffer event was not sent by the compositor"));
        return;
    }
    if (state->width == 0 || state->height == 0
        || state->width > static_cast<uint32_t>(INT_MAX)
        || state->height > static_cast<uint32_t>(INT_MAX)) {
        failFrame(state, QStringLiteral("invalid screencopy buffer dimensions"));
        return;
    }
    const quint64 rowBytes = static_cast<quint64>(state->width) * 4ULL;
    if (rowBytes > static_cast<quint64>(INT_MAX) || state->stride < rowBytes) {
        failFrame(state, QStringLiteral("screencopy stride %1 is too small for width %2")
                             .arg(state->stride)
                             .arg(state->width));
        return;
    }
    if (state->format != WL_SHM_FORMAT_ARGB8888 && state->format != WL_SHM_FORMAT_XRGB8888) {
        failFrame(state, QStringLiteral("unsupported wl_shm screencopy format %1").arg(state->format));
        return;
    }
    QString error;
    if (!createShmBuffer(state->client->shm(), static_cast<int>(state->width),
                         static_cast<int>(state->height), static_cast<int>(state->stride),
                         state->format, &state->shm, &error)) {
        failFrame(state, QStringLiteral("cannot allocate wl_shm capture buffer: %1").arg(error));
        return;
    }
    state->bufferListener.release = bufferReleased;
    wl_buffer_add_listener(state->shm.buffer, &state->bufferListener, state);
    state->requestedCopy = true;
    zwlr_screencopy_frame_v1_copy(state->frame, state->shm.buffer);
}

void frameBuffer(void *data, zwlr_screencopy_frame_v1 *, uint32_t format, uint32_t width,
                 uint32_t height, uint32_t stride)
{
    auto *state = static_cast<FrameState *>(data);
    state->gotShm = true;
    state->format = format;
    state->width = width;
    state->height = height;
    state->stride = stride;
    // Version 1 and 2 frames have no buffer_done event and must copy now.
    if (state->frameVersion < 3)
        sendCopy(state);
}

void frameFlags(void *data, zwlr_screencopy_frame_v1 *, uint32_t flags)
{
    static_cast<FrameState *>(data)->yInvert = (flags & ZWLR_SCREENCOPY_FRAME_V1_FLAGS_Y_INVERT) != 0;
}

void frameReady(void *data, zwlr_screencopy_frame_v1 *, uint32_t, uint32_t, uint32_t)
{
    auto *state = static_cast<FrameState *>(data);
    state->ready = true;
    state->done = true;
    destroyFrame(state);
}

void frameFailed(void *data, zwlr_screencopy_frame_v1 *)
{
    auto *state = static_cast<FrameState *>(data);
    if (state->localError.isEmpty())
        state->localError = QStringLiteral("compositor reported a failed screencopy frame");
    state->done = true;
    destroyFrame(state);
}

void frameDamage(void *, zwlr_screencopy_frame_v1 *, uint32_t, uint32_t, uint32_t, uint32_t) {}

void frameLinuxDmabuf(void *, zwlr_screencopy_frame_v1 *, uint32_t, uint32_t, uint32_t)
{
    // This client intentionally negotiates the wl_shm path only.
}

void frameBufferDone(void *data, zwlr_screencopy_frame_v1 *)
{
    auto *state = static_cast<FrameState *>(data);
    if (!state->done && !state->requestedCopy)
        sendCopy(state);
}

} // namespace

DirectOutcome captureDirect(WaylandClient &client, OutputInfo &output,
                            const std::optional<Rect> &region, int timeoutMs)
{
    DirectOutcome outcome;
    if (!client.shm()) {
        outcome.status = DirectStatus::Unsupported;
        outcome.detail = QStringLiteral("wl_shm is not advertised by the compositor");
        return outcome;
    }
    if (!client.screencopyManager()) {
        outcome.status = DirectStatus::Unsupported;
        outcome.detail = QStringLiteral("zwlr_screencopy_manager_v1 is not advertised by the compositor");
        return outcome;
    }
    if (output.removed || !output.proxy) {
        outcome.status = DirectStatus::Failure;
        outcome.detail = QStringLiteral("the selected output is no longer available");
        return outcome;
    }

    FrameState state;
    state.client = &client;
    const int outputTransform = output.transform;
    const int outputScale = std::max(1, output.scale);

    // wlr-screencopy leaves out-of-bounds regions undefined, and wlroots can
    // still return a full-size buffer for them. Reject such regions before the
    // request using the output geometry advertised through wl_output.
    if (region.has_value() && output.modeWidth > 0 && output.modeHeight > 0) {
        int logicalWidth = output.modeWidth / outputScale;
        int logicalHeight = output.modeHeight / outputScale;
        if (outputTransform == 1 || outputTransform == 3 || outputTransform == 5
            || outputTransform == 7) {
            std::swap(logicalWidth, logicalHeight);
        }
        const qint64 right = static_cast<qint64>(region->x) + region->w;
        const qint64 bottom = static_cast<qint64>(region->y) + region->h;
        if (region->x < 0 || region->y < 0 || right > logicalWidth || bottom > logicalHeight) {
            outcome.status = DirectStatus::Failure;
            const QString outputLabel = output.name.isEmpty() ? QStringLiteral("selected output")
                                                              : output.name;
            outcome.detail = QStringLiteral("region %1x%2+%3+%4 is outside output '%5' (%6x%7)")
                                 .arg(region->w)
                                 .arg(region->h)
                                 .arg(region->x)
                                 .arg(region->y)
                                 .arg(outputLabel)
                                 .arg(logicalWidth)
                                 .arg(logicalHeight);
            return outcome;
        }
    }

    zwlr_screencopy_manager_v1 *manager = client.screencopyManager();
    if (region.has_value()) {
        state.frame = zwlr_screencopy_manager_v1_capture_output_region(
            manager, 0, output.proxy, region->x, region->y, region->w, region->h);
    } else {
        state.frame = zwlr_screencopy_manager_v1_capture_output(manager, 0, output.proxy);
    }
    if (!state.frame) {
        outcome.status = DirectStatus::Failure;
        outcome.detail = QStringLiteral("failed to create a screencopy frame object");
        return outcome;
    }
    state.frameVersion = wl_proxy_get_version(reinterpret_cast<wl_proxy *>(state.frame));

    zwlr_screencopy_frame_v1_listener listener{};
    listener.buffer = frameBuffer;
    listener.flags = frameFlags;
    listener.ready = frameReady;
    listener.failed = frameFailed;
    listener.damage = frameDamage;
    listener.linux_dmabuf = frameLinuxDmabuf;
    listener.buffer_done = frameBufferDone;
    zwlr_screencopy_frame_v1_add_listener(state.frame, &listener, &state);

    const qint64 deadline = monotonicMs() + timeoutMs;
    QString pumpError;
    PumpResult pump = pumpWayland(client.display(),
                                  [&] { return state.done || output.removed; },
                                  deadline, &pumpError);

    if (!state.done) {
        destroyFrame(&state);
        destroyShmBuffer(&state.shm);
        outcome.status = DirectStatus::Failure;
        if (output.removed) {
            outcome.detail = QStringLiteral("output was lost during capture");
        } else if (pump == PumpResult::Timeout) {
            outcome.detail = QStringLiteral("screencopy timed out after %1 s").arg(timeoutMs / 1000.0, 0, 'f', 1);
        } else {
            outcome.detail = QStringLiteral("Wayland error during screencopy: %1").arg(pumpError);
        }
        return outcome;
    }

    if (!state.localError.isEmpty() || !state.ready) {
        const QString detail = state.localError.isEmpty()
            ? QStringLiteral("screencopy finished without a ready event")
            : state.localError;
        destroyFrame(&state);
        destroyShmBuffer(&state.shm);
        outcome.status = DirectStatus::Failure;
        outcome.detail = detail;
        return outcome;
    }
    if (!state.shm.data) {
        destroyShmBuffer(&state.shm);
        outcome.status = DirectStatus::Failure;
        outcome.detail = QStringLiteral("screencopy ready event arrived without a wl_shm buffer");
        return outcome;
    }

    const QImage::Format imageFormat = state.format == WL_SHM_FORMAT_ARGB8888
        ? QImage::Format_ARGB32
        : QImage::Format_RGB32;
    QImage image(static_cast<int>(state.width), static_cast<int>(state.height), imageFormat);
    if (image.isNull()) {
        destroyShmBuffer(&state.shm);
        outcome.status = DirectStatus::Failure;
        outcome.detail = QStringLiteral("cannot allocate %1x%2 image for screencopy frame")
                             .arg(state.width)
                             .arg(state.height);
        return outcome;
    }
    const auto *source = static_cast<const uchar *>(state.shm.data);
    const int rowBytes = static_cast<int>(state.width) * 4;
    for (int y = 0; y < image.height(); ++y) {
        std::memcpy(image.scanLine(y), source + static_cast<size_t>(y) * state.stride,
                    static_cast<size_t>(rowBytes));
    }

    if (state.yInvert) {
        QTransform flipVertical;
        flipVertical.scale(1.0, -1.0);
        image = image.transformed(flipVertical, Qt::FastTransformation);
    }
    image = applyOutputTransform(image, outputTransform);

    // Wlroots writes the raw output-buffer orientation. Validate that a region
    // was not silently clipped by the compositor before delivering it.
    if (region.has_value()) {
        const qint64 wantW = static_cast<qint64>(region->w) * outputScale;
        const qint64 wantH = static_cast<qint64>(region->h) * outputScale;
        if (image.width() != wantW || image.height() != wantH) {
            destroyShmBuffer(&state.shm);
            outcome.status = DirectStatus::Failure;
            outcome.detail = QStringLiteral("region %1x%2+%3+%4 returned %5x%6 pixels; wanted %7x%8 (region outside output or clipped)")
                                 .arg(region->w).arg(region->h).arg(region->x).arg(region->y)
                                 .arg(image.width()).arg(image.height()).arg(wantW).arg(wantH);
            return outcome;
        }
    }

    // Copy is complete after ready. Give a pending wl_buffer.release a short
    // chance to arrive before tearing the buffer down.
    if (!state.released && state.shm.buffer) {
        QString ignored;
        pumpWayland(client.display(), [&] { return state.released; }, monotonicMs() + 250, &ignored);
    }
    destroyShmBuffer(&state.shm);

    outcome.status = DirectStatus::Success;
    outcome.image = std::move(image);
    return outcome;
}

} // namespace vb
