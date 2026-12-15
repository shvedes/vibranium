#include "store.h"

#include <QDateTime>
#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>

#include <algorithm>
#include <cmath>

#include <sqlite3.h>

namespace vb::ytmusic {
namespace {

constexpr int kSchemaVersion = 1;
constexpr int kMaxCacheRows = 2000;
constexpr qsizetype kMaxCacheBytes = 16 * 1024 * 1024;
constexpr qsizetype kMaxPendingCacheBytes = 8 * 1024 * 1024;
constexpr int kMaxPendingCacheWrites = 32;
constexpr int kMaxPendingCacheReads = 128;

bool execSql(sqlite3 *db, const char *sql)
{
    return sqlite3_exec(db, sql, nullptr, nullptr, nullptr) == SQLITE_OK;
}

struct Statement {
    sqlite3_stmt *stmt = nullptr;

    Statement(sqlite3 *db, const char *sql)
    {
        sqlite3_prepare_v2(db, sql, -1, &stmt, nullptr);
    }
    ~Statement() { sqlite3_finalize(stmt); }
    Statement(const Statement &) = delete;
    Statement &operator=(const Statement &) = delete;

    void bind(int index, const QByteArray &bytes) const
    {
        if (stmt)
            sqlite3_bind_text64(stmt, index, bytes.constData(), bytes.size(),
                                SQLITE_TRANSIENT, SQLITE_UTF8);
    }

    QByteArray bytes(int column) const
    {
        const auto *text = reinterpret_cast<const char *>(sqlite3_column_text(stmt, column));
        return QByteArray(text, sqlite3_column_bytes(stmt, column));
    }

