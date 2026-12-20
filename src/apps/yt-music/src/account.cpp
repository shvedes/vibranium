#include "account.h"

#include <QDateTime>

#include <QCryptographicHash>
#include <QJsonArray>
#include <QJsonValue>
#include <QSet>
#include <QStringList>

namespace vb::ytmusic {
namespace {

constexpr qsizetype kMaxCookieBytes = 16 * 1024;
// Probe responses nest renderers a few levels deep; the cap only
// guards against pathological input, it never changes a real verdict.
constexpr int kMaxProbeDepth = 64;

std::optional<QByteArray> cookieValue(const QByteArray &header, const char *name)
{
    const qsizetype start = header.indexOf(QLatin1String(name));
    if (start < 0)
        return std::nullopt;
    qsizetype end = header.indexOf(';', start);
    if (end < 0)
        end = header.size();
    const qsizetype valueStart = start + qsizetype(qstrlen(name));
    QByteArray value = header.mid(valueStart, end - valueStart);
    while (!value.isEmpty() && value.front() == ' ')
        value.remove(0, 1);
    while (!value.isEmpty() && value.back() == ' ')
        value.chop(1);
    return value;
}

bool hasSignedInShelf(const QJsonValue &value, int depth)
{
    if (depth > kMaxProbeDepth)
        return false;
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        const QJsonValue shelf = object.value(QStringLiteral("musicPlaylistShelfRenderer"));
        if (shelf.isObject()) {
            const QJsonObject renderer = shelf.toObject();
            if (!renderer.value(QStringLiteral("contents")).toArray().isEmpty()
                || !renderer.value(QStringLiteral("items")).toArray().isEmpty())
                return true;
        }
        for (auto it = object.begin(); it != object.end(); ++it) {
            if (hasSignedInShelf(it.value(), depth + 1))
                return true;
        }
    } else if (value.isArray()) {
        for (const QJsonValue &item : value.toArray()) {
            if (hasSignedInShelf(item, depth + 1))
                return true;
        }
    }
    return false;
}

bool hasLoggedInFlag(const QJsonValue &value, int depth, const char *flag)
{
    if (depth > kMaxProbeDepth)
        return false;
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        const QJsonValue loggedIn = object.value(QStringLiteral("logged_in"));
        if (loggedIn.isString() && loggedIn.toString() == QLatin1String(flag))
            return true;
        // Service-tracking shape: {key: "logged_in", value: "…"}.
        if (object.value(QStringLiteral("key")).toString() == QLatin1String("logged_in")
            && object.value(QStringLiteral("value")).toString() == QLatin1String(flag))
            return true;
        for (auto it = object.begin(); it != object.end(); ++it) {
            if (hasLoggedInFlag(it.value(), depth + 1, flag))
                return true;
        }
    } else if (value.isArray()) {
        for (const QJsonValue &item : value.toArray()) {
            if (hasLoggedInFlag(item, depth + 1, flag))
                return true;
        }
    }
    return false;
}

bool hasLoggedOutSignal(const QJsonValue &value, int depth)
{
    if (depth > kMaxProbeDepth)
        return false;
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        if (object.contains(QStringLiteral("signInEndpoint")))
            return true;
        for (auto it = object.begin(); it != object.end(); ++it) {
            if (hasLoggedOutSignal(it.value(), depth + 1))
                return true;
        }
    } else if (value.isArray()) {
        for (const QJsonValue &item : value.toArray()) {
            if (hasLoggedOutSignal(item, depth + 1))
                return true;
        }
    }
    return false;
}

std::shared_ptr<const AccountSession> makeSession(const ParsedCookie &parsed, quint64 generation)
{
    auto session = std::make_shared<AccountSession>();
    session->cookie = parsed.cookie;
    session->sapisid = parsed.sapisid;
    session->sapisid3p = parsed.sapisid3p;
    // Namespace by whichever SAPISID flavour identified the account.
    session->accountHash =
        accountHashFor(!parsed.sapisid.isEmpty() ? parsed.sapisid : parsed.sapisid3p);
    session->generation = generation;
    return session;
}

} // namespace

