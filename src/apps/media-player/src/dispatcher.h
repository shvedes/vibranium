#pragma once

#include "exportservice.h"
#include "imagery.h"
#include "job.h"
#include "metadata.h"
#include "mpris.h"
#include "previewservice.h"

#include <vb/ipc/reply.h>

#include <QHash>
#include <QJsonObject>
#include <QJsonValue>
#include <QObject>
#include <QString>
#include <QThread>

#include <array>
#include <atomic>
#include <functional>

// App-local sender interface: the shipped app's bridge delivers replies and
// events to QML in-process; the test harness writes the same frames to the
// JSON-lines channel. The dispatcher never touches a transport directly.
class DispatcherTransport {
public:
    virtual ~DispatcherTransport() = default;
    virtual void reply(const QJsonValue &id, const vb::ipc::Reply &reply) = 0;
    // Typed metadata and imagery replies. The default keeps the external
    // JSON harness unchanged; the app transport overrides them to post
    // the struct across threads without a JSON pass.
    virtual void typedReply(const QJsonValue &id, const MetaResult &result);
    virtual void typedReply(const QJsonValue &id, const ImageResult &result);
    virtual void typedReply(const QJsonValue &id, const MprisResult &result);
    // Typed playback-state events. The default keeps the JSON event stream
    // for the harness; the app transport posts the struct to the GUI thread.
    virtual void typedEvent(const MprisCommandEvent &event);
    virtual void event(const QJsonObject &event) = 0;
    virtual void finish() = 0;
};

// Event-thread dispatcher: admission, supersession, lane routing, encode
// job ownership, export-document assembly, MPRIS bridge, and the
// shutdown/EOF lifecycle. Lane threads only execute jobs and report
// back; the channel is touched exclusively here.
class Dispatcher : public QObject {
public:
    explicit Dispatcher(DispatcherTransport *transport, QObject *parent = nullptr);
    ~Dispatcher() override;

    void setQuitHook(std::function<void()> hook) { _quitHook = std::move(hook); }
    void handle(QJsonObject request);
    void handleMeta(qint64 id, MetaRequest request, const QString &jobKey = {});
    void handleImage(qint64 id, ImageRequest request);
    void handleMpris(const QJsonValue &id, const MprisRequest &request);
    void requestEof();
    // Lane completions land here (re-marshalled to this thread).
    void finishJob(JobPtr job, vb::ipc::Reply reply);

    bool busy() const;
    QString busyDetail() const;
    int laneCount() const;
    int workerCount() const;

private:
    struct EncodeJob {
        JobPtr job;
        QString tempPath;
        QString destPath;
        double durationSec = 0;
    };

    struct Assembly {
        QString path; // staged document file
        qint64 totalBytes = 0;
        qint64 received = 0;
        int nextIndex = 0;
    };

    // Lanes start on admitted demand: an empty viewer creates no thread
    // and initializes no codec library.
    enum class LaneId {
        Metadata,
        PreviewInteractive,
        PreviewBackground,
        Export,
        Imagery,
        ImageryBg,
        ImageryTileA,
        ImageryTileB,
        Encode,
        Count,
    };

    void sendReply(const JobPtr &job, vb::ipc::Reply reply);
    void submitComputational(JobPtr job, LaneId id);
    // The lane for `id`, created on first use on this thread after its
    // native library is initialized; nullptr once quitting.
    Lane *laneFor(LaneId id);
    Lane *existingLane(LaneId id) const { return _lanes[size_t(id)]; }
    bool stopping() const { return _quitting || _shutdownRequested || _eof; }
    void startEncode(const JobPtr &job);
    void finishEncodeJob(const JobPtr &job, const vb::ipc::Reply &laneReply);
    void maybeQuitAfterRetained();
    void beginQuit();

    DispatcherTransport *_transport;
    std::function<void()> _quitHook;

    std::array<Lane *, size_t(LaneId::Count)> _lanes{};
    bool _ffmpegReady = false; // FFmpeg/VAAPI probed on this thread
    bool _vipsReady = false;   // libvips initialized on this thread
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
