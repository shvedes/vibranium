#include "thumbnailrunner.h"
#include "thumbnailwire.h"

#include <QDeadlineTimer>
#include <QMutex>
#include <QMutexLocker>
#include <QRunnable>
#include <QThread>
#include <QThreadPool>
#include <QWaitCondition>

#include <algorithm>
#include <atomic>
#include <memory>
#include <mutex>
#include <unistd.h>

namespace {

struct TaskState {
    QMutex mutex;
    QWaitCondition done;
    bool finished = false;
    std::atomic_bool abandoned{false};
    QByteArray payload;
};

class Task : public QRunnable {
public:
    Task(std::shared_ptr<TaskState> state, std::function<QByteArray()> handler)
        : _state(std::move(state)), _handler(std::move(handler))
    {
        setAutoDelete(true);
    }

    void run() override
    {
        if (!_state->abandoned.load()) {
            QByteArray payload;
            try {
                payload = _handler ? _handler() : QByteArray();
            } catch (...) {
                // Match the old serve loop: an exception affects only this
                // request and reads as an empty successful answer.
                payload.clear();
            }
            QMutexLocker locker(&_state->mutex);
            if (!_state->abandoned.load())
                _state->payload = std::move(payload);
            _state->finished = true;
            _state->done.wakeAll();
        }
    }

private:
    std::shared_ptr<TaskState> _state;
    std::function<QByteArray()> _handler;
};

std::once_flag g_poolOnce;
std::atomic<QThreadPool *> g_pool{nullptr};

QThreadPool *workerPool()
{
    // Intentionally leaked: process exit must not wait for a decode that
    // outlived its deadline or cancellation.
    std::call_once(g_poolOnce, [] {
        const int cpuSlots = qMax(1, QThread::idealThreadCount() / 4);
        const long pages = sysconf(_SC_PHYS_PAGES);
        const long pageSize = sysconf(_SC_PAGESIZE);
        int capacity = 1;
        if (pages > 0 && pageSize > 0) {
            const qint64 memorySlots =
                qint64(pages) * pageSize / (4LL * ThumbnailWire::mediaAddressSpace);
            capacity = int(std::clamp(memorySlots, qint64{1}, qint64{cpuSlots}));
        }
        auto *created = new QThreadPool;
        created->setMaxThreadCount(capacity);
        g_pool.store(created, std::memory_order_release);
    });
    return g_pool.load(std::memory_order_acquire);
}

} // namespace

int ThumbnailRunner::activeWorkerCount()
{
    QThreadPool *pool = g_pool.load(std::memory_order_acquire);
    return pool != nullptr ? pool->activeThreadCount() : 0;
}

ThumbnailWorkerResult ThumbnailRunner::call(qint64 requestBytes, qint64 maxRequestBytes,
                                            const std::function<QByteArray()> &handler,
                                            qint64 maxReplyBytes, int deadlineMs,
                                            const std::function<bool()> &cancelled)
{
    using Status = ThumbnailWorkerResult::Status;
    if (cancelled && cancelled())
        return {Status::Cancelled, {}};
    if (requestBytes >= maxRequestBytes)
        return {Status::Failed, {}};

    auto state = std::make_shared<TaskState>();
    workerPool()->start(new Task(state, handler));

    QDeadlineTimer deadline(deadlineMs);
    {
        QMutexLocker locker(&state->mutex);
        while (!state->finished) {
            if (cancelled && cancelled()) {
                state->abandoned.store(true);
                return {Status::Cancelled, {}};
            }
            const qint64 remaining = deadline.remainingTime();
            if (remaining <= 0) {
                state->abandoned.store(true);
                return {Status::Failed, {}};
            }
            state->done.wait(&state->mutex, unsigned(qMin<qint64>(remaining, 25)));
        }
    }
    if (state->payload.size() > maxReplyBytes)
        return {Status::Failed, {}};
    return {Status::Ok, state->payload};
}