std::optional<ParsedCookie> parseCookieHeader(const QString &raw)
{
    if (raw.contains(QLatin1Char('\r')) || raw.contains(QLatin1Char('\n')))
        return std::nullopt;

    const QByteArray header = raw.toUtf8();
    if (header.size() > kMaxCookieBytes)
        return std::nullopt;

    const bool hasSapisid = header.contains("SAPISID=");
    const bool hasSapisid3p = header.contains("__Secure-3PAPISID=");
    if (!hasSapisid && !hasSapisid3p)
        return std::nullopt;

    ParsedCookie parsed;
    parsed.cookie = header;
    if (hasSapisid)
        parsed.sapisid = cookieValue(header, "SAPISID=").value_or(QByteArray());
    if (hasSapisid3p)
        parsed.sapisid3p = cookieValue(header, "__Secure-3PAPISID=").value_or(QByteArray());
    if (parsed.sapisid.isEmpty() && parsed.sapisid3p.isEmpty())
        return std::nullopt;
    return parsed;
}

QString sapisidHashHex(qint64 ts, const QByteArray &sapisid, const QString &origin)
{
    const QByteArray payload =
        QByteArray::number(ts) + ' ' + sapisid + ' ' + origin.toUtf8();
    return QString::fromLatin1(
        QCryptographicHash::hash(payload, QCryptographicHash::Sha1).toHex());
}

QString authorizationHeader(qint64 ts, const QByteArray &sapisid, const QString &origin)
{
    return QStringLiteral("SAPISIDHASH %1_%2").arg(ts).arg(sapisidHashHex(ts, sapisid, origin));
}

QString accountHashFor(const QByteArray &sapisid)
{
    return QString::fromLatin1(
        QCryptographicHash::hash(sapisid, QCryptographicHash::Sha1).toHex().left(16));
}

QList<QPair<QByteArray, QByteArray>> signingHeaders(const AccountSession &session, qint64 ts,
                                                    const QString &origin)
{
    QList<QPair<QByteArray, QByteArray>> headers;
    headers.append({QByteArrayLiteral("Cookie"), session.cookie});
    const QByteArray signingValue =
        !session.sapisid.isEmpty() ? session.sapisid : session.sapisid3p;
    if (!signingValue.isEmpty())
        headers.append({QByteArrayLiteral("Authorization"),
                        authorizationHeader(ts, signingValue, origin).toUtf8()});
    headers.append({QByteArrayLiteral("X-Goog-AuthUser"), QByteArrayLiteral("0")});
    headers.append({QByteArrayLiteral("X-Origin"), origin.toUtf8()});
    return headers;
}

SessionProbe classifySessionProbe(const QJsonObject &browseResponse)
{
    const QJsonValue root(browseResponse);
    if (hasSignedInShelf(root, 0))
        return SessionProbe::SignedIn;
    if (hasLoggedInFlag(root, 0, "0") || hasLoggedOutSignal(root, 0))
        return SessionProbe::SignedOut;
    // The response's own logged_in flag is authoritative for this
    // (signed, per-account) probe request: "1" means Google served
    // it as signed in even when the liked shelf renders empty (an
    // emptyState shelf with no contents array). Explicit signed-out
    // signals above win over a stray "1" in contradictory shapes.
    if (hasLoggedInFlag(root, 0, "1"))
        return SessionProbe::SignedIn;
    return SessionProbe::Unknown;
}

