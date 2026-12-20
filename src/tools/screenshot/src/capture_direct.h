#pragma once

#include "common.h"
#include "wayland_client.h"

#include <QImage>

#include <optional>

namespace vb {

enum class DirectStatus {
    Success,
    Unsupported,
    Failure,
};

struct DirectOutcome {
    DirectStatus status = DirectStatus::Failure;
    QImage image;
    QString detail;
};

// Captures one output through wlr-screencopy-unstable-v1 using a wl_shm buffer.
// If region is set, the output-region request is used. The returned image has
// the output transform and Y-invert flag applied and is in output pixels.
DirectOutcome captureDirect(WaylandClient &client, OutputInfo &output,
                            const std::optional<Rect> &region, int timeoutMs);

} // namespace vb
