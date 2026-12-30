#pragma once

// Track cache (docs/design/yt-music.md): whole songs kept on disk so playback
// does not depend on the network once a song is here.
//
// What it holds: the compressed audio exactly as the provider serves it
// (stream-copied by remuxToFile into.opus/.m4a, verified by reading the
// file back), one file per track id, in <cacheDir>/tracks. It is a cache,
// not the user's downloads: LRU-evicted to a byte budget (setting
// `trackCacheMiB`, default 1024; 0 disables), never shown as "downloaded".
//
// What goes in (the service decides; see Service::updateTrackCache):
// the current track first (so a seek or a network failure later in the
// song plays from disk), then the next two queue entries (they then
// start instantly, entirely offline), and the previous one. Anything
// no longer wanted is dropped from the fetch queue; files stay until
// evicted.
//
// Threads: the manager lives on the main thread and is the only writer of
// its index. One worker at a time runs the blocking remux on a private
// pool (prefetch never competes with playback for bandwidth or CPU).
// Completions are posted back and fenced by job serial.
//
// Boundary: it fetches the same authorized URL playback would use, only
// for tracks in the user's own queue, and a refusal (HTTP 4xx) is final
// for that track until the queue changes again; no retry, no other client.

#include "domain.h"
#include "provider.h"
#include "remux.h"

#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QSet>
#include <QThreadPool>

#include <atomic>
#include <functional>
#include <memory>
#include <optional>

namespace vb::ytmusic {

class TrackCache : public QObject {
    Q_OBJECT
public:
    // Resolves a track to a fresh remote source (the provider path, not
    // the cache or downloads). Returns a cancel function.
    using Resolver = std::function<std::function<void()>(const Track &, ResolveDone)>;

    TrackCache(QString dir, Resolver resolver, QObject *parent = nullptr);
    ~TrackCache() override;

    void setBudgetBytes(qint64 bytes); // 0 disables (and clears)
    // A complete cached file as a playable local source (and marks it
    // recently used), or nullopt.
    std::optional<SourceDesc> localSource(const QString &trackId);
    bool contains(const QString &trackId) const { return _index.contains(trackId); }
    // The wanted set, most important first. Queued fetches not in it are
    // dropped; an in-flight fetch not in it is cancelled.
    void want(const QList<Track> &tracks);
    // After an anonymous-session reset: forget refusals and restart the
    // in-flight fetch (its URL came from the old session).
    void sessionReset();
    QJsonObject diagnostics() const;
    int workerCount() const { return _pool.activeThreadCount(); }

signals:
    // A track finished caching (the service hands it to playback).
    void cached(const QString &trackId);
    // A fetch was refused by the media server (HTTP 4xx): early evidence
    // that the anonymous session went bad (Service resets it).
    void refused(const QString &trackId);

private:
    struct Entry {
        QString path;
        qint64 bytes = 0;
        qint64 usedMs = 0;
    };
    struct Job {
        Track track;
        quint64 serial = 0;
        std::shared_ptr<std::atomic<bool>> cancel;
        std::function<void()> cancelResolve;
        bool running = false;
    };

    void indexDir();
    void pump();
    void startJob();
    void finish(quint64 serial, const RemuxResult &result, const QString &partPath, const QString &finalPath);
    void evict(qint64 incomingBytes);
    void dropJob(bool cancelRunning);

    QString _dir;
    Resolver _resolver;
    qint64 _budget = 1024LL * 1024 * 1024;
    QHash<QString, Entry> _index;
    qint64 _bytes = 0;
    QList<Track> _wanted;
    std::optional<Job> _job; // at most one fetch at a time
    QSet<QString> _refused; // refused/failed in this wanted generation
    quint64 _nextSerial = 1;
    QThreadPool _pool; // declared last: drained first in the destructor
    quint64 _fetched = 0, _hits = 0, _failures = 0, _evictions = 0;
};

} // namespace vb::ytmusic
