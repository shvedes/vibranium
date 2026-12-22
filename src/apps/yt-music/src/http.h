#pragma once

// Main-thread HTTP scheduling, with independent subscriber lifetimes.

#include <QElapsedTimer>
#include <QNetworkAccessManager>
#include <QTimer>

#include <functional>

#include "networkfamily.h"

namespace vb::ytmusic {

enum class HttpPriority { Critical, User, Visible, Artwork, Speculative };

struct HttpResult {
    bool ok = false;
    int httpStatus = 0;
    QByteArray body;
    QString error;
    // QNetworkReply::NetworkError of the final attempt (0 = none), so
    // consumers can classify transport failures (DNS, TLS) beyond the
    // coarse `error` string without inspecting reply objects.
    int networkError = 0;
    // Session state the server asked the client to update (Set-Cookie
    // name/value pairs), passed upward untouched. Only the account
    // manager interprets them; see account.cpp.
    QList<QPair<QByteArray, QByteArray>> sessionUpdates;
    // Response headers (name/value pairs, bounded count), for the
    // resumable-upload handshake whose target URL travels in a
    // response header (X-Goog-Upload-URL).
    QList<QPair<QByteArray, QByteArray>> responseHeaders;
};

class HttpScheduler : public QObject {
    Q_OBJECT
public:
    explicit HttpScheduler(QObject *parent = nullptr);
    ~HttpScheduler() override;

    using Callback = std::function<void(const HttpResult &)>;
    // Forgets every cookie the servers set during this session (a fresh,
    // empty jar). Part of the anonymous-session reset (provider.cpp).
    void resetSessionState();
    bool setIpFamily(const QString &family);
    QString ipFamily() const { return _ipFamily; }
    QNetworkProxy familyProxy() const { return _familyProxy; }
    // Returns a cancellation token, or zero when admission fails synchronously.
    // A null body selects GET. An empty, non-null body sends a zero-byte POST.
    quint64 submit(HttpPriority prio, QString key, QNetworkRequest request,
                   QByteArray body, bool idempotent, Callback cb,
                   qsizetype responseLimit = 4 * 1024 * 1024);
    void cancel(quint64 token);
    // Shared with media streams (mediahttp.h); they set their own
    // per-request policy (timeouts, cookies, HTTP/1.1).
    QNetworkAccessManager &network() { return _nam; }
    int activeCount() const { return _active; }
    int queuedCount() const { return int(_ops.size()) - _active; }
    qsizetype queuedBodyBytes() const { return _queuedBodyBytes; }

private:
    struct Op {
        quint64 id;
        HttpPriority prio;
        QString key;
        QNetworkRequest request;
        QByteArray body;
        QByteArray response;
        qsizetype responseLimit;
        qint64 deadline;
        qint64 eligibleAt = 0;
        bool idempotent;
        bool retried = false;
        bool oversized = false;
        QNetworkReply *reply = nullptr;
        QList<QPair<quint64, Callback>> subscribers;
    };

    Op *next(qint64 now) const;
    void pump();
    void start(Op *op);
    void readResponse(Op *op);
    void replyFinished(Op *op);
    void releaseReply(Op *op);
    void finish(Op *op, const HttpResult &result);

    FamilyTunnel _ipv4{QAbstractSocket::IPv4Protocol};
    FamilyTunnel _ipv6{QAbstractSocket::IPv6Protocol};
    QNetworkProxy _familyProxy;
    QString _ipFamily = QStringLiteral("automatic");
    QNetworkAccessManager _nam;
    QElapsedTimer _clock;
    QTimer _wake;
    QHash<quint64, Op *> _ops;
    QHash<QString, Op *> _byKey;
    QHash<quint64, Op *> _subscribers;
    qsizetype _queuedBodyBytes = 0;
    int _active = 0;
    int _artworkActive = 0;
    int _noncriticalActive = 0;
    quint64 _nextToken = 1;
    quint64 _nextOpId = 1;
    bool _pumping = false;
};

} // namespace vb::ytmusic
