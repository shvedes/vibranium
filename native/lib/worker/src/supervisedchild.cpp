#include <vb/worker/supervisedchild.h>

#include <QFile>
#include <QFileInfo>
#include <QtEndian>

#include <csignal>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <unistd.h>

namespace vb::worker {

bool prepareWorkerProcess(quint64 addressSpaceBytes, int priority)
{
    const pid_t parent = ::getppid();
    if (::prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || ::getppid() != parent)
        return false;

    // Codec allocations, including allocations outside the codec library's
    // own accounting, count against RLIMIT_AS — shared codec mappings and
    // progressive-decode buffers included, even when the output is small.
    const rlimit limit{static_cast<rlim_t>(addressSpaceBytes),
                       static_cast<rlim_t>(addressSpaceBytes)};
    if (::setrlimit(RLIMIT_AS, &limit) != 0)
        return false;
    ::setpriority(PRIO_PROCESS, 0, priority);
    return true;
}

namespace {

// The running executable's real path, resolved once. Spawning via the
// literal /proc/self/exe makes the kernel comm name "exe" (what btop
// shows); the resolved path spawns the same inode under the real name.
// If the binary was replaced on disk (generation switch), readlink
// reports the deleted path — strip the suffix and fall back to the
// literal when the resolved file is gone or not executable.
const QString &selfExePath()
{
    static const QString path = [] {
        char buffer[4096];
        const ssize_t n = ::readlink("/proc/self/exe", buffer, sizeof(buffer) - 1);
        if (n > 0) {
            QString resolved = QString::fromUtf8(buffer, int(n));
            const QString deletedSuffix = QStringLiteral(" (deleted)");
            if (resolved.endsWith(deletedSuffix))
                resolved.chop(deletedSuffix.size());
            const QFileInfo info(resolved);
            if (info.isFile() && info.isExecutable())
                return resolved;
        }
        return QStringLiteral("/proc/self/exe");
    }();
    return path;
}

} // namespace

SupervisedChild::SupervisedChild(QStringList arguments,
                                 const QProcessEnvironment &extraEnvironment,
                                 int idleStopMs)
    : _idle()
{
    _process.setStandardErrorFile(QProcess::nullDevice());
    _process.setProcessChannelMode(QProcess::SeparateChannels);
    if (!extraEnvironment.isEmpty()) {
        QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
        for (const QString &key : extraEnvironment.keys())
            env.insert(key, extraEnvironment.value(key));
        _process.setProcessEnvironment(env);
    }
    _process.setProgram(selfExePath());
    _process.setArguments(std::move(arguments));
    if (idleStopMs > 0) {
        _idle.setSingleShot(true);
        _idle.setInterval(idleStopMs);
        QObject::connect(&_idle, &QTimer::timeout, &_process,
                         [this] { stop(); });
    }
}

SupervisedChild::~SupervisedChild()
{
    stop();
}

void SupervisedChild::stop()
{
    if (_process.state() == QProcess::NotRunning)
        return;
    _process.kill();
    _process.waitForFinished(1000);
}

namespace {

bool readExact(QProcess &process, QByteArray &data, qsizetype count,
               const QDeadlineTimer &deadline,
               const std::function<bool()> &cancelled)
{
    while (data.size() < count) {
        if ((cancelled && cancelled()) || deadline.hasExpired())
            return false;
        data += process.read(count - data.size());
        if (data.size() < count && process.state() != QProcess::NotRunning)
            process.waitForReadyRead(
                int(qMin<qint64>(30, deadline.remainingTime())));
        else if (data.size() < count)
            break;
    }
    return data.size() == count;
}

void startChild(QProcess &process)
{
    process.start();
}

} // namespace

SupervisedChild::Result SupervisedChild::call(const QByteArray &requestLine,
                                              quint32 maxReplyBytes,
                                              int deadlineMs,
                                              const std::function<bool()> &cancelled,
                                              qsizetype maxRequestBytes)
{
    using Status = SupervisedChild::Status;
    if ((cancelled && cancelled()))
        return {Status::Cancelled, {}};
    if (!_unavailable.hasExpired())
        return {Status::Unavailable, {}};
    if (!_launchRetry.hasExpired())
        return {Status::Failed, {}};
    if (requestLine.size() >= maxRequestBytes) {
        stop();
        return {Status::Failed, {}};
    }
    _idle.stop();
    const QDeadlineTimer deadline(deadlineMs);
    const auto fail = [this, &deadline](Status status) {
        const bool expired = deadline.hasExpired();
        stop();
        if (expired)
            _launchRetry = QDeadlineTimer(1000);
        return Result{status, {}};
    };

    if (_process.state() == QProcess::NotRunning) {
        startChild(_process);
        while (!_process.waitForStarted(20)) {
            if ((cancelled && cancelled()))
                return fail(Status::Cancelled);
            if (deadline.hasExpired()) {
                _launchRetry = QDeadlineTimer(1000);
                return fail(Status::Failed);
            }
            if (_process.state() == QProcess::NotRunning)
                break;
        }
        if (_process.state() == QProcess::NotRunning) {
            _launchRetry = QDeadlineTimer(1000);
            return fail(Status::Failed);
        }
    }

    if (_process.write(requestLine) != requestLine.size())
        return fail(Status::Failed);

    QByteArray header;
    if (!readExact(_process, header, sizeof(quint32), deadline, cancelled))
        return fail((cancelled && cancelled()) ? Status::Cancelled
                                                : Status::Failed);
    const quint32 length = qFromBigEndian<quint32>(header.constData());
    if (length == unavailableReply) {
        _unavailable = QDeadlineTimer(1000);
        stop();
        return {Status::Unavailable, {}};
    }
    if (length > maxReplyBytes)
        return fail(Status::Failed);
    QByteArray payload;
    payload.reserve(length);
    if (!readExact(_process, payload, length, deadline, cancelled))
        return fail((cancelled && cancelled()) ? Status::Cancelled
                                                : Status::Failed);
    _idle.start();
    return Result::ok(std::move(payload));
}

bool SupervisedChild::probe(const QStringList &arguments,
                            const QProcessEnvironment &extraEnvironment,
                            int timeoutMs)
{
    QProcess process;
    process.setStandardErrorFile(QProcess::nullDevice());
    if (!extraEnvironment.isEmpty()) {
        QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
        for (const QString &key : extraEnvironment.keys())
            env.insert(key, extraEnvironment.value(key));
        process.setProcessEnvironment(env);
    }
    process.start(selfExePath(), arguments);
    if (process.waitForStarted(600) && process.waitForFinished(timeoutMs))
        return process.exitStatus() == QProcess::NormalExit
            && process.exitCode() == 0;
    process.kill();
    process.waitForFinished(1000);
    return false;
}

int serveRequests(const std::function<QByteArray(const QByteArray &)> &handler,
                  bool codecAvailable, bool probe,
                  qsizetype maxRequestBytes)
{
    if (probe)
        return codecAvailable ? 0 : 1;

    QFile input;
    QFile output;
    if (!input.open(stdin, QIODevice::ReadOnly)
        || !output.open(stdout, QIODevice::WriteOnly))
        return 1;
    if (!codecAvailable) {
        const quint32 size = qToBigEndian(unavailableReply);
        output.write(reinterpret_cast<const char *>(&size), sizeof(size));
        output.flush();
        return 0;
    }
    while (true) {
        const QByteArray line = input.readLine(maxRequestBytes);
        if (!line.endsWith('\n'))
            break;
        QByteArray payload;
        if (handler) {
            try {
                payload = handler(line);
            } catch (...) {
                // Allocation failures and invalid input affect only this
                // request; the worker stays alive for the next one.
                payload.clear();
            }
        }
        const quint32 size = qToBigEndian(quint32(payload.size()));
        if (output.write(reinterpret_cast<const char *>(&size), sizeof(size))
                != sizeof(size)
            || output.write(payload) != payload.size() || !output.flush())
            return 1;
    }
    return 0;
}

} // namespace vb::worker
