#include "vb/host/vprocess.h"

#include <QCoreApplication>
#include <QTimer>

#include <csignal>
#include <unistd.h>

namespace vb::host {

// --- VbDataStreamParser ------------------------------------------------

VbDataStreamParser::VbDataStreamParser(QObject *parent)
    : QObject(parent)
{
}

// --- VbSplitParser ------------------------------------------------------

VbSplitParser::VbSplitParser(QObject *parent)
    : VbDataStreamParser(parent)
{
}

void VbSplitParser::setSplitMarker(const QString &marker)
{
    const QString effective = marker.isEmpty() ? QStringLiteral("\n") : marker;
    if (_marker == effective)
        return;
    _marker = effective;
    Q_EMIT splitMarkerChanged();
}

void VbSplitParser::feedBytes(const QByteArray &bytes)
{
    _buffer += _decoder(bytes);
    int at = _buffer.indexOf(_marker);
    while (at >= 0) {
        const QString line = _buffer.left(at);
        _buffer = _buffer.mid(at + _marker.size());
        Q_EMIT read(line);
        at = _buffer.indexOf(_marker);
    }
}

void VbSplitParser::finishStream()
{
    if (!_buffer.isEmpty()) {
        const QString rest = _buffer;
        _buffer.clear();
        Q_EMIT read(rest);
    }
}

void VbSplitParser::resetStream()
{
    _buffer.clear();
    _decoder = QStringDecoder(QStringDecoder::Utf8);
}

// --- VbStdioCollector ---------------------------------------------------

VbStdioCollector::VbStdioCollector(QObject *parent)
    : VbDataStreamParser(parent)
{
}

void VbStdioCollector::setWaitForEnd(bool waitForEnd)
{
    if (_waitForEnd == waitForEnd)
        return;
    _waitForEnd = waitForEnd;
    Q_EMIT waitForEndChanged();
    // Flipping to waitForEnd=false mid-stream publishes what is
    // already buffered (QS publishes on the next chunk; this edge
    // only matters to a reader that flips and reads immediately).
    if (!waitForEnd && !_buffer.isEmpty())
        publish();
}

void VbStdioCollector::publish()
{
    _text = QString::fromUtf8(_buffer);
    Q_EMIT dataChanged();
}

void VbStdioCollector::feedBytes(const QByteArray &bytes)
{
    _buffer += bytes;
    if (!_waitForEnd)
        publish();
}

void VbStdioCollector::finishStream()
{
    if (_waitForEnd)
        publish();
    Q_EMIT streamFinished();
}

void VbStdioCollector::resetStream()
{
    _buffer.clear();
    if (!_text.isEmpty()) {
        _text.clear();
        Q_EMIT dataChanged();
    }
}

// --- VbProcess ----------------------------------------------------------

VbProcess::VbProcess(QObject *parent)
    : QObject(parent)
{
    _killTimer = new QTimer(this);
    _killTimer->setSingleShot(true);
    connect(_killTimer, &QTimer::timeout, this, [this] {
        if (_proc.state() == QProcess::Running) {
#ifdef Q_OS_UNIX
            if (_processGroup) {
                const qint64 pid = _proc.processId();
                if (pid > 0)
                    ::kill(-pid_t(pid), SIGKILL);
            }
#endif
            _proc.kill();
        }
    });

    connect(&_proc, &QProcess::started, this, [this] {
        if (!_stdinEnabled)
            _proc.closeWriteChannel();
        noteRunningState();
        Q_EMIT started();
    });
    connect(&_proc, &QProcess::readyReadStandardOutput, this, [this] {
        if (_stdout != nullptr)
            _stdout->feedBytes(_proc.readAllStandardOutput());
    });
    connect(&_proc, &QProcess::readyReadStandardError, this, [this] {
        if (_stderr != nullptr)
            _stderr->feedBytes(_proc.readAllStandardError());
    });
    connect(&_proc,
            qOverload<int, QProcess::ExitStatus>(&QProcess::finished), this,
            [this](int exitCode, QProcess::ExitStatus status) {
                _killTimer->stop();
                flushParsers();
                if (status == QProcess::CrashExit)
                    Q_EMIT crashed(exitCode);
                Q_EMIT exited(exitCode, int(status));
                noteRunningState();
            });
    connect(&_proc, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        if (error == QProcess::FailedToStart) {
            Q_EMIT spawnFailed(_proc.errorString());
            noteRunningState();
        }
    });
    connect(&_proc, &QProcess::stateChanged, this, [this](QProcess::ProcessState) {
        noteRunningState();
    });
}

VbProcess::~VbProcess()
{
    if (_proc.state() == QProcess::Running) {
#ifdef Q_OS_UNIX
        if (_processGroup) {
            const qint64 pid = _proc.processId();
            if (pid > 0)
                ::kill(-pid_t(pid), SIGTERM);
        }
#endif
        _proc.terminate();
        if (!_proc.waitForFinished(500)) {
            killGroup();
            _proc.waitForFinished(500);
        }
    }
}

bool VbProcess::isRunning() const
{
    return _proc.state() != QProcess::NotRunning;
}

QVariant VbProcess::processId() const
{
    const qint64 pid = _proc.processId();
    if (pid <= 0)
        return {};
    return pid;
}

void VbProcess::noteRunningState()
{
    const bool running = isRunning();
    if (running != _runningReported) {
        _runningReported = running;
        Q_EMIT runningChanged();
    }
    const qint64 pid = _proc.processId();
    if (pid != _pidReported) {
        _pidReported = pid;
        Q_EMIT processIdChanged();
    }
}

void VbProcess::setCommand(const QStringList &command)
{
    if (_command == command)
        return;
    _command = command;
    Q_EMIT commandChanged();
}

