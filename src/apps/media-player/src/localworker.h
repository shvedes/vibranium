#pragma once

#include <QByteArray>

#include <functional>

// Result shape mirrors the old SupervisedChild call contract.
struct LocalWorkerResult {
    enum class Status { Ok, Unavailable, Failed, Cancelled };
    Status status = Status::Failed;
    QByteArray payload;
};

// Runs a job handler on the app's bounded worker pool (7 threads, matching
// the 2 preview + 1 export + 4 imagery worker children it replaces). The
// lane thread waits for the result while polling cancellation and the
// deadline. On cancel or deadline expiry the call returns promptly and the
// result is abandoned: the pool thread may linger until the handler returns,
// and a queued task that has not started yet is skipped. A codec crash now
// takes down the app process (single-process tradeoff).
class LocalWorkerRunner {
public:
    static LocalWorkerResult call(qint64 requestBytes, qint64 maxRequestBytes,
                                  const std::function<QByteArray()> &handler,
                                  qint64 maxReplyBytes, int deadlineMs,
                                  const std::function<bool()> &cancelled);
    static int activeWorkerCount();
};
