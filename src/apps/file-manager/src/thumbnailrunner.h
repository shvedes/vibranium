#pragma once

#include <QByteArray>

#include <functional>

// Result shape matches the old SupervisedChild call contract for the
// thumbnail decoder. Unavailability is checked before dispatch, so only the
// three call outcomes remain.
struct ThumbnailWorkerResult {
    enum class Status { Ok, Failed, Cancelled };
    Status status = Status::Failed;
    QByteArray payload;
};

// Runs a thumbnail decode on the bounded in-process decoder pool. The pool
// has one thread per dispatcher thumbnail lane (CPU and memory budgeted).
// The lane thread waits while polling cancellation and the deadline; on
// cancel or deadline expiry the call returns promptly and the result is
// abandoned: the pool thread may linger until the decoder returns, and a
// queued task that has not started is skipped. A codec crash now takes down
// the app process (single-process tradeoff).
class ThumbnailRunner {
public:
    static ThumbnailWorkerResult call(qint64 requestBytes, qint64 maxRequestBytes,
                                      const std::function<QByteArray()> &handler,
                                      qint64 maxReplyBytes, int deadlineMs,
                                      const std::function<bool()> &cancelled);
    static int activeWorkerCount();
};