void VbProcess::setWorkingDirectory(const QString &directory)
{
    if (_workingDirectory == directory)
        return;
    _workingDirectory = directory;
    Q_EMIT workingDirectoryChanged();
}

void VbProcess::setEnvironment(const QVariantMap &environment)
{
    if (_environment == environment)
        return;
    _environment = environment;
    Q_EMIT environmentChanged();
}

void VbProcess::setClearEnvironment(bool clear)
{
    if (_clearEnvironment == clear)
        return;
    _clearEnvironment = clear;
    Q_EMIT clearEnvironmentChanged();
    Q_EMIT environmentClearChanged();
}

void VbProcess::setStdinEnabled(bool enabled)
{
    if (_stdinEnabled == enabled)
        return;
    _stdinEnabled = enabled;
    Q_EMIT stdinEnabledChanged();
    if (!enabled && _proc.state() == QProcess::Running)
        _proc.closeWriteChannel();
    // Re-enabling cannot reopen a closed QProcess write channel;
    // it applies from the next start (documented in the header).
}

void VbProcess::setStdoutParser(VbDataStreamParser *parser)
{
    if (_stdout == parser)
        return;
    _stdout = parser;
    Q_EMIT stdoutParserChanged();
}

void VbProcess::setStderrParser(VbDataStreamParser *parser)
{
    if (_stderr == parser)
        return;
    _stderr = parser;
    Q_EMIT stderrParserChanged();
}

void VbProcess::setKillTimeoutMs(int ms)
{
    if (_killTimeoutMs == ms)
        return;
    _killTimeoutMs = ms;
    Q_EMIT killTimeoutChanged();
}

void VbProcess::setProcessGroup(bool enabled)
{
    if (_processGroup == enabled)
        return;
    _processGroup = enabled;
    Q_EMIT processGroupChanged();
}

void VbProcess::setRunning(bool running)
{
    if (running)
        startNow();
    else if (isRunning())
        terminateNow();
}

void VbProcess::startNow()
{
    if (isRunning() || _command.isEmpty())
        return;
    QProcessEnvironment env =
        _clearEnvironment ? QProcessEnvironment() : QProcessEnvironment::systemEnvironment();
    for (auto it = _environment.constBegin(); it != _environment.constEnd(); ++it) {
        if (!it.value().isValid())
            env.remove(it.key());
        else
            env.insert(it.key(), it.value().toString());
    }
    _proc.setProcessEnvironment(env);
    if (!_workingDirectory.isEmpty())
        _proc.setWorkingDirectory(_workingDirectory);
    if (_stdout != nullptr)
        _stdout->resetStream();
    if (_stderr != nullptr)
        _stderr->resetStream();
#ifdef Q_OS_UNIX
    if (_processGroup)
        _proc.setChildProcessModifier([] { ::setpgid(0, 0); });
#endif
    _proc.start(_command.first(), _command.mid(1));
    noteRunningState();
}

void VbProcess::terminateNow()
{
#ifdef Q_OS_UNIX
    if (_processGroup) {
        const qint64 pid = _proc.processId();
        if (pid > 0)
            ::kill(-pid_t(pid), SIGTERM);
        else
            _proc.terminate();
    } else
#endif
        _proc.terminate();
    if (_killTimeoutMs > 0)
        _killTimer->start(_killTimeoutMs);
    else
        killGroup();
}

void VbProcess::killGroup()
{
#ifdef Q_OS_UNIX
    if (_processGroup) {
        const qint64 pid = _proc.processId();
        if (pid > 0)
            ::kill(-pid_t(pid), SIGKILL);
    }
#endif
    if (_proc.state() == QProcess::Running)
        _proc.kill();
}

void VbProcess::flushParsers()
{
    // Drain whatever the pipes still hold, then let parsers emit
    // their end-of-stream flush (SplitParser remainder,
    // StdioCollector final publish) before exited fires.
    if (_stdout != nullptr) {
        const QByteArray rest = _proc.readAllStandardOutput();
        if (!rest.isEmpty())
            _stdout->feedBytes(rest);
        _stdout->finishStream();
    }
    if (_stderr != nullptr) {
        const QByteArray rest = _proc.readAllStandardError();
        if (!rest.isEmpty())
            _stderr->feedBytes(rest);
        _stderr->finishStream();
    }
}

void VbProcess::exec(const QStringList &command)
{
    setCommand(command);
    if (isRunning()) {
        _proc.kill();
        _proc.waitForFinished(1000);
    }
    startNow();
}

bool VbProcess::startDetached()
{
    if (_command.isEmpty())
        return false;
    QProcessEnvironment env =
        _clearEnvironment ? QProcessEnvironment() : QProcessEnvironment::systemEnvironment();
    for (auto it = _environment.constBegin(); it != _environment.constEnd(); ++it) {
        if (!it.value().isValid())
            env.remove(it.key());
        else
            env.insert(it.key(), it.value().toString());
    }
    // Qt6's static startDetached lost the environment parameter;
    // the member form carries env/working directory and detaches
    // the same way (the child leaves our process group).
    QProcess detached;
    detached.setProgram(_command.first());
    detached.setArguments(_command.mid(1));
    detached.setProcessEnvironment(env);
    if (!_workingDirectory.isEmpty())
        detached.setWorkingDirectory(_workingDirectory);
    qint64 startedPid = 0;
    return detached.startDetached(&startedPid);
}

bool VbProcess::write(const QString &data)
{
    if (!_stdinEnabled || _proc.state() != QProcess::Running)
        return false;
    return _proc.write(data.toUtf8()) >= 0;
}

void VbProcess::signal(int sig)
{
    const qint64 pid = _proc.processId();
    if (pid > 0)
        ::kill(pid_t(pid), sig);
}

} // namespace vb::host
