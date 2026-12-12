#pragma once

#include "exportservice.h"
#include "imagery.h"
#include "job.h"
#include "metadata.h"
#include "mpris.h"
#include "previewservice.h"

#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QProcess>
#include <QString>
#include <QThread>

#include <atomic>
#include <functional>

namespace vb::ipc {
class JsonChannel;
}

// Event-thread dispatcher: admission, supersession, lane routing, encode
// job ownership, export-document assembly, MPRIS bridge, and the
// shutdown/EOF lifecycle. Lane threads only execute jobs and report
// back; the channel is touched exclusively here.
class Dispatcher : public QObject {
public:
    Dispatcher(vb::ipc::JsonChannel *channel, QObject *parent = nullptr);
    ~Dispatcher() override;

    void setQuitHook(std::function<void()> hook) { _quitHook = std::move(hook); }
    void handle(QJsonObject request);
    void requestEof();
    // Lane completions land here (re-marshalled to this thread).
    void finishJob(JobPtr job, vb::ipc::Reply reply);

    bool busy() const;
    QString busyDetail() const;

private:
    struct EncodeJob {
        JobPtr job;
        QProcess *process = nullptr;
        QString tempPath;
        QString destPath;
        QByteArray stderrTail;
        double durationSec = 0;
    };

    struct Assembly {
        QString path; // staged document file
        qint64 totalBytes = 0;
        qint64 received = 0;
        int nextIndex = 0;
    };

    void sendReply(const JobPtr &job, vb::ipc::Reply reply);
    void submitComputational(JobPtr job, Lane *lane);
    void startEncode(const JobPtr &job);
    void finishEncode(EncodeJob *encode, int exitCode);
    void maybeQuitAfterRetained();
    void beginQuit();

    vb::ipc::JsonChannel *_channel;
    std::function<void()> _quitHook;

    MetadataLane *_metadata = nullptr;
    PreviewLane *_previewInteractive = nullptr;
    PreviewLane *_previewBackground = nullptr;
    ExportLane *_export = nullptr;
    ImageryLane *_imagery = nullptr;
    ImageryLane *_imageryBg = nullptr;
    ImageryLane *_imageryTileA = nullptr;
    ImageryLane *_imageryTileB = nullptr;
    bool _tileLaneFlip = false;
    QList<QThread *> _threads;

    PreviewCache _cache;
    PreviewCache _thumbsCache;
    PreviewCache _tilesCache;
    MprisPublisher *_mpris = nullptr;

    QHash<qint64, JobPtr> _active;
    QHash<QString, JobPtr> _byReplaceKey;
    QHash<QString, EncodeJob *> _encodes;
    QHash<QString, Assembly> _assemblies;

    std::atomic_bool _dirty{false};
    bool _shutdownRequested = false;
    bool _eof = false;
    bool _quitting = false;
};