namespace {

void collectHints(const QJsonValue &value, int depth, SessionProbeHints &hints, QSet<QString> &shelfKeys)
{
    if (depth > kMaxProbeDepth)
        return;
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        const QJsonValue shelf = object.value(QStringLiteral("musicPlaylistShelfRenderer"));
        if (shelf.isObject()) {
            const QJsonObject renderer = shelf.toObject();
            ++hints.shelfCount;
            for (auto it = renderer.begin(); it != renderer.end(); ++it) {
                shelfKeys.insert(it.key());
                if (it.value().isArray())
                    hints.shelfMaxArray = qMax(hints.shelfMaxArray, it.value().toArray().size());
            }
        }
        const QString loggedIn = object.value(QStringLiteral("logged_in")).toString();
        if (loggedIn == QLatin1String("1"))
            hints.loggedIn1 = true;
        else if (loggedIn == QLatin1String("0"))
            hints.loggedIn0 = true;
        if (object.value(QStringLiteral("key")).toString() == QLatin1String("logged_in")) {
            const QString pairValue = object.value(QStringLiteral("value")).toString();
            if (pairValue == QLatin1String("1"))
                hints.loggedIn1 = true;
            else if (pairValue == QLatin1String("0"))
                hints.loggedIn0 = true;
        }
        if (object.contains(QStringLiteral("signInEndpoint")))
            hints.signInEndpoint = true;
        if (!object.value(QStringLiteral("visitorData")).toString().isEmpty())
            hints.visitorData = true;
        for (auto it = object.begin(); it != object.end(); ++it)
            collectHints(it.value(), depth + 1, hints, shelfKeys);
    } else if (value.isArray()) {
        for (const QJsonValue &item : value.toArray())
            collectHints(item, depth + 1, hints, shelfKeys);
    }
}

} // namespace

SessionProbeHints probeHints(const QJsonObject &browseResponse)
{
    SessionProbeHints hints;
    QSet<QString> shelfKeys;
    collectHints(QJsonValue(browseResponse), 0, hints, shelfKeys);
    QStringList keys(shelfKeys.begin(), shelfKeys.end());
    keys.sort();
    hints.shelfKeys = keys.join(QLatin1Char(',')).left(256);
    return hints;
}

AccountManager::AccountManager(QObject *parent) : QObject(parent) {}

bool AccountManager::signIn(const QString &rawCookie, QString *errorCode)
{
    const std::optional<ParsedCookie> parsed = parseCookieHeader(rawCookie);
    if (!parsed.has_value()) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("invalid-cookie");
        return false;
    }
    if (errorCode != nullptr)
        errorCode->clear();

    _session = makeSession(*parsed, ++_generation);
    _state = State::Verifying;
    _reason.clear();
    _signedInSinceMs = QDateTime::currentMSecsSinceEpoch();
    if (_secrets.available())
        (void)_secrets.store(_session->cookie);
    emit sessionChanged();
    return true;
}

void AccountManager::setVerification(SessionProbe probe)
{
    if (!_session)
        return;

    switch (probe) {
    case SessionProbe::SignedIn:
        if (_state != State::SignedIn) {
            _state = State::SignedIn;
            _reason.clear();
            emit sessionChanged();
        }
        break;
    case SessionProbe::SignedOut: {
        _state = State::Invalid;
        _reason = QStringLiteral("signed-out");
        auto invalidated = std::make_shared<AccountSession>(*_session);
        invalidated->generation = ++_generation;
        _session = invalidated;
        emit sessionChanged();
        break;
    }
    case SessionProbe::Unknown:
        // No verdict. While Verifying, record why the episode has not
        // concluded yet (the service retries, then failVerification);
        // while SignedIn a transient unknown changes nothing.
        if (_state == State::Verifying)
            _reason = QStringLiteral("verification-unknown");
        break;
    }
}

void AccountManager::failVerification(const QString &reason)
{
    if (!_session || _state != State::Verifying)
        return;
    _state = State::Invalid;
    _reason = reason.isEmpty() ? QStringLiteral("verification-failed") : reason;
    auto invalidated = std::make_shared<AccountSession>(*_session);
    invalidated->generation = ++_generation;
    _session = invalidated;
    emit sessionChanged();
}

void AccountManager::signOut()
{
    _session.reset();
    ++_generation;
    _state = State::SignedOut;
    _reason.clear();
    _secrets.erase();
    emit sessionChanged();
}

