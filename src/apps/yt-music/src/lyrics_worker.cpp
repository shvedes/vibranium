#include "lyrics_worker.h"
#include "networkfamily.h"

#include <vb/lyrics/lyrics.h>

#include <QJsonArray>
#include <QJsonDocument>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QUrl>
#include <QUrlQuery>

namespace vb::ytmusic {
namespace {

constexpr qint64 kMaxLyricsBody = 2 * 1024 * 1024; // lrclib search pages are a few KiB
constexpr int kLyricsTimeoutMs = 8000;

QString lyricsBase()
{
    static const QString base = qEnvironmentVariable("VB_YT_MUSIC_LYRICS_BASE",
                                                     QStringLiteral("https://lrclib.net/api/"));
    return base;
}

} // namespace

LyricsWorker::LyricsWorker(QObject *parent) : QObject(parent) {}

LyricsWorker::~LyricsWorker() = default;

void LyricsWorker::fetch(quint64 requestId, const QString &title, const QString &artist,
                         const QString &album, double durationSec, const QNetworkProxy &proxy)
{
    if (title.trimmed().isEmpty()) {
        emit finished(requestId, vb::lyrics::noneJson(QStringLiteral("lrclib")), true);
        return;
    }
    if (!_net)
        _net = new QNetworkAccessManager(this); // owned by, and living on, the worker thread
    if (_familyProxy != proxy) {
        setFamilyProxy(*_net, proxy);
        _familyProxy = proxy;
    }
    QUrlQuery query;
    query.addQueryItem(QStringLiteral("track_name"), title.left(256));
    if (!artist.trimmed().isEmpty())
        query.addQueryItem(QStringLiteral("artist_name"), artist.left(256));
    if (!album.trimmed().isEmpty())
        query.addQueryItem(QStringLiteral("album_name"), album.left(256));
    QUrl url(lyricsBase() + QStringLiteral("search"));
    url.setQuery(query);
    QNetworkRequest request(url);
    // lrclib asks clients to identify themselves; no personal data here.
    request.setRawHeader("User-Agent", "vibranium-yt-music/1.0 (+https://lrclib.net)");
    request.setTransferTimeout(kLyricsTimeoutMs);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    QNetworkReply *reply = _net->get(request);
    auto body = std::make_shared<QByteArray>();
    auto tooLarge = std::make_shared<bool>(false);
    connect(reply, &QNetworkReply::readyRead, this, [reply, body, tooLarge] {
        if (*tooLarge)
            return;
        const QByteArray chunk = reply->readAll();
        if (body->size() + chunk.size() > kMaxLyricsBody) {
            *tooLarge = true;
            reply->abort();
            return;
        }
        body->append(chunk);
    });
    connect(reply, &QNetworkReply::finished, this, [this, reply, body, tooLarge, requestId, durationSec] {
        reply->deleteLater();
        if (reply->error() != QNetworkReply::NoError || *tooLarge) {
            emit finished(requestId, {}, false);
            return;
        }
        body->append(reply->readAll());
        const QJsonDocument doc = QJsonDocument::fromJson(*body);
        if (!doc.isArray()) {
            emit finished(requestId, {}, false);
            return;
        }
        const auto best = vb::lyrics::fromLrcLibPayload(doc.array(), durationSec);
        emit finished(requestId,
                      best ? vb::lyrics::toJson(*best, QStringLiteral("lrclib"))
                           : vb::lyrics::noneJson(QStringLiteral("lrclib")),
                      true);
    });
}

} // namespace vb::ytmusic
