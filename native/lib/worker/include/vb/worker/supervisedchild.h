#pragma once

#include <QByteArray>
#include <QDeadlineTimer>
#include <QProcess>
#include <QStringList>
#include <QTimer>

#include <cstdint>
#include <functional>
#include <optional>
#include <utility>

namespace vb::worker {

// Worker-side preparation, run at the top of a `--*-worker` mode before any
// codec initialization: parent-death signal (a worker whose supervisor died
// must not outlive it), an address-space ceiling, and a low scheduling
// priority. Returns false when the process cannot be trusted to supervise
// itself (already orphaned, limits refused) — the caller exits nonzero,
// which reads as "codec unavailable" to the supervisor. This is the shared
// core of the File Manager thumbnail workers and the Media Player preview
// and image workers; application code adds its own arena/codec setup.
bool prepareWorkerProcess(quint64 addressSpaceBytes, int priority = 5);

// One deadline covers process start, the request write and the whole reply.
// Killing is the cancellation mechanism: a codec that never answers cannot
// pin the caller's lane, and the next call starts a replacement child.
inline constexpr quint32 unavailableReply = UINT32_MAX;

class SupervisedChild {
public:
    enum class Status { Ok, Unavailable, Failed, Cancelled };

    struct Result {
        Status status = Status::Failed;
        QByteArray payload;
        static Result ok(QByteArray data)
        {
            return {Status::Ok, std::move(data)};
        }
    };

    // `arguments` are appended to the running executable itself
    // (/proc/self/exe), so a rebuilt binary on disk never changes the code
    // of a live supervisor's workers. Extra environment replaces nothing:
    // it is layered over the inherited environment (the image worker uses
    // it for QT_QPA_PLATFORM=offscreen).
    SupervisedChild(QStringList arguments,
                    const QProcessEnvironment &extraEnvironment = {},
                    int idleStopMs = 30'000);
    SupervisedChild(const SupervisedChild &) = delete;
    SupervisedChild &operator=(const SupervisedChild &) = delete;
    ~SupervisedChild();

    bool running() const
    {
        return _process.state() != QProcess::NotRunning;
    }

    // Sends one newline-terminated request line and reads one
    // length-prefixed reply (4-byte big-endian length, then that many
    // bytes; unavailableReply means the worker has no usable codec).
    // `cancelled` is polled while waiting; when it fires the child is
    // killed and reaped and Status::Cancelled is returned. A request at or
    // over `maxRequestBytes`, or a reply over `maxReplyBytes`, fails the
    // same way — bounded communication is the supervisor's job, not the
    // child's.
    Result call(const QByteArray &requestLine, quint32 maxReplyBytes,
                int deadlineMs,
                const std::function<bool()> &cancelled = {},
                qsizetype maxRequestBytes = 32 * 1024);

    void stop();

    // One-shot probe: run the same executable with `arguments` (the worker
    // entry appends `--probe` handling itself) and report whether it
    // exited 0 promptly. Used to learn codec availability without warming
    // a persistent child.
    static bool probe(const QStringList &arguments,
                      const QProcessEnvironment &extraEnvironment = {},
                      int timeoutMs = 1000);

private:
    QProcess _process;
    QTimer _idle;
    QDeadlineTimer _unavailable;
    QDeadlineTimer _launchRetry;
};

// Worker-side serve loop paired with SupervisedChild::call: reads
// newline-terminated request lines from stdin, answers each with a
// 4-byte big-endian length and the handler's payload. An empty payload is
// a successful empty answer (length 0), distinct from Unavailable. When
// `codecAvailable` is false the loop writes the reserved length once and
// returns (the supervisor then backs off instead of respawning in a
// spin). `probe` short-circuits: with a usable codec it exits 0 without
// reading, without one it exits 1 — the probe contract both existing
// worker families already speak.
int serveRequests(const std::function<QByteArray(const QByteArray &)> &handler,
                  bool codecAvailable, bool probe,
                  qsizetype maxRequestBytes = 32 * 1024);

} // namespace vb::worker
