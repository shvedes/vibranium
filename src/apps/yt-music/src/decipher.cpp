#include "decipher.h"

#include "account.h"
#include "innertube.h"
#include "innertube_client.h"

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QNetworkRequest>
#include <QPointer>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QTemporaryFile>
#include <QUrl>

#include <algorithm>
#include <utility>

namespace vb::ytmusic {
namespace {

constexpr qsizetype kMaxPlayerJsBytes = 6 * 1024 * 1024;
constexpr qsizetype kMaxSolverOutputBytes = 256 * 1024;
constexpr int kSolverTimeoutMs = 10000;

ProviderError unsupported(const QString &message)
{
    return ProviderError::make(QStringLiteral("provider-integration-unsupported"), message,
                               QStringLiteral("track"), false);
}

ProviderError solverFailed()
{
    return unsupported(QStringLiteral("YouTube's player code could not be evaluated for signed playback."));
}

} // namespace

FormatDecipher::FormatDecipher(HttpScheduler *http, QObject *parent)
    : QObject(parent), _http(http)
{
    _proc = new QProcess(this);
    _proc->setProcessChannelMode(QProcess::SeparateChannels);
    _timer = new QTimer(this);
    _timer->setSingleShot(true);
    connect(_proc, &QProcess::finished, this, [this](int exitCode, QProcess::ExitStatus status) {
        onProcessFinished(exitCode, status);
    });
    connect(_proc, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        onProcessError(error);
    });
    connect(_proc, &QProcess::started, this, [this] {
        _proc->write(_processInput);
        _proc->closeWriteChannel();
        _processInput.clear();
    });
    connect(_timer, &QTimer::timeout, this, [this] { onTimeout(); });
}

FormatDecipher::~FormatDecipher()
{
    _timer->stop();
    if (_proc->state() != QProcess::NotRunning) {
        _proc->kill();
        _proc->waitForFinished(200);
    }
}

QString FormatDecipher::runtimeExecutable() const
{
    const QString configured = qEnvironmentVariable("VB_YT_MUSIC_JS_RUNTIME");
    if (!configured.isEmpty())
        return configured;
    const QString deno = QStandardPaths::findExecutable(QStringLiteral("deno"));
    if (!deno.isEmpty())
        return deno;
    return QStandardPaths::findExecutable(QStringLiteral("node"));
}

QJsonObject FormatDecipher::diagnostics() const
{
    return {{QStringLiteral("jsEngine"),
             runtimeExecutable().isEmpty() ? QStringLiteral("off") : QStringLiteral("external")},
            {QStringLiteral("decipherOk"), double(_decipherOk)},
            {QStringLiteral("decipherFailed"), double(_decipherFailed)}};
}

void FormatDecipher::playerInfo(std::function<void(int, const ProviderError &)> done)
{
    if (runtimeExecutable().isEmpty()) {
        done(0, unsupported(QStringLiteral("No JavaScript runtime is available for signed playback.")));
        return;
    }
    if (!_playerJs.isEmpty()) {
        done(_signatureTimestamp, {});
        return;
    }
    _infoWaiters.append({std::move(done)});
    pump();
}

quint64 FormatDecipher::decipher(const QString &signatureCipherS, const QString &nChallenge,
                                 std::function<void(const DecipherResult &)> done)
{
    if (signatureCipherS.isEmpty() && nChallenge.isEmpty()) {
        DecipherResult result;
        result.ok = true;
        done(result);
        return 0;
    }
    if (signatureCipherS.size() > 1024 || nChallenge.size() > 1024) {
        DecipherResult result;
        result.error = solverFailed();
        ++_decipherFailed;
        done(result);
        return 0;
    }
    Job job;
    job.id = ++_nextJob;
    job.signature = signatureCipherS;
    job.n = nChallenge;
    job.done = std::move(done);
    const quint64 id = job.id;
    _queue.append(std::move(job));
    pump();
    if ((_activeJob && _activeJob->id == id)
        || std::any_of(_queue.cbegin(), _queue.cend(), [id](const Job &queued) { return queued.id == id; }))
        return id;
    return 0;
}

