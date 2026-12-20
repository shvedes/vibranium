#pragma once

// QS Quickshell.Io Process/StdioCollector/SplitParser equivalents
// over QProcess. Semantics matched to QS
// 0.3.2 by probe (see ARCHITECTURE.md):
//
// - StdioCollector waitForEnd=true: text/data publish once at
// stream end (one dataChanged). waitForEnd=false: text is the
// cumulative buffer and dataChanged fires per chunk.
// - SplitParser: read(line) per complete marker-delimited segment;
// the trailing partial segment is emitted at stream end.
// - Process exited comes after both parsers' streamFinished.

#include <QByteArray>
#include <QObject>
#include <QProcess>
#include <QString>
#include <QStringDecoder>
#include <QStringList>
#include <QVariant>
#include <QVariantMap>

class QTimer;

namespace vb::host {

class VbDataStreamParser : public QObject {
    Q_OBJECT

public:
    explicit VbDataStreamParser(QObject *parent = nullptr);
    ~VbDataStreamParser() override = default;

    virtual void feedBytes(const QByteArray &bytes) = 0;
    virtual void finishStream() = 0;
    virtual void resetStream() {}
};

class VbSplitParser : public VbDataStreamParser {
    Q_OBJECT
    Q_PROPERTY(QString splitMarker READ splitMarker WRITE setSplitMarker NOTIFY splitMarkerChanged)

public:
    explicit VbSplitParser(QObject *parent = nullptr);
    ~VbSplitParser() override = default;

    QString splitMarker() const { return _marker; }
    void setSplitMarker(const QString &marker);

    void feedBytes(const QByteArray &bytes) override;
    void finishStream() override;
    void resetStream() override;

Q_SIGNALS:
    void read(const QString &data);
    void splitMarkerChanged();

private:
    QString _marker = QStringLiteral("\n");
    QString _buffer;
    QStringDecoder _decoder{QStringDecoder::Utf8};
};

class VbStdioCollector : public VbDataStreamParser {
    Q_OBJECT
    Q_PROPERTY(QString text READ text NOTIFY dataChanged)
    Q_PROPERTY(QByteArray data READ data NOTIFY dataChanged)
    Q_PROPERTY(bool waitForEnd READ waitForEnd WRITE setWaitForEnd NOTIFY waitForEndChanged)

public:
    explicit VbStdioCollector(QObject *parent = nullptr);
    ~VbStdioCollector() override = default;

    QString text() const { return _text; }
    QByteArray data() const { return _buffer; }
    bool waitForEnd() const { return _waitForEnd; }
    void setWaitForEnd(bool waitForEnd);

    void feedBytes(const QByteArray &bytes) override;
    void finishStream() override;
    void resetStream() override;

Q_SIGNALS:
    void waitForEndChanged();
    void dataChanged();
    void streamFinished();

private:
    void publish();

    bool _waitForEnd = true;
    QByteArray _buffer;
    QString _text;
};

class VbProcess : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool running READ isRunning WRITE setRunning NOTIFY runningChanged)
    Q_PROPERTY(QVariant processId READ processId NOTIFY processIdChanged)
    Q_PROPERTY(QStringList command READ command WRITE setCommand NOTIFY commandChanged)
    Q_PROPERTY(QString workingDirectory READ workingDirectory WRITE setWorkingDirectory NOTIFY
                   workingDirectoryChanged)
    Q_PROPERTY(QVariantMap environment READ environment WRITE setEnvironment NOTIFY
                   environmentChanged)
    Q_PROPERTY(bool clearEnvironment READ clearEnvironment WRITE setClearEnvironment NOTIFY
                   clearEnvironmentChanged)
    Q_PROPERTY(bool stdinEnabled READ stdinEnabled WRITE setStdinEnabled NOTIFY stdinEnabledChanged)
    Q_PROPERTY(VbDataStreamParser *stdout READ stdoutParser WRITE setStdoutParser NOTIFY
                   stdoutParserChanged)
    Q_PROPERTY(VbDataStreamParser *stderr READ stderrParser WRITE setStderrParser NOTIFY
                   stderrParserChanged)
    // Deadline for the SIGTERM -> SIGKILL escalation when running
    // is set false (QS extension point; default 2000 ms).
    Q_PROPERTY(int killTimeoutMs READ killTimeoutMs WRITE setKillTimeoutMs NOTIFY killTimeoutChanged)
    // Start the child as its own process-group leader and signal the
    // whole group on terminate/kill. Off by default for app backends.
    Q_PROPERTY(bool processGroup READ processGroup WRITE setProcessGroup NOTIFY processGroupChanged)

