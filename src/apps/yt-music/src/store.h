#pragma once

// SQLite connection and cache accounting belong to one worker. The
// main thread enqueues jobs; results are delivered through MainPoster.

#include "domain.h"
#include "queue.h"

#include <condition_variable>
#include <deque>
#include <functional>
#include <mutex>
#include <thread>

struct sqlite3;

namespace vb::ytmusic {

class Store {
public:
    explicit Store(QString path);
    ~Store();

    Store(const Store &) = delete;
    Store &operator=(const Store &) = delete;

    void start();
    void shutdown();
    int workerCount() const { return _thread.joinable() ? 1 : 0; }

    using MainPoster = std::function<void(std::function<void()>)>;
    void setMainPoster(MainPoster poster) { _poster = std::move(poster); }

    struct Restored {
        bool available = false;
        bool ok = false;
        bool queueRestored = false;
        Queue queue;
        double volume = 0.8;
        // Resume point of the current entry (0 = start); see
        // PlaybackCoordinator::restoreQueue.
        double positionSec = 0;
        QJsonObject settings;
    };
    void loadState(std::function<void(Restored)> done);
    void saveQueue(const QJsonObject &queueJson, double volume);
    void saveSettings(const QJsonObject &settings);
    // `scope` tags the entry with its continuation-independent
    // browse identity (the first-page key): invalidating a scope
    // drops every page of that browse, not just page one.
    void putBrowseCache(const QString &key, QByteArray json, qint64 ttlSec,
                        const QString &scope = QString());
    quint64 getBrowseCache(const QString &key, std::function<void(QByteArray json, bool fresh)> done);
    void cancelCacheRead(quint64 token);
    void clearCaches();
    // Drops specific browse cache entries (account writes invalidate the
    // pages they changed). Pending writes of those keys are discarded too.
    // `scopes` additionally drops every entry tagged with one of those
    // browse identities — all continuation pages, not just page one.
    void removeBrowseCache(const QStringList &keys,
                           const QStringList &scopes = QStringList());
    QString lastError() const;

private:
    enum class JobKind { Load, SaveQueue, SaveSettings, PutCache, GetCache, ClearCaches, RemoveCache };
    struct Job {
        JobKind kind;
        QString key;
        QString scope; // PutCache: continuation-independent browse identity
        QStringList keys; // RemoveCache
        QStringList scopes; // RemoveCache
        QByteArray json;
        qint64 ttlSec = 0;
        quint64 token = 0;
        QJsonObject object;
        double volume = 0.8;
        std::function<void(Restored)> loadDone;
        std::function<void(QByteArray, bool)> getDone;
    };
    void loop();
    bool openDb();
    void execJob(Job job);
    void enqueueLatest(Job job);
    void postToMain(std::function<void()> fn);
    void reportError(const QString &operation);
    bool initBrowseCache();
    void restoreState(std::function<void(Restored)> done);
    void putCache(const Job &job);
    void removeCache(const Job &job);
    bool trimCache(qint64 &rows, qint64 &bytes);

    QString _path;
    MainPoster _poster;
    std::thread _thread;
    mutable std::mutex _mutex;
    std::condition_variable _cv;
    std::deque<Job> _jobs;
    qsizetype _pendingCacheBytes = 0;
    quint64 _nextToken = 1;
    bool _stopping = false;
    QString _error;

    // Worker only.
    sqlite3 *_db = nullptr;
    bool _cacheAvailable = false;
    qint64 _cacheRows = 0;
    qint64 _cacheBytes = 0;
};

} // namespace vb::ytmusic
