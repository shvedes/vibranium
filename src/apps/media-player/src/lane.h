#pragma once

#include "job.h"

#include <vb/ipc/reply.h>

#include <QMutex>
#include <QObject>

#include <functional>
#include <list>

// A lane is a QObject living on its own thread executing computational
// jobs one at a time. Submission is thread-safe (the dispatcher calls it
// from the event thread); execution is serial per lane, which is what
// bounds decoder concurrency: one interactive preview lane and one
// background lane, one metadata lane, one export lane.
class Lane : public QObject {
public:
    explicit Lane(QObject *parent = nullptr) : QObject(parent) {}
    ~Lane() override = default;

    // Completion callback is invoked (on whatever thread calls it) with
    // the finished job and its reply; the dispatcher re-marshals it to
    // the event thread before touching the channel.
    void setCompleter(std::function<void(JobPtr, vb::ipc::Reply)> completer)
    {
        _completer = std::move(completer);
    }

    void submit(JobPtr job)
    {
        {
            const QMutexLocker locker(&_mutex);
            // A stopping lane still answers (pump replies "cancelled"),
            // but never executes new work.
            if (_stopping)
                job->cancel.cancel();
            _queue.push_back(job);
        }
        QMetaObject::invokeMethod(this, [this] { pump(); },
                                  Qt::QueuedConnection);
    }

    void requestStop()
    {
        const QMutexLocker locker(&_mutex);
        for (const JobPtr &job : _queue)
            job->cancel.cancel();
        _stopping = true;
    }

protected:
    virtual vb::ipc::Reply execute(const JobPtr &job) = 0;

    void finish(const JobPtr &job, vb::ipc::Reply reply)
    {
        if (_completer)
            _completer(job, std::move(reply));
    }

private:
    void pump()
    {
        JobPtr job;
        {
            const QMutexLocker locker(&_mutex);
            if (_running || _queue.empty())
                return;
            job = _queue.front();
            _queue.pop_front();
            _running = true;
        }
        vb::ipc::Reply reply;
        if (job->cancelled()) {
            if (job->typedMeta())
                job->metaResult = BackendError{QStringLiteral("cancelled"),
                                               QStringLiteral("The operation was cancelled.")};
            else if (job->typedImage())
                job->imageResult = ImageResult(BackendError{
                    QStringLiteral("cancelled"),
                    QStringLiteral("The operation was cancelled.")});
            else
                reply = vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                              QStringLiteral("The operation was cancelled."));
        } else {
            reply = execute(job);
        }
        {
            const QMutexLocker locker(&_mutex);
            _running = false;
        }
        finish(job, std::move(reply));
        QMetaObject::invokeMethod(this, [this] { pump(); },
                                  Qt::QueuedConnection);
    }

    QMutex _mutex;
    std::list<JobPtr> _queue;
    bool _running = false;
    bool _stopping = false;
    std::function<void(JobPtr, vb::ipc::Reply)> _completer;
};
