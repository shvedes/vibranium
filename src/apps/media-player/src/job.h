#pragma once

#include "backendtypes.h"
#include "cancel.h"

#include <QJsonObject>
#include <QString>

#include <atomic>
#include <memory>
#include <optional>
#include <variant>

class Job;
using JobPtr = std::shared_ptr<Job>;

// One computational request travelling dispatch -> lane -> reply. The
// dispatcher (event thread) owns admission and supersession; lane threads
// only execute and report. `superseded` is set by the dispatcher when a
// newer job with the same replaceKey arrives: the lane still finishes its
// current step (or aborts at the next check), but the reply that reaches
// the frontend is the superseded error, never the stale result.
struct Job {
    qint64 id = 0;
    QString cmd;
    QString replaceKey;
    QString jobKey; // export/encode identity, also used for cancel
    QJsonObject request;
    std::variant<std::monostate, MetaRequest> metaRequest;
    std::optional<MetaResult> metaResult;
    std::optional<ImageRequest> imageRequest;
    std::optional<ImageResult> imageResult;
    CancelToken cancel;
    std::atomic_bool superseded{false};

    bool cancelled() const { return cancel.cancelled() || superseded.load(); }
    bool typedMeta() const { return std::holds_alternative<MetaRequest>(metaRequest); }
    bool typedImage() const { return imageRequest.has_value(); }
};
