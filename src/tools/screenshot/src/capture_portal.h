#pragma once

#include "common.h"

#include <QImage>
#include <QString>

namespace vb {

enum class PortalTarget {
    Screen,
    WindowPick,
    ActiveWindow,
};

struct PortalRequest {
    bool interactive = false;
    PortalTarget target = PortalTarget::Screen;
};

struct PortalOutcome {
    enum class Status {
        Success,
        Cancelled,
        Unsupported,
        Failure,
    };

    Status status = Status::Failure;
    QImage image;
    QString detail;
};

// Calls org.freedesktop.portal.Screenshot.Screenshot, waits for the
// org.freedesktop.portal.Request.Response signal, and loads the returned PNG.
PortalOutcome capturePortal(const PortalRequest &request, int timeoutMs);

} // namespace vb
