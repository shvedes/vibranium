#include "http.h"

#include <QNetworkCookie>
#include <QNetworkCookieJar>

#include "domain.h"

#include <QDateTime>
#include <QNetworkProxyFactory>
#include <QNetworkProxyQuery>
#include <QNetworkReply>
#include <QScopedValueRollback>
#include <QSslSocket>
#include <QUrl>

#include <memory>

namespace vb::ytmusic {
namespace {

constexpr int kDeadlineMs = 15000;
constexpr int kInactivityMs = 6000;
constexpr int kReservedWaiting = 8;
constexpr int kMaxBackgroundActive = 4;

bool background(HttpPriority prio)
{
    return prio >= HttpPriority::Artwork;
}

int retryDelay(const QByteArray &header)
{
    constexpr qint64 maxDelaySec = 5;
    bool numeric = false;
    const qint64 seconds = header.toLongLong(&numeric);
    if (numeric && seconds >= 0)
        return int(qMin(seconds, maxDelaySec) * 1000);

    const QDateTime date = QDateTime::fromString(QString::fromLatin1(header), Qt::RFC2822Date);
    if (date.isValid())
        return int(qBound(qint64(0), QDateTime::currentDateTimeUtc().msecsTo(date),
                          maxDelaySec * 1000));
    return 600;
}

} // namespace

HttpScheduler::HttpScheduler(QObject *parent) : QObject(parent)
{
    _clock.start();
    _wake.setSingleShot(true);
    _wake.setTimerType(Qt::PreciseTimer);
    connect(&_wake, &QTimer::timeout, this, &HttpScheduler::pump);
    _nam.setTransferTimeout(kInactivityMs);
    // Resolve the system proxy and load the TLS backend once at startup.
    // Otherwise the first request faults libproxy/GIO, OpenSSL and their
    // threads into the owner heap after a presentation show/hide, leaving
    // a one-time hidden step across idle cycles.
    QNetworkProxyFactory::systemProxyForQuery(
        QNetworkProxyQuery(QUrl(QStringLiteral("https://music.youtube.com"))));
    (void)QSslSocket::supportsSsl();
}

HttpScheduler::~HttpScheduler()
{
    for (Op *op : std::as_const(_ops)) {
        releaseReply(op);
        delete op;
    }
}

bool HttpScheduler::setIpFamily(const QString &family)
{
    if (family == _ipFamily)
        return true;
    QNetworkProxy proxy;
    if (family == QLatin1String("ipv4") || family == QLatin1String("ipv6")) {
        FamilyTunnel &tunnel = family == QLatin1String("ipv4") ? _ipv4 : _ipv6;
        if (!tunnel.start())
            return false;
        proxy = tunnel.proxy();
    } else if (family != QLatin1String("automatic")) {
        return false;
    }
    setFamilyProxy(_nam, proxy);
    _familyProxy = proxy;
    _ipFamily = family;
    return true;
}

quint64 HttpScheduler::submit(HttpPriority prio, QString key, QNetworkRequest request,
                              QByteArray body, bool idempotent, Callback cb,
                              qsizetype responseLimit)
{
    const quint64 token = _nextToken++;
    if (Op *op = key.isEmpty() ? nullptr : _byKey.value(key)) {
        if (op->subscribers.size() < kMaxHttpOpSubscribers) {
            if (!op->reply && prio < op->prio)
                op->prio = prio;
            op->subscribers.append({token, std::move(cb)});
            _subscribers.insert(token, op);
            pump();
            return token;
        }
    } else {
        const QUrl url = request.url();
        const bool validUrl = url.isValid() && !url.host().isEmpty()
            && url.userInfo().isEmpty()
            && (url.scheme() == QLatin1String("http") || url.scheme() == QLatin1String("https"));
        if (!validUrl) {
            if (cb)
                cb({.body = {}, .error = QStringLiteral("invalid-url"), .networkError = 0, .sessionUpdates = {}});
            return 0;
        }
        const int queueLimit = background(prio) ? kMaxHttpQueued - kReservedWaiting
                                                : kMaxHttpQueued;
        if (queuedCount() < queueLimit && body.size() <= kMaxHttpQueuedBytes - _queuedBodyBytes) {
            request.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
            request.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
            auto *op = new Op{
                .id = _nextOpId++, .prio = prio, .key = std::move(key),
                .request = std::move(request), .body = std::move(body), .response = {},
                .responseLimit = qBound(qsizetype(1), responseLimit, kMaxHttpResponseBytes),
                .deadline = _clock.elapsed() + kDeadlineMs,
                .idempotent = idempotent, .subscribers = {}};
            op->subscribers.append({token, std::move(cb)});
            _ops.insert(op->id, op);
            _subscribers.insert(token, op);
            if (!op->key.isEmpty())
                _byKey.insert(op->key, op);
            _queuedBodyBytes += op->body.size();
            pump();
            return token;
        }
    }

    if (cb)
        cb({.body = {}, .error = QStringLiteral("queue-full"), .networkError = 0, .sessionUpdates = {}});
    return 0;
}

void HttpScheduler::cancel(quint64 token)
{
    Op *op = _subscribers.take(token);
    if (!op)
        return;

    op->subscribers.removeIf([token](const auto &sub) { return sub.first == token; });
    if (op->subscribers.isEmpty() && _ops.contains(op->id)) {
        finish(op, {});
        pump();
    }
}

HttpScheduler::Op *HttpScheduler::next(qint64 now) const
{
    Op *best = nullptr;
    for (Op *op : _ops) {
        if (op->reply || op->eligibleAt > now)
            continue;
        if ((background(op->prio) && _artworkActive >= kMaxBackgroundActive)
            || (op->prio != HttpPriority::Critical && _noncriticalActive >= kMaxHttpActive - 1))
            continue;
        if (!best || op->prio < best->prio || (op->prio == best->prio && op->id < best->id))
            best = op;
    }
    return best;
}

void HttpScheduler::pump()
{
    if (_pumping)
        return;
    const QScopedValueRollback pumping(_pumping, true);
    const qint64 now = _clock.elapsed();
    const auto ids = _ops.keys();
    for (quint64 id : ids) {
        Op *op = _ops.value(id);
        if (op && op->deadline <= now)
            finish(op, {.body = {}, .error = QStringLiteral("timeout"), .networkError = 0, .sessionUpdates = {}});
    }

    while (_active < kMaxHttpActive) {
        Op *op = next(now);
        if (!op)
            break;
        start(op);
    }

    qint64 nextWake = 0;
    for (const Op *op : std::as_const(_ops)) {
        const qint64 due = op->eligibleAt > now ? qMin(op->eligibleAt, op->deadline) : op->deadline;
        nextWake = nextWake ? qMin(nextWake, due) : due;
    }
    if (nextWake)
        _wake.start(int(qMax(qint64(1), nextWake - _clock.elapsed())));
    else
        _wake.stop();
}

void HttpScheduler::start(Op *op)
{
    ++_active;
    _artworkActive += background(op->prio);
    _noncriticalActive += op->prio != HttpPriority::Critical;
    auto *reply = op->body.isNull() ? _nam.get(op->request) : _nam.post(op->request, op->body);
    op->reply = reply;
    reply->setReadBufferSize(64 * 1024);
    connect(reply, &QNetworkReply::readyRead, this, [this, op] {
        readResponse(op);
        if (op->oversized)
            op->reply->abort();
    });
    connect(reply, &QNetworkReply::finished, this, [this, op] { replyFinished(op); });
}

void HttpScheduler::readResponse(Op *op)
{
    QNetworkReply *reply = op->reply;
    const qint64 available = reply->bytesAvailable();
    if (available > op->responseLimit - op->response.size()) {
        op->oversized = true;
        return;
    }
    if (available > 0) {
        const qsizetype previous = op->response.size();
        op->response.resize(previous + available);
        const qint64 read = reply->read(op->response.data() + previous, available);
        op->response.resize(previous + qMax(qint64(0), read));
    }
}

void HttpScheduler::replyFinished(Op *op)
{
    QNetworkReply *reply = op->reply;
    if (!op->oversized)
        readResponse(op);
    HttpResult result;
    result.httpStatus = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    for (const QNetworkCookie &c : reply->header(QNetworkRequest::SetCookieHeader).value<QList<QNetworkCookie>>()) {
        if (result.sessionUpdates.size() < 32)
            result.sessionUpdates.append({c.name(), c.value()});
    }
    for (const auto &pair : reply->rawHeaderPairs()) {
        if (result.responseHeaders.size() >= 64)
            break;
        result.responseHeaders.append(pair);
    }
    const int status = result.httpStatus;
    const auto error = reply->error();
    result.networkError = int(error);
    const bool deadlineExpired = _clock.elapsed() >= op->deadline;
    if (op->oversized)
        result.error = QStringLiteral("too-large");
    else if (deadlineExpired)
        result.error = QStringLiteral("timeout");
    else if (status >= 300)
        result.error = QStringLiteral("http-%1").arg(status);
    else if (error == QNetworkReply::TimeoutError)
        result.error = QStringLiteral("timeout");
    else if (error != QNetworkReply::NoError)
        result.error = QStringLiteral("network");
    else
        result.ok = true;

    const bool retryable = status == 429 || status >= 500
        || error == QNetworkReply::TimeoutError || error == QNetworkReply::TemporaryNetworkFailureError
        || error == QNetworkReply::RemoteHostClosedError
        || error == QNetworkReply::NetworkSessionFailedError;
    const qint64 retryAt = _clock.elapsed() + retryDelay(reply->rawHeader("Retry-After"));
    if (!result.ok && !deadlineExpired && !op->oversized && retryable && op->idempotent && !op->retried
        && retryAt < op->deadline && queuedCount() < kMaxHttpQueued) {
        releaseReply(op);
        op->response.clear();
        op->retried = true;
        op->eligibleAt = retryAt;
    } else {
        if (result.ok)
            result.body = std::move(op->response);
        finish(op, result);
    }
    pump();
}

void HttpScheduler::releaseReply(Op *op)
{
    auto *reply = op->reply;
    if (!reply)
        return;
    --_active;
    _artworkActive -= background(op->prio);
    _noncriticalActive -= op->prio != HttpPriority::Critical;
    op->reply = nullptr;
    reply->disconnect(this);
    if (!reply->isFinished())
        reply->abort();
    reply->deleteLater();
}

void HttpScheduler::finish(Op *op, const HttpResult &result)
{
    std::unique_ptr<Op> done(op);
    releaseReply(op);
    _ops.remove(op->id);
    _queuedBodyBytes -= op->body.size();
    if (!op->key.isEmpty())
        _byKey.remove(op->key);

    while (!op->subscribers.isEmpty()) {
        auto [token, cb] = op->subscribers.takeFirst();
        _subscribers.remove(token);
        if (cb)
            cb(result);
    }
}

void HttpScheduler::resetSessionState()
{
    // The manager takes ownership of the new jar and deletes the old one.
    _nam.setCookieJar(new QNetworkCookieJar);
}

} // namespace vb::ytmusic