void FormatDecipher::cancel(quint64 jobId)
{
    if (_activeJob && _activeJob->id == jobId) {
        _activeJob->cancelled = true;
        if (_proc->state() != QProcess::NotRunning)
            _proc->kill();
        else {
            _activeJob.reset();
            pump();
        }
        return;
    }
    for (int i = 0; i < _queue.size(); ++i) {
        if (_queue.at(i).id == jobId) {
            _queue.removeAt(i);
            return;
        }
    }
}

void FormatDecipher::pump()
{
    if (_playerJs.isEmpty()) {
        if (_fetching)
            return;
        if (!_infoWaiters.isEmpty() || !_queue.isEmpty()) {
            if (runtimeExecutable().isEmpty()) {
                failAll(unsupported(QStringLiteral("No JavaScript runtime is available for signed playback.")));
                return;
            }
            startFetch();
        }
        return;
    }
    if (!_infoWaiters.isEmpty()) {
        const auto waiters = std::exchange(_infoWaiters, {});
        for (const InfoWaiter &waiter : waiters)
            waiter.done(_signatureTimestamp, {});
    }
    if (!_activeJob && !_fetching && !_queue.isEmpty())
        startNextJob();
}

void FormatDecipher::startFetch()
{
    _fetching = true;
    QString base = innertube::tvConfigBase();
    while (base.endsWith(QLatin1Char('/')))
        base.chop(1);
    const QNetworkRequest request = [&] {
        QNetworkRequest req(QUrl(base + QStringLiteral("/tv")));
        req.setMaximumRedirectsAllowed(5);
        req.setAttribute(QNetworkRequest::RedirectPolicyAttribute,
                         QNetworkRequest::SameOriginRedirectPolicy);
        const auto profile = innertube::signedPlaybackProfile();
        req.setRawHeader("User-Agent", profile.userAgent.toUtf8());
        isolateSignedRequest(req);
        return req;
    }();
    const QPointer<FormatDecipher> self(this);
    _http->submit(HttpPriority::User, QStringLiteral("decipher-tv-config"), request, QByteArray(), true,
        [self, base](const HttpResult &result) {
            if (!self)
                return;
            if (!result.ok) {
                self->fetchFailed(innertube::classifyTransport(result.error, result.httpStatus,
                                                               result.networkError));
                return;
            }
            const QString html = QString::fromUtf8(result.body);
            static const QRegularExpression jsUrl(
                QStringLiteral("\"(?:jsUrl|PLAYER_JS_URL)\"\\s*:\\s*\"([^\"]+)\""));
            const QRegularExpressionMatch match = jsUrl.match(html);
            QString path = match.hasMatch() ? match.captured(1) : QString();
            if (path.isEmpty()) {
                self->fetchFailed(innertube::incompatibleResponse());
                return;
            }
            const QString urlPath = QUrl(path).path();
            static const QRegularExpression playerId(
                QStringLiteral("^/s/player/([0-9a-fA-F]{8})/"));
            const QRegularExpressionMatch idMatch = playerId.match(urlPath);
            if (!idMatch.hasMatch()) {
                self->fetchFailed(innertube::incompatibleResponse());
                return;
            }
            self->fetchPlayerJs(base, idMatch.captured(1));
        }, 1024 * 1024);
}

void FormatDecipher::fetchPlayerJs(const QString &base, const QString &playerId)
{
    _fetching = true;
    const QString url = base + QStringLiteral("/s/player/") + playerId
        + QStringLiteral("/tv-player-ias-tcl.vflset/tv-player-ias-tcl.js");
    QNetworkRequest request{QUrl(url)};
    request.setMaximumRedirectsAllowed(5);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute,
                         QNetworkRequest::SameOriginRedirectPolicy);
    const auto profile = innertube::signedPlaybackProfile();
    request.setRawHeader("User-Agent", profile.userAgent.toUtf8());
    isolateSignedRequest(request);
    const QPointer<FormatDecipher> self(this);
    _http->submit(HttpPriority::User, QStringLiteral("decipher-player:") + playerId, request,
                  QByteArray(), true,
        [self](const HttpResult &result) {
            if (!self)
                return;
            if (!result.ok) {
                self->fetchFailed(innertube::classifyTransport(result.error, result.httpStatus,
                                                               result.networkError));
                return;
            }
            if (result.body.size() > kMaxPlayerJsBytes) {
                self->fetchFailed(innertube::incompatibleResponse());
                return;
            }
            const QString js = QString::fromUtf8(result.body);
            static const QRegularExpression sts(
                QStringLiteral("(?:signatureTimestamp|sts)\\s*[:=]\\s*[\"']?(\\d{8})\\b"));
            const QRegularExpressionMatch match = sts.match(js);
            if (!match.hasMatch()) {
                self->fetchFailed(innertube::incompatibleResponse());
                return;
            }
            self->fetchSucceeded(result.body, match.captured(1).toInt());
        }, kMaxPlayerJsBytes);
}