AccountManager::State AccountManager::state() const
{
    return _state;
}

QString AccountManager::stateName() const
{
    switch (_state) {
    case State::SignedOut:
        return QStringLiteral("signedOut");
    case State::Verifying:
        return QStringLiteral("verifying");
    case State::SignedIn:
        return QStringLiteral("signedIn");
    case State::Invalid:
        return QStringLiteral("invalid");
    }
    return QStringLiteral("signedOut");
}

std::shared_ptr<const AccountSession> AccountManager::session() const
{
    return _session;
}

bool AccountManager::persistenceIsSessionOnly() const
{
    return !_secrets.available();
}

void AccountManager::loadPersisted()
{
    const std::optional<QByteArray> stored = _secrets.load();
    if (!stored.has_value())
        return;

    const std::optional<ParsedCookie> parsed =
        parseCookieHeader(QString::fromUtf8(*stored));
    if (!parsed.has_value()) {
        // A stored value that no longer parses will never become
        // valid; drop it instead of retrying it on every start.
        _secrets.erase();
        return;
    }

    _session = makeSession(*parsed, ++_generation);
    _state = State::Verifying;
    _reason.clear();
    _signedInSinceMs = QDateTime::currentMSecsSinceEpoch();
    emit sessionChanged();
}

int AccountManager::mergeSessionUpdates(const QList<QPair<QByteArray, QByteArray>> &updates)
{
    if (!_session || _state == State::Invalid || updates.isEmpty())
        return 0;
    // Parse "a=b; c=d" preserving order.
    QList<QPair<QByteArray, QByteArray>> pairs;
    for (const QByteArray &part : _session->cookie.split(';')) {
        const QByteArray trimmed = part.trimmed();
        const qsizetype eq = trimmed.indexOf('=');
        if (eq > 0)
            pairs.append({trimmed.left(eq), trimmed.mid(eq + 1)});
    }
    const auto validValue = [](const QByteArray &v) {
        if (v.isEmpty() || v.size() > 4096)
            return false;
        for (const char c : v) {
            if (c <= ' ' || c == ';' || c == ',' || c == '"' || c == '\\' || c == 0x7f)
                return false;
        }
        return true;
    };
    int changed = 0;
    QByteArray sapisid = _session->sapisid;
    QByteArray sapisid3p = _session->sapisid3p;
    for (const auto &[name, value] : updates) {
        if (!validValue(value))
            continue;
        for (auto &pair : pairs) {
            if (pair.first != name || pair.second == value)
                continue;
            pair.second = value;
            ++changed;
            if (name == "SAPISID")
                sapisid = value;
            else if (name == "__Secure-3PAPISID")
                sapisid3p = value;
        }
    }
    if (changed == 0)
        return 0;
    QByteArray cookie;
    for (const auto &pair : std::as_const(pairs)) {
        if (!cookie.isEmpty())
            cookie += "; ";
        cookie += pair.first + '=' + pair.second;
    }
    if (cookie.size() > kMaxCookieBytes)
        return 0;
    // Same generation and account namespace: this is the same sign-in.
    auto refreshed = std::make_shared<AccountSession>(*_session);
    refreshed->cookie = cookie;
    refreshed->sapisid = sapisid;
    refreshed->sapisid3p = sapisid3p;
    _session = refreshed;
    ++_refreshes;
    _lastRefreshMs = QDateTime::currentMSecsSinceEpoch();
    if (_secrets.available())
        (void)_secrets.store(_session->cookie);
    emit sessionRefreshed();
    return changed;
}

SessionRotator::SessionRotator(AccountManager *account, HttpScheduler *http, QObject *parent)
    : QObject(parent), _account(account), _http(http)
{
    _timer.setSingleShot(true);
    connect(&_timer, &QTimer::timeout, this, &SessionRotator::rotate);
}

