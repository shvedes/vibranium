#pragma once

// Internal helpers shared by the Service command translation units.
// The command groups below are private Service methods; they are members of
// Service and therefore share its authoritative state and pending ledger,
// with a single IPC reply path in Service::handle.

#include <vb/ipc/reply.h>

#include "domain.h"

#include <QCryptographicHash>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QSet>
#include <QString>
#include <QUrl>

namespace vb::ytmusic::detail {

constexpr qint64 kMaxJsonId = 9007199254740991LL;
// Session-verification episode bounds (see Service::beginVerifyEpisode):
// at most this many probe launches per sign-in/restore and this long
// between Unknown verdicts.
constexpr int kMaxVerifyAttempts = 3;
constexpr int kVerifyRetryDelayMs = 1000;

inline quint64 jsonU64(const QJsonValue &v)
{
    if (v.isString()) {
        bool ok = false;
        const quint64 parsed = v.toString().toULongLong(&ok);
        return ok && parsed <= kMaxJsonId ? parsed : 0;
    }
    const qint64 parsed = v.toInteger(-1);
    return parsed >= 0 && parsed <= kMaxJsonId ? parsed : 0;
}

inline int jsonIndex(const QJsonValue &v, int fallback = 0)
{
    return v.toInt(fallback);
}

inline QString pendingKey(const QString &clientId, const QJsonValue &id)
{
    return clientId + (id.isString() ? QStringLiteral("/s/") : QStringLiteral("/n/"))
        + (id.isString() ? id.toString() : QString::number(id.toInteger()));
}

inline QString clientReplaceKey(const QString &clientId, const QString &replaceKey)
{
    return clientId + QLatin1Char('/') + replaceKey;
}

// Track cache budget default when the setting is unset: 1024 MiB, or
// VB_YT_MUSIC_TRACK_CACHE_MIB (test seam: the driver turns the cache off
// for sections that measure network recovery request-by-request).
inline int defaultTrackCacheMiB()
{
    bool ok = false;
    const int env = qEnvironmentVariableIntValue("VB_YT_MUSIC_TRACK_CACHE_MIB", &ok);
    return ok ? qBound(0, env, 16384) : 1024;
}

inline bool localFixtureAllowed(const QUrl &url)
{
    if (!url.host().isEmpty() || !url.query().isEmpty() || !url.fragment().isEmpty())
        return false;
    const QFileInfo file(url.toLocalFile());
    if (!file.isAbsolute() || !file.isFile())
        return false;
    if (qEnvironmentVariable("VB_YT_MUSIC_ALLOW_LOCAL_FILES") == QLatin1String("1"))
        return true;
    const QString fixture = qEnvironmentVariable("VB_YT_MUSIC_FIXTURE_MEDIA_DIR");
    const QString dir = fixture.isEmpty() ? QString{} : QFileInfo(fixture).canonicalFilePath();
    return !dir.isEmpty() && dir != QLatin1String("/")
        && file.canonicalFilePath().startsWith(dir + QLatin1Char('/'));
}

// Cache identity of a browse read: every BrowseRequest field that can
// change the result, plus the provider mode and account namespace (so an
// account's private pages can never be served to another identity).
inline QString browseCacheKey(const QString &mode, const QString &account, const BrowseRequest &r)
{
    const QByteArray tuple = QJsonDocument(QJsonArray{
        // Version the parsed page data so cached pages pick up parser changes.
        QStringLiteral("browse-v10"), mode, account, r.kind, r.id, r.query, r.continuation,
        r.kind == QLatin1String("search") ? r.searchType : QString(), r.params
    }).toJson(QJsonDocument::Compact);
    return QString::fromLatin1(QCryptographicHash::hash(tuple, QCryptographicHash::Sha256).toHex());
}

// Continuation-independent identity of a browse: the cache key the
// first-page request would have. Entries of every page of one
// browse carry it as their store scope, so invalidating a scope
// drops the whole paginated browse, not just page one.
inline QString browseScopeKey(const QString &mode, const QString &account, const BrowseRequest &r)
{
    BrowseRequest first = r;
    first.continuation = QString();
    return browseCacheKey(mode, account, first);
}

inline vb::ipc::Reply okReply(QJsonObject result = {})
{
    return vb::ipc::Reply::ok(std::move(result));
}

inline vb::ipc::Reply failReply(const QString &code, const QString &message)
{
    return vb::ipc::Reply::fail(code, message);
}

} // namespace vb::ytmusic::detail