    int step() const { return stmt ? sqlite3_step(stmt) : SQLITE_ERROR; }
};

quint64 entryId(const QJsonValue &value)
{
    const qint64 id = value.toInteger();
    return id > 0 && quint64(id) <= kMaxQueueEntryId ? quint64(id) : 0;
}

} // namespace

Store::Store(QString path) : _path(std::move(path)) {}

Store::~Store()
{
    shutdown();
}

void Store::start()
{
    if (!_thread.joinable())
        _thread = std::thread([this] { loop(); });
}

void Store::shutdown()
{
    {
        std::lock_guard lock(_mutex);
        _stopping = true;
        std::erase_if(_jobs, [](const Job &job) {
            return job.kind == JobKind::GetCache || job.kind == JobKind::PutCache;
        });
        _pendingCacheBytes = 0;
    }
    _cv.notify_one();
    if (_thread.joinable())
        _thread.join();
}

QString Store::lastError() const
{
    std::lock_guard lock(_mutex);
    return _error;
}

void Store::postToMain(std::function<void()> fn)
{
    if (_poster)
        _poster(std::move(fn));
    else
        fn();
}

void Store::loadState(std::function<void(Restored)> done)
{
    Job job{};
    job.kind = JobKind::Load;
    job.loadDone = std::move(done);
    enqueueLatest(std::move(job));
}

void Store::enqueueLatest(Job job)
{
    {
        std::lock_guard lock(_mutex);
        if (_stopping)
            return;
        std::erase_if(_jobs, [&job](const Job &older) { return older.kind == job.kind; });
        _jobs.push_back(std::move(job));
    }
    _cv.notify_one();
}

void Store::saveQueue(const QJsonObject &queueJson, double volume)
{
    Job job{};
    job.kind = JobKind::SaveQueue;
    job.object = queueJson;
    job.volume = volume;
    enqueueLatest(std::move(job));
}

void Store::saveSettings(const QJsonObject &settings)
{
    Job job{};
    job.kind = JobKind::SaveSettings;
    job.object = settings;
    enqueueLatest(std::move(job));
}

void Store::putBrowseCache(const QString &key, QByteArray json, qint64 ttlSec,
                           const QString &scope)
{
    if (json.size() > kMaxHttpResponseBytes || key.size() > 256)
        return;
    Job job{};
    job.kind = JobKind::PutCache;
    job.key = key;
    job.scope = scope;
    job.json = std::move(json);
    job.ttlSec = ttlSec;
    {
        std::lock_guard lock(_mutex);
        if (_stopping)
            return;
        int writes = 0;
        for (auto it = _jobs.begin(); it != _jobs.end();) {
            if (it->kind != JobKind::PutCache) {
                ++it;
                continue;
            }
            if (it->key == key) {
                _pendingCacheBytes -= it->json.size();
                it = _jobs.erase(it);
            } else {
                ++writes;
                ++it;
            }
        }
        if (writes >= kMaxPendingCacheWrites
            || job.json.size() > kMaxPendingCacheBytes - _pendingCacheBytes)
            return;
        _pendingCacheBytes += job.json.size();
        _jobs.push_back(std::move(job));
    }
    _cv.notify_one();
}

quint64 Store::getBrowseCache(const QString &key, std::function<void(QByteArray, bool)> done)
{
    quint64 token = 0;
    {
        std::lock_guard lock(_mutex);
        const auto reads = std::count_if(_jobs.begin(), _jobs.end(),
                                        [](const Job &job) { return job.kind == JobKind::GetCache; });
        if (!_stopping && reads < kMaxPendingCacheReads) {
            token = _nextToken++;
            Job job{};
            job.kind = JobKind::GetCache;
            job.key = key;
            job.token = token;
            job.getDone = std::move(done);
            _jobs.push_back(std::move(job));
        }
    }
    if (token)
        _cv.notify_one();
    else
        done({}, false);
    return token;
}

void Store::cancelCacheRead(quint64 token)
{
    if (!token)
        return;
    std::lock_guard lock(_mutex);
    std::erase_if(_jobs, [token](const Job &job) { return job.token == token; });
}

void Store::removeBrowseCache(const QStringList &keys,
                              const QStringList &scopes)
{
    if (keys.isEmpty() && scopes.isEmpty())
        return;
    {
        std::lock_guard lock(_mutex);
        if (_stopping)
            return;
        for (auto it = _jobs.begin(); it != _jobs.end();) {
            if (it->kind == JobKind::PutCache
                && (keys.contains(it->key)
                    || (!it->scope.isEmpty() && scopes.contains(it->scope)))) {
                _pendingCacheBytes -= it->json.size();
                it = _jobs.erase(it);
            } else {
                ++it;
            }
        }
        Job job{};
        job.kind = JobKind::RemoveCache;
        job.keys = keys;
        job.scopes = scopes;
        _jobs.push_back(std::move(job));
    }
    _cv.notify_one();
}

void Store::clearCaches()
{
    {
        std::lock_guard lock(_mutex);
        if (_stopping)
            return;
        std::erase_if(_jobs, [](const Job &job) {
            return job.kind == JobKind::PutCache || job.kind == JobKind::ClearCaches;
        });
        _pendingCacheBytes = 0;
        Job job{};
        job.kind = JobKind::ClearCaches;
        _jobs.push_back(std::move(job));
    }
    _cv.notify_one();
}

void Store::loop()
{
    if (!openDb()) {
        sqlite3_close(_db);
        _db = nullptr;
    } else {
        _cacheAvailable = initBrowseCache();
    }
    for (;;) {
        Job job{};
        {
            std::unique_lock lock(_mutex);
            _cv.wait(lock, [this] { return _stopping || !_jobs.empty(); });
            if (_jobs.empty())
                break;
            job = std::move(_jobs.front());
            _jobs.pop_front();
            if (job.kind == JobKind::PutCache)
                _pendingCacheBytes -= job.json.size();
        }
        execJob(std::move(job));
    }
    sqlite3_close(_db);
    _db = nullptr;
}

void Store::reportError(const QString &operation)
{
    std::lock_guard lock(_mutex);
    _error = operation;
    if (_db && sqlite3_errcode(_db) != SQLITE_OK)
        _error += QStringLiteral(": ") + QString::fromUtf8(sqlite3_errmsg(_db));
}

bool Store::openDb()
{
    QDir().mkpath(QFileInfo(_path).absolutePath());
    if (sqlite3_open_v2(_path.toUtf8().constData(), &_db,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW,
                        nullptr) != SQLITE_OK) {
        reportError(QStringLiteral("state database open failed"));
        return false;
    }
    sqlite3_busy_timeout(_db, 150);
    {
        Statement check(_db, "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='meta'");
        const int status = check.step();
        if (status == SQLITE_ROW) {
            Statement version(_db, "SELECT value FROM meta WHERE key='schema_version'");
            const int rc = version.step();
            if ((rc == SQLITE_ROW && version.bytes(0) != QByteArray::number(kSchemaVersion))
                || (rc != SQLITE_ROW && rc != SQLITE_DONE)) {
                reportError(QStringLiteral("unsupported or unreadable state database schema"));
                return false;
            }
        } else if (status != SQLITE_DONE) {
            reportError(QStringLiteral("state database schema unreadable"));
            return false;
        }
    }

    if (!execSql(_db, "PRAGMA journal_mode=WAL;"
                      "PRAGMA synchronous=NORMAL;"
                      "PRAGMA wal_autocheckpoint=256;"
                      "PRAGMA journal_size_limit=4194304;"
                      "PRAGMA foreign_keys=ON;")) {
        reportError(QStringLiteral("state database configuration failed"));
        return false;
    }

    if (!execSql(_db, "BEGIN;"
                      "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);"
                      "CREATE TABLE IF NOT EXISTS queue_state(id INTEGER PRIMARY KEY CHECK(id=1),"
                      " json TEXT, volume REAL);"
                      "CREATE TABLE IF NOT EXISTS settings(id INTEGER PRIMARY KEY CHECK(id=1), json TEXT);"
                      "INSERT OR IGNORE INTO meta(key,value) VALUES('schema_version','1');"
                      "COMMIT;")) {
        reportError(QStringLiteral("state database schema initialization failed"));
        execSql(_db, "ROLLBACK");
        return false;
    }
    return true;
}

bool Store::initBrowseCache()
{
    if (execSql(_db, "CREATE TABLE IF NOT EXISTS browse_cache(key TEXT PRIMARY KEY, json TEXT,"
                     " expires INTEGER, updated INTEGER, scope TEXT DEFAULT '');"
                     "CREATE INDEX IF NOT EXISTS browse_cache_updated ON browse_cache(updated,key);")) {
        // Pre-scope databases gain the column empty: their rows keep
        // exact-key invalidation only and expire on their own.
        bool haveScope = false;
        Statement info(_db, "PRAGMA table_info(browse_cache)");
        while (info.step() == SQLITE_ROW) {
            const auto *name = reinterpret_cast<const char *>(
                sqlite3_column_text(info.stmt, 1));
            if (name && QString::fromUtf8(name) == QLatin1String("scope"))
                haveScope = true;
        }
        if (!haveScope && !execSql(_db, "ALTER TABLE browse_cache ADD COLUMN scope TEXT DEFAULT ''")) {
            reportError(QStringLiteral("browse cache scope migration failed"));
            execSql(_db, "ROLLBACK");
            return false;
        }
        Statement stats(_db, "SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(key AS BLOB))"
                             " + LENGTH(CAST(json AS BLOB))),0) FROM browse_cache");
        if (stats.step() == SQLITE_ROW) {
            _cacheRows = sqlite3_column_int64(stats.stmt, 0);
            _cacheBytes = sqlite3_column_int64(stats.stmt, 1);
            sqlite3_reset(stats.stmt);
            if (execSql(_db, "BEGIN") && trimCache(_cacheRows, _cacheBytes)
                && execSql(_db, "COMMIT"))
                return true;
        }
    }
    reportError(QStringLiteral("browse cache initialization failed"));
    execSql(_db, "ROLLBACK");
    return false;
}

bool Store::trimCache(qint64 &rows, qint64 &bytes)
{
    if (rows <= kMaxCacheRows && bytes <= kMaxCacheBytes)
        return true;
    // Scan the eviction order once, then delete the prefix. All work
    // remains inside the insertion or startup transaction.
    Statement oldest(_db, "SELECT COALESCE(LENGTH(CAST(key AS BLOB))"
                          " + LENGTH(CAST(json AS BLOB)),0) FROM browse_cache ORDER BY updated,key");
    qint64 removeCount = 0;
    while (rows > kMaxCacheRows || bytes > kMaxCacheBytes) {
        if (oldest.step() != SQLITE_ROW)
            return false;
        ++removeCount;
        --rows;
        bytes -= sqlite3_column_int64(oldest.stmt, 0);
    }
    sqlite3_reset(oldest.stmt);
    Statement remove(_db, "DELETE FROM browse_cache WHERE rowid IN (SELECT rowid FROM browse_cache"
                          " ORDER BY updated,key LIMIT ?)");
    if (!remove.stmt)
        return false;
    sqlite3_bind_int64(remove.stmt, 1, removeCount);
    return remove.step() == SQLITE_DONE;
}

void Store::putCache(const Job &job)
{
    const QByteArray key = job.key.toUtf8();
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    qint64 rows = _cacheRows;
    qint64 bytes = _cacheBytes;

    Statement previous(_db, "SELECT LENGTH(CAST(json AS BLOB)) FROM browse_cache WHERE key=?");
    previous.bind(1, key);
    const int previousResult = previous.step();
    if (previousResult == SQLITE_ROW)
        bytes -= sqlite3_column_int64(previous.stmt, 0);
    else if (previousResult == SQLITE_DONE) {
        ++rows;
        bytes += key.size();
    } else {
        reportError(QStringLiteral("browse cache lookup failed"));
        return;
    }
    sqlite3_reset(previous.stmt);
    bytes += job.json.size();

    Statement write(_db, "INSERT INTO browse_cache(key,json,expires,updated,scope)"
                         " VALUES(?,?,?,?,?)"
                         " ON CONFLICT(key) DO UPDATE SET json=excluded.json,"
                         " expires=excluded.expires, updated=excluded.updated,"
                         " scope=excluded.scope");
    if (write.stmt && execSql(_db, "BEGIN")) {
        write.bind(1, key);
        write.bind(2, job.json);
        sqlite3_bind_int64(write.stmt, 3, now / 1000 + job.ttlSec);
        sqlite3_bind_int64(write.stmt, 4, now);
        write.bind(5, job.scope.toUtf8());
        if (write.step() == SQLITE_DONE && trimCache(rows, bytes) && execSql(_db, "COMMIT")) {
            _cacheRows = rows;
            _cacheBytes = bytes;
            return;
        }
    }
    reportError(QStringLiteral("browse cache write failed"));
    execSql(_db, "ROLLBACK");
}

void Store::execJob(Job job)
{
    switch (job.kind) {
    case JobKind::Load: {
        Restored out;
        out.available = _db != nullptr;
        if (_db) {
            Statement queue(_db, "SELECT json,volume FROM queue_state WHERE id=1"
                                 " AND LENGTH(CAST(json AS BLOB)) <= 16777216");
            const int queueStatus = queue.step();
            if (queueStatus == SQLITE_ROW) {
                const auto doc = QJsonDocument::fromJson(queue.bytes(0));
                if (doc.isObject()) {
                    const QJsonObject object = doc.object();
                    QList<QueueEntry> entries;
                    const QJsonArray array = object.value(QStringLiteral("entries")).toArray();
                    const qsizetype count = qMin(array.size(), qsizetype(kMaxQueueEntries));
                    entries.reserve(count);
                    for (qsizetype i = 0; i < count; ++i) {
                        const QJsonObject entry = array.at(i).toObject();
                        entries.append({entryId(entry.value(QStringLiteral("entryId"))),
                                        Track::fromJson(entry)});
                    }
                    const qint64 nextId = object.value(QStringLiteral("nextEntryId")).toInteger();
                    out.queue.restore(std::move(entries), entryId(object.value(QStringLiteral("currentEntryId"))),
                                      object.value(QStringLiteral("shuffle")).toBool(),
                                      repeatFromString(object.value(QStringLiteral("repeat")).toString()),
                                      quint64(qMax(nextId, qint64(0))));
                    if (sqlite3_column_type(queue.stmt, 1) != SQLITE_NULL) {
                        const double volume = sqlite3_column_double(queue.stmt, 1);
                        if (std::isfinite(volume))
                            out.volume = qBound(0.0, volume, 1.0);
                    }
                    const double resume = object.value(QStringLiteral("positionSec")).toDouble(0);
                    if (std::isfinite(resume) && resume > 0 && resume < 24 * 3600)
                        out.positionSec = resume;
                    out.queueRestored = true;
                    out.ok = true;
                } else {
                    reportError(QStringLiteral("queue state JSON is unreadable"));
                }
            } else if (queueStatus != SQLITE_DONE) {
                reportError(QStringLiteral("queue state read failed"));
            }

            Statement settings(_db, "SELECT json FROM settings WHERE id=1"
                                    " AND LENGTH(CAST(json AS BLOB)) <= 16384");
            const int settingsStatus = settings.step();
            if (settingsStatus == SQLITE_ROW) {
                const auto doc = QJsonDocument::fromJson(settings.bytes(0));
                if (doc.isObject()) {
                    out.settings = doc.object();
                    out.ok = true;
                } else {
                    reportError(QStringLiteral("settings JSON is unreadable"));
                }
            } else if (settingsStatus != SQLITE_DONE) {
                reportError(QStringLiteral("settings read failed"));
            }
        }
        postToMain([done = std::move(job.loadDone), out = std::move(out)]() mutable {
            if (done)
                done(std::move(out));
        });
        break;
    }
    case JobKind::SaveQueue:
    case JobKind::SaveSettings: {
        if (!_db)
            break;
        const bool queue = job.kind == JobKind::SaveQueue;
        Statement save(_db, queue
            ? "INSERT INTO queue_state(id,json,volume) VALUES(1,?,?)"
              " ON CONFLICT(id) DO UPDATE SET json=excluded.json,volume=excluded.volume"
            : "INSERT INTO settings(id,json) VALUES(1,?)"
              " ON CONFLICT(id) DO UPDATE SET json=excluded.json");
        if (save.stmt) {
            save.bind(1, QJsonDocument(job.object).toJson(QJsonDocument::Compact));
            if (queue)
                sqlite3_bind_double(save.stmt, 2, job.volume);
        }
        if (save.step() != SQLITE_DONE)
            reportError(queue ? QStringLiteral("queue state write failed")
                              : QStringLiteral("settings write failed"));
        break;
    }
    case JobKind::GetCache: {
        QByteArray json;
        bool fresh = false;
        if (_cacheAvailable) {
            Statement read(_db, "SELECT json,expires FROM browse_cache WHERE key=?"
                                " AND LENGTH(CAST(json AS BLOB)) <= 4194304");
            read.bind(1, job.key.toUtf8());
            const int status = read.step();
            if (status == SQLITE_ROW) {
                json = read.bytes(0);
                fresh = sqlite3_column_int64(read.stmt, 1) > QDateTime::currentSecsSinceEpoch();
            } else if (status != SQLITE_DONE) {
                reportError(QStringLiteral("browse cache read failed"));
            }
        }
        postToMain([done = std::move(job.getDone), json = std::move(json), fresh]() mutable {
            if (done)
                done(std::move(json), fresh);
        });
        break;
    }
    case JobKind::PutCache:
        if (_cacheAvailable)
            putCache(job);
        break;
    case JobKind::RemoveCache:
        if (_cacheAvailable) {
            Statement remove(_db, "DELETE FROM browse_cache WHERE key=?");
            bool ok = remove.stmt != nullptr;
            for (const QString &key : job.keys) {
                if (!ok)
                    break;
                remove.bind(1, key.toUtf8());
                ok = remove.step() == SQLITE_DONE;
                sqlite3_reset(remove.stmt);
            }
            if (ok && !job.scopes.isEmpty()) {
                Statement removeScope(_db, "DELETE FROM browse_cache WHERE scope=?");
                ok = removeScope.stmt != nullptr;
                for (const QString &scope : job.scopes) {
                    if (!ok)
                        break;
                    removeScope.bind(1, scope.toUtf8());
                    ok = removeScope.step() == SQLITE_DONE;
                    sqlite3_reset(removeScope.stmt);
                }
            }
            // Recount (cheap; rare): keeps the trim budget exact.
            Statement stats(_db, "SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(key AS BLOB))"
                                 " + LENGTH(CAST(json AS BLOB))),0) FROM browse_cache");
            if (ok && stats.step() == SQLITE_ROW) {
                _cacheRows = sqlite3_column_int64(stats.stmt, 0);
                _cacheBytes = sqlite3_column_int64(stats.stmt, 1);
            } else {
                reportError(QStringLiteral("browse cache invalidation failed"));
            }
        }
        break;
    case JobKind::ClearCaches:
        if (_cacheAvailable) {
            if (execSql(_db, "DELETE FROM browse_cache"))
                _cacheRows = _cacheBytes = 0;
            else
                reportError(QStringLiteral("browse cache clear failed"));
        }
        break;
    }
}

} // namespace vb::ytmusic