void FormatDecipher::fetchSucceeded(const QByteArray &playerJs, int signatureTimestamp)
{
    _playerJs = QString::fromUtf8(playerJs);
    _signatureTimestamp = signatureTimestamp;
    _playerFetchedAtMs = QDateTime::currentMSecsSinceEpoch();
    _fetching = false;
    pump();
}

void FormatDecipher::fetchFailed(const ProviderError &error)
{
    _fetching = false;
    _playerJs.clear();
    _signatureTimestamp = 0;
    failAll(error);
}

void FormatDecipher::failAll(const ProviderError &error)
{
    _fetching = false;
    const auto waiters = std::exchange(_infoWaiters, {});
    const auto jobs = std::exchange(_queue, {});
    for (const InfoWaiter &waiter : waiters)
        waiter.done(0, error);
    for (const Job &job : jobs) {
        DecipherResult result;
        result.error = error;
        ++_decipherFailed;
        job.done(result);
    }
}

bool FormatDecipher::ensureScriptFile()
{
    if (_scriptFile)
        return true;
    QFile resource(QStringLiteral(":/decipher/decipher_solver.js"));
    if (!resource.open(QIODevice::ReadOnly))
        return false;
    auto file = std::make_unique<QTemporaryFile>(QDir::tempPath()
                                                  + QStringLiteral("/vb-yt-solver-XXXXXX.js"));
    if (!file->open())
        return false;
    const QByteArray script = resource.readAll();
    if (script.isEmpty() || file->write(script) != script.size() || !file->flush())
        return false;
    _scriptFile = std::move(file);
    return true;
}

void FormatDecipher::startNextJob()
{
    if (_activeJob || _queue.isEmpty())
        return;
    if (!ensureScriptFile()) {
        const auto jobs = std::exchange(_queue, {});
        for (const Job &job : jobs) {
            DecipherResult result;
            result.error = solverFailed();
            ++_decipherFailed;
            job.done(result);
        }
        return;
    }
    Job job = _queue.takeFirst();
    _activeJob = ActiveJob{job.id, false, job.signature, job.n, std::move(job.done)};
    startProcess(job);
}

void FormatDecipher::startProcess(const Job &job)
{
    const QString runtime = runtimeExecutable();
    if (runtime.isEmpty()) {
        DecipherResult result;
        result.error = unsupported(QStringLiteral("No JavaScript runtime is available for signed playback."));
        finishActive(result, true);
        return;
    }
    QStringList arguments;
    const QString name = QFileInfo(runtime).fileName().toLower();
    if (name.startsWith(QLatin1String("deno"))) {
        arguments << QStringLiteral("run") << QStringLiteral("--ext=js")
                  << QStringLiteral("--no-config") << QStringLiteral("--no-prompt")
                  << QStringLiteral("--no-remote") << QStringLiteral("--no-npm")
                  << QStringLiteral("--cached-only") << _scriptFile->fileName();
    } else {
        arguments << _scriptFile->fileName();
    }
    QProcessEnvironment env;
    env.insert(QStringLiteral("PATH"), QStringLiteral("/usr/bin:/bin:/usr/local/bin:/usr/sbin:/sbin"));
    env.insert(QStringLiteral("HOME"), QDir::tempPath());
    env.insert(QStringLiteral("LANG"), QStringLiteral("C.UTF-8"));
    _proc->setProcessEnvironment(env);
    _proc->setWorkingDirectory(QDir::tempPath());

    QJsonArray requests;
    if (!job.signature.isEmpty()) {
        requests.append(QJsonObject{{QStringLiteral("type"), QStringLiteral("sig")},
                                    {QStringLiteral("challenges"), QJsonArray{job.signature}}});
    }
    if (!job.n.isEmpty()) {
        requests.append(QJsonObject{{QStringLiteral("type"), QStringLiteral("n")},
                                    {QStringLiteral("challenges"), QJsonArray{job.n}}});
    }
    const QByteArray input = QJsonDocument(QJsonObject{
        {QStringLiteral("type"), QStringLiteral("player")},
        {QStringLiteral("player"), _playerJs},
        {QStringLiteral("requests"), requests},
        {QStringLiteral("output_preprocessed"), false}}).toJson(QJsonDocument::Compact);
    _processInput = input;
    _timedOut = false;
    _timer->start(kSolverTimeoutMs);
    _proc->start(runtime, arguments);
}