public:
    explicit VbProcess(QObject *parent = nullptr);
    ~VbProcess() override;

    bool isRunning() const;
    QVariant processId() const;
    QStringList command() const { return _command; }
    void setCommand(const QStringList &command);
    QString workingDirectory() const { return _workingDirectory; }
    void setWorkingDirectory(const QString &directory);
    QVariantMap environment() const { return _environment; }
    void setEnvironment(const QVariantMap &environment);
    bool clearEnvironment() const { return _clearEnvironment; }
    void setClearEnvironment(bool clear);
    bool stdinEnabled() const { return _stdinEnabled; }
    void setStdinEnabled(bool enabled);
    VbDataStreamParser *stdoutParser() const { return _stdout; }
    void setStdoutParser(VbDataStreamParser *parser);
    VbDataStreamParser *stderrParser() const { return _stderr; }
    void setStderrParser(VbDataStreamParser *parser);
    int killTimeoutMs() const { return _killTimeoutMs; }
    void setKillTimeoutMs(int ms);
    bool processGroup() const { return _processGroup; }
    void setProcessGroup(bool enabled);

    void setRunning(bool running);

    // Replaces the command and (re)starts. A running child is
    // terminated first (see killTimeoutMs escalation applies only
    // to running=false; exec kills immediately to keep the
    // call synchronous-looking like QS).
    Q_INVOKABLE void exec(const QStringList &command);
    Q_INVOKABLE bool startDetached();
    // Writes to the child's stdin. False when stdin is disabled,
    // not enabled, or the child is not running.
    Q_INVOKABLE bool write(const QString &data);
    // Sends a Unix signal to the child pid (QS Process.signal).
    Q_INVOKABLE void signal(int sig);
    // Sends SIGKILL to the child's process group when processGroup is on,
    // then kills the direct child as a fallback.
    Q_INVOKABLE void killGroup();

Q_SIGNALS:
    void started();
    void exited(int exitCode, int exitStatus);
    // CrashExit only (QS has no such signal; kept because app
    // backends distinguish a crash from a clean exit everywhere).
    void crashed(int exitCode);
    // Extension beyond QS: QProcess FailedToStart (missing or
    // non-executable argv[0]). QS emits nothing here; shell code
    // compensates with a spawn watchdog. Apps may listen or not.
    void spawnFailed(const QString &error);
    void runningChanged();
    void processIdChanged();
    void commandChanged();
    void workingDirectoryChanged();
    void environmentChanged();
    void clearEnvironmentChanged();
    // QS name for the same transition (QS Process clearEnvironment
    // notify); emitted together with clearEnvironmentChanged.
    void environmentClearChanged();
    void stdinEnabledChanged();
    void stdoutParserChanged();
    void stderrParserChanged();
    void killTimeoutChanged();
    void processGroupChanged();

private:
    void startNow();
    void terminateNow();
    void flushParsers();
    void noteRunningState();

    QProcess _proc;
    QTimer *_killTimer = nullptr;
    QStringList _command;
    QString _workingDirectory;
    QVariantMap _environment;
    bool _clearEnvironment = false;
    bool _stdinEnabled = true;
    VbDataStreamParser *_stdout = nullptr;
    VbDataStreamParser *_stderr = nullptr;
    int _killTimeoutMs = 2000;
    bool _processGroup = false;
    bool _runningReported = false;
    qint64 _pidReported = 0;
};

} // namespace vb::host