void SessionRotator::sessionChanged()
{
    const auto session = _account->session();
    if (!session || _account->state() == AccountManager::State::Invalid) {
        _timer.stop();
        _failures = 0;
        return;
    }
    // A fresh or restored session is renewed promptly (a keyring copy is
    // likely stale), then on the regular cadence.
    if (!_timer.isActive() && _inFlight == 0)
        scheduleNext(5000);
}

void SessionRotator::scheduleNext(qint64 delayMs)
{
    _timer.start(int(qBound<qint64>(1000, delayMs, kMaxBackoffMs)));
}

void SessionRotator::rescue(std::function<void(bool)> done)
{
    _waiters.append(std::move(done));
    if (_inFlight == 0)
        rotate();
}

void SessionRotator::rotate()
{
    const auto session = _account->session();
    if (!session || !session->cookie.contains("__Secure-1PSID=")) {
        // Not a renewable Google session (no primary session id): nothing
        // to do; report "not renewed" to any waiter.
        _lastResult = QStringLiteral("not-renewable");
        const auto waiters = std::exchange(_waiters, {});
        for (const auto &w : waiters)
            w(false);
        return;
    }
    static const QString base = qEnvironmentVariable("VB_YT_MUSIC_ACCOUNTS_BASE",
                                                     QStringLiteral("https://accounts.google.com"));
    QNetworkRequest req(QUrl(base + QStringLiteral("/RotateCookies")));
    req.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    req.setRawHeader("Origin", "https://accounts.google.com");
    req.setRawHeader("User-Agent", "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0");
    req.setRawHeader("Cookie", session->cookie);
    isolateSignedRequest(req);
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    ++_attempts;
    _lastAttemptMs = QDateTime::currentMSecsSinceEpoch();
    // The body is the fixed payload browsers send.
    _inFlight = _http->submit(HttpPriority::Speculative, QStringLiteral("rotate-session:") + session->accountHash, req,
                              QByteArrayLiteral("[000,\"-0000000000000000000\"]"), false,
                              [this](const HttpResult &result) { finished(result); });
}

void SessionRotator::finished(const HttpResult &result)
{
    _inFlight = 0;
    const int changed = result.ok ? _account->mergeSessionUpdates(result.sessionUpdates) : 0;
    bool healthy = result.ok;
    if (result.ok) {
        _lastResult = changed > 0 ? QStringLiteral("renewed") : QStringLiteral("unchanged");
        if (changed > 0) {
            ++_renewals;
            _lastRenewalMs = QDateTime::currentMSecsSinceEpoch();
        }
        _failures = 0;
    } else {
        _lastResult = result.httpStatus > 0 ? QStringLiteral("http-%1").arg(result.httpStatus) : QStringLiteral("network");
        ++_failures;
    }
    const auto waiters = std::exchange(_waiters, {});
    for (const auto &w : waiters)
        w(changed > 0);
    if (!_account->session() || _account->state() == AccountManager::State::Invalid)
        return;
    const qint64 backoff = healthy ? kIntervalMs : (kIntervalMs << qMin(_failures, 6));
    scheduleNext(backoff);
}

QJsonObject SessionRotator::diagnostics() const
{
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    return {{QStringLiteral("attempts"), double(_attempts)},
            {QStringLiteral("renewals"), double(_renewals)},
            {QStringLiteral("consecutiveFailures"), _failures},
            {QStringLiteral("lastResult"), _lastResult},
            {QStringLiteral("lastAttemptAgoSec"), _lastAttemptMs > 0 ? double(now - _lastAttemptMs) / 1000.0 : -1.0},
            {QStringLiteral("lastRenewalAgoSec"), _lastRenewalMs > 0 ? double(now - _lastRenewalMs) / 1000.0 : -1.0},
            {QStringLiteral("nextInSec"), _timer.isActive() ? double(_timer.remainingTime()) / 1000.0 : -1.0}};
}

void isolateSignedRequest(QNetworkRequest &request)
{
    request.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
    request.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
}

} // namespace vb::ytmusic
