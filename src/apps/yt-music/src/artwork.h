#pragma once

// The main thread owns acquisition, subscribers and cache publication.
// Workers decode bounded inputs and return unpublished temporary files.

#include "http.h"

#include <QSet>
#include <QThreadPool>
#include <QTimer>

#include <atomic>
#include <memory>

namespace vb::ytmusic {

// Artwork identity (pure, unit-tested). YouTube serves one image under
// many URLs: googleusercontent/ggpht encode the size in a "=w120-h120..."
// or "=s576" path suffix, and i.ytimg.com adds per-response signed query
// strings (sqp/rs) that change between responses. Keying the cache by the
// raw URL downloaded the same cover again from Home, Library, the playlist
// header and after every refresh (live captures: 1433 URLs, 723 images).
//
// identity cache key: the image, plus a size class (small: tiers up to
// 320 px, large: above), so a row thumbnail never costs a
// 1200 px download and a header never upscales a 60 px one
// fetchUrl what to download: for googleusercontent/ggpht one standard
// size per class (the image server resizes on request);
// otherwise the URL as given
// Other hosts: identity is the URL itself (previous behaviour).
struct ArtworkSource {
    QString identity;
    QString fetchUrl;
    bool large = false;
};
ArtworkSource artworkSource(const QString &url, int tierEdge);

class ArtworkCache : public QObject {
    Q_OBJECT
public:
    ArtworkCache(HttpScheduler *http, QString cacheDir, QObject *parent = nullptr);
    ~ArtworkCache() override;

    using Callback = std::function<void(const QString &)>;
    quint64 fetch(const QString &url, int edge, Callback done);
    int waitingCount() const { return int(_waiting.size()); }
    void cancel(quint64 token);
    void clear();
    QString cacheDir() const { return _dir; }
    qint64 diskBytes() const { return _diskBytes; }
    int pendingCount() const { return int(_works.size()); }
    int workerCount() const { return _pool.activeThreadCount(); }

signals:
    void artworkReady(const QString &url, int edge, const QString &path);

private:
    struct Subscriber {
        quint64 token;
        int edge;
        Callback done;
    };
    struct Work {
        enum Phase { Downloading, Ready, Running };
        QString url; // fetch URL
        QString identity; // cache identity (artworkSource)
        QString requestUrl; // first requested URL (artworkReady)
        quint64 serial;
        QList<Subscriber> subscribers;
        QByteArray body;
        std::shared_ptr<std::atomic_bool> cancelled;
        quint64 httpToken = 0;
        Phase phase = Downloading;
        bool triedOriginal = false;
    };
    struct File {
        qint64 bytes;
        qint64 touched;
    };
    struct Processed;

    void indexFiles();
    QString cachePathFor(const QString &url, int edge) const;
    QString originalPathFor(const QString &url) const;
    bool removeFile(const QString &path);
    bool makeRoom(qint64 bytes, bool addingFile, const QSet<QString> &pinned = {});
    bool publish(const QString &temp, const QString &path, const QSet<QString> &pinned);
    void download(const QString &key);
    void pump();
    // Requests over the in-flight limits, or inside a short retry cooldown,
    // wait here (FIFO, bounded) instead of being answered empty: an empty
    // answer is final for the UI, which never re-asks.
    struct Waiting {
        QString url;
        int edge;
        quint64 token;
        Callback done;
    };
    quint64 fetchWithToken(const QString &url, int edge, quint64 token, Callback done);
    quint64 enqueueWaiting(const QString &url, int edge, quint64 token, Callback done);
    void pumpWaiting();
    QList<Waiting> _waiting;
    QHash<quint64, int> _tokenAttempts; // transient-failure retries per request (max 3)
    QTimer _waitTimer;
    void complete(const QString &key, quint64 serial, qsizetype bytes,
                  const std::shared_ptr<Processed> &result);
    Work takeWork(const QString &key);
    void fail(const QString &key, int cooldownSeconds);

    HttpScheduler *_http;
    QString _dir;
    QThreadPool _pool;
    QElapsedTimer _clock;
    QHash<QString, Work> _works;
    QHash<quint64, QString> _subscriptions;
    QList<QString> _ready;
    QHash<QString, qint64> _retryAt;
    QHash<QString, File> _files;
    qsizetype _workerBytes = 0;
    qint64 _diskBytes = 0;
    quint64 _nextToken = 1;
    quint64 _nextSerial = 1;
    int _running = 0;
    bool _indexed = false;
};

} // namespace vb::ytmusic
