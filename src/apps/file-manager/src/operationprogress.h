#pragma once

#include "notificationpolicy.h"
#include "reply.h"

#include <QElapsedTimer>
#include <QJsonDocument>
#include <QJsonObject>
#include <QString>

#include <functional>
#include <utility>

// One shared progress/notice channel for every mutating operation. It owns
// the request clock and the policy decision, but still streams progress while
// the operation is silent: cancellation, close protection and tests need the
// execution signal even when no card exists. `notice` is the single field the
// window uses to decide whether that signal becomes user-visible.
class OperationProgress {
public:
    using Sink = std::function<void(const QJsonObject &)>;

    OperationProgress(const Sink &sink, const QJsonObject &request, QString operation = {})
        : _sink(sink), _id(request.value(QStringLiteral("id"))),
          _operation(operation.isEmpty()
              ? request.value(QStringLiteral("cmd")).toString() : std::move(operation))
    {
        _clock.start();
    }

    OperationProgress(const Sink &sink, const QJsonValue &id, QString operation)
        : _sink(sink), _id(id), _operation(std::move(operation))
    {
        _clock.start();
    }

    void publish(const QString &path, qint64 done, qint64 total,
                 qint64 bytesDone = 0, qint64 bytesTotal = 0,
                 qint64 filesDone = 0, qint64 filesTotal = 0,
                 qint64 foldersDone = 0, qint64 foldersTotal = 0,
                 bool preparing = false)
    {
        if (!_sink)
            return;
        const qint64 elapsed = _clock.elapsed();
        const bool eligible = _policy.observe(NotificationPolicy::Snapshot{
            preparing, done, total, bytesDone, bytesTotal,
            filesDone, filesTotal, foldersDone, foldersTotal});
        // Empty paths delimit phases and always publish their exact counters.
        if (preparing == _preparing && !path.isEmpty() && elapsed - _lastPublishMs < 60)
            return;
        _preparing = preparing;
        _lastPublishMs = elapsed;
        const qint64 rate = bytesDone > 0 && elapsed > 0 ? bytesDone * 1000 / elapsed : 0;
        _sink(QJsonObject{
            {QStringLiteral("event"), QStringLiteral("progress")},
            {QStringLiteral("id"), _id},
            {QStringLiteral("op"), _operation},
            {QStringLiteral("phase"),
             preparing ? QStringLiteral("preparing") : QStringLiteral("running")},
            {QStringLiteral("notice"), eligible},
            {QStringLiteral("path"), path},
            {QStringLiteral("done"), double(done)},
            {QStringLiteral("total"), double(total)},
            {QStringLiteral("bytesDone"), double(bytesDone)},
            {QStringLiteral("bytesTotal"), double(bytesTotal)},
            {QStringLiteral("filesDone"), double(filesDone)},
            {QStringLiteral("filesTotal"), double(filesTotal)},
            {QStringLiteral("foldersDone"), double(foldersDone)},
            {QStringLiteral("foldersTotal"), double(foldersTotal)},
            {QStringLiteral("elapsedMs"), double(elapsed)},
            {QStringLiteral("bytesPerSecond"), double(rate)},
        });
    }

    bool settle() { return _policy.settle(); }
    qint64 elapsed() const { return _clock.elapsed(); }

private:
    Sink _sink;
    QJsonValue _id;
    QString _operation;
    bool _preparing = false;
    QElapsedTimer _clock;
    qint64 _lastPublishMs = -1000;
    NotificationPolicy _policy;
};

// Append the backend's notification decision to a small success reply. The
// result object is re-encoded because Reply intentionally exposes no mutable
// view; archive and remote replies are small enough that this is irrelevant.
inline Reply withNotice(const Reply &reply, bool notice)
{
    QJsonParseError error;
    const QJsonDocument document = QJsonDocument::fromJson(reply.body(), &error);
    if (error.error != QJsonParseError::NoError || !document.isObject())
        return reply;
    const QJsonObject root = document.object();
    const QJsonValue resultValue = root.value(QStringLiteral("result"));
    if (!resultValue.isObject())
        return reply;
    QJsonObject result = resultValue.toObject();
    result.insert(QStringLiteral("notice"), notice);
    return Reply::ok(result);
}
