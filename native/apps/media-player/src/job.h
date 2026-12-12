#pragma once

#include "cancel.h"

#include <QJsonObject>
#include <QString>

#include <atomic>
#include <memory>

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
    CancelToken cancel;
    std::atomic_bool superseded{false};

    bool cancelled() const { return cancel.cancelled() || superseded.load(); }
};
