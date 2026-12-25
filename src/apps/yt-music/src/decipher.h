#pragma once

// Signed-playback player-JS decipher service: fetches the TV player
// script (public code, in memory only), extracts its signature
// timestamp, and evaluates the sig/n challenge functions with an
// external JS runtime (deno or node) over a JSON stdin/stdout protocol.
// Fail closed: no runtime, malformed script or solver error yields
// provider-integration-unsupported; nothing is guessed.
//
// The player script and challenges are untrusted input. The runtime
// gets a minimal environment, no network flags, a hard timeout, and
// bounded stdin/stdout. Challenges and solved values never reach logs,
// diagnostics, IPC or disk.

#include "domain.h"
#include "http.h"

#include <QJsonObject>
#include <QObject>
#include <QProcess>
#include <QTimer>

#include <functional>
#include <memory>
#include <optional>

class QTemporaryFile;

namespace vb::ytmusic {

struct DecipherResult {
    bool ok = false;
    QString signature;
    QString n;
    ProviderError error;
};

class FormatDecipher : public QObject {
public:
    explicit FormatDecipher(HttpScheduler *http, QObject *parent = nullptr);
    ~FormatDecipher() override;

    // Ensures the signed TV player script is loaded and returns its
    // 8-digit signature timestamp. One shared fetch for concurrent
    // callers; callbacks run on the main thread.
    void playerInfo(std::function<void(int signatureTimestamp, const ProviderError &error)> done);

    // Solves the selected format's signature and/or n challenge.
    // Returns a job id for cancel(), or 0 when the callback already ran.
    quint64 decipher(const QString &signatureCipherS, const QString &nChallenge,
                     std::function<void(const DecipherResult &result)> done);
    void cancel(quint64 jobId);

    QJsonObject diagnostics() const;

private:
    struct InfoWaiter {
        std::function<void(int, const ProviderError &)> done;
    };
    struct Job {
        quint64 id = 0;
        QString signature;
        QString n;
        std::function<void(const DecipherResult &)> done;
    };
    struct ActiveJob {
        quint64 id = 0;
        bool cancelled = false;
        QString signature;
        QString n;
        std::function<void(const DecipherResult &)> done;
    };

    void pump();
    void startFetch();
    void fetchPlayerJs(const QString &base, const QString &playerId);
    void fetchSucceeded(const QByteArray &playerJs, int signatureTimestamp);
    void fetchFailed(const ProviderError &error);
    void failAll(const ProviderError &error);
    void startNextJob();
    void startProcess(const Job &job);
    void onProcessFinished(int exitCode, QProcess::ExitStatus status);
    void onProcessError(QProcess::ProcessError error);
    void onTimeout();
    void finishActive(const DecipherResult &result, bool countFailure);
    bool ensureScriptFile();
    QString runtimeExecutable() const;

    HttpScheduler *_http;
    QProcess *_proc = nullptr;
    QTimer *_timer = nullptr;
    std::unique_ptr<QTemporaryFile> _scriptFile;

    QString _playerJs;
    int _signatureTimestamp = 0;
    qint64 _playerFetchedAtMs = 0;
    bool _fetching = false;
    QList<InfoWaiter> _infoWaiters;
    QList<Job> _queue;
    std::optional<ActiveJob> _activeJob;
    quint64 _nextJob = 0;
    QByteArray _processInput;
    bool _timedOut = false;
    quint64 _decipherOk = 0;
    quint64 _decipherFailed = 0;
};

} // namespace vb::ytmusic