void FormatDecipher::onTimeout()
{
    if (!_activeJob)
        return;
    _timedOut = true;
    _proc->kill();
}

void FormatDecipher::onProcessError(QProcess::ProcessError error)
{
    if (error != QProcess::FailedToStart)
        return;
    _timer->stop();
    if (!_activeJob)
        return;
    DecipherResult result;
    result.error = solverFailed();
    finishActive(result, true);
}

void FormatDecipher::onProcessFinished(int exitCode, QProcess::ExitStatus status)
{
    _timer->stop();
    if (!_activeJob)
        return;
    if (_activeJob->cancelled) {
        _activeJob.reset();
        _proc->readAllStandardOutput();
        _proc->readAllStandardError();
        pump();
        return;
    }
    DecipherResult result;
    const QByteArray out = _proc->readAllStandardOutput();
    _proc->readAllStandardError();
    if (_timedOut || status != QProcess::NormalExit || exitCode != 0
        || out.size() > kMaxSolverOutputBytes) {
        result.error = solverFailed();
        finishActive(result, true);
        return;
    }
    static const QRegularExpression safePart(QStringLiteral("^[A-Za-z0-9_\\-=.+/]+$"));
    const QJsonDocument doc = QJsonDocument::fromJson(out);
    if (!doc.isObject()) {
        result.error = solverFailed();
        finishActive(result, true);
        return;
    }
    const QJsonArray responses = doc.object().value(QStringLiteral("responses")).toArray();
    QString signature;
    QString n;
    for (const QJsonValue &value : responses) {
        const QJsonObject entry = value.toObject();
        if (entry.value(QStringLiteral("type")).toString() != QLatin1String("result")) {
            result.error = solverFailed();
            finishActive(result, true);
            return;
        }
        const QJsonObject data = entry.value(QStringLiteral("data")).toObject();
        if (!_activeJob->signature.isEmpty() && data.contains(_activeJob->signature))
            signature = data.value(_activeJob->signature).toString();
        if (!_activeJob->n.isEmpty() && data.contains(_activeJob->n))
            n = data.value(_activeJob->n).toString();
    }
    const auto valid = [](const QString &part) {
        return part.isEmpty() || (part.size() <= 512 && safePart.match(part).hasMatch());
    };
    if ((!_activeJob->signature.isEmpty() && (signature.isEmpty() || !valid(signature)))
        || (!_activeJob->n.isEmpty() && (n.isEmpty() || !valid(n)))) {
        result.error = solverFailed();
        finishActive(result, true);
        return;
    }
    result.ok = true;
    result.signature = signature;
    result.n = n;
    finishActive(result, false);
}

void FormatDecipher::finishActive(const DecipherResult &result, bool countFailure)
{
    if (!_activeJob)
        return;
    ActiveJob job = std::move(*_activeJob);
    _activeJob.reset();
    if (countFailure)
        ++_decipherFailed;
    else
        ++_decipherOk;
    job.done(result);
    pump();
}

} // namespace vb::ytmusic
