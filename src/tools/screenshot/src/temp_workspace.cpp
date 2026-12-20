#include "temp_workspace.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QRandomGenerator>

#include <cerrno>
#include <cstring>
#include <unistd.h>

namespace vb {

namespace {

// Process start time (field 22 of /proc/<pid>/stat) for pid, or an empty
// string when it cannot be read. The comm field is parenthesized and may
// contain spaces, so the fields after the last ')' are counted instead:
// the first token after ')' is field 3 (state), so field 22 is token 19
// in that remainder.
QString processStartTime(qint64 pid)
{
    QFile statFile(QStringLiteral("/proc/%1/stat").arg(pid));
    if (!statFile.open(QIODevice::ReadOnly))
        return {};
    const QString content = QString::fromUtf8(statFile.readAll());
    const int closeParen = content.lastIndexOf(QLatin1Char(')'));
    if (closeParen < 0)
        return {};
    const QStringList fields = content.mid(closeParen + 1).simplified().split(QLatin1Char(' '));
    if (fields.size() <= 19)
        return {};
    return fields.at(19);
}

bool setOwnerOnly(const QString &path)
{
    return QFile::setPermissions(path, QFileDevice::ReadOwner | QFileDevice::WriteOwner
                                            | QFileDevice::ExeOwner);
}

} // namespace

TempWorkspace::~TempWorkspace()
{
    cleanup();
}

bool TempWorkspace::init(QString *error)
{
    QString runtime = qEnvironmentVariable("XDG_RUNTIME_DIR");
    if (runtime.isEmpty())
        runtime = QDir::tempPath();
    base_ = QDir(runtime).filePath(QStringLiteral("vibranium/screenshot"));
    if (!QDir().mkpath(base_)) {
        if (error)
            *error = QStringLiteral("cannot create temp base %1: %2")
                         .arg(base_, QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    setOwnerOnly(base_);

    sweepStale();

    const QString flowId = QStringLiteral("%1-%2")
                               .arg(static_cast<qlonglong>(::getpid()))
                               .arg(QRandomGenerator::global()->generate(), 8, 16, QLatin1Char('0'));
    dir_ = QDir(base_).filePath(flowId);
    if (!QDir().mkpath(dir_)) {
        if (error)
            *error = QStringLiteral("cannot create temp dir %1: %2")
                         .arg(dir_, QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    setOwnerOnly(dir_);
    active_ = true;

    // The pid file records the owner pid and its process start time so a
    // later invocation can tell a dead flow (removable) from a live one
    // whose pid was since reused (also removable, but only on mismatch).
    QFile pidFile(QDir(dir_).filePath(QStringLiteral("pid")));
    if (pidFile.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        pidFile.write(QStringLiteral("%1\n%2\n")
                          .arg(QString::number(static_cast<qlonglong>(::getpid())),
                               processStartTime(::getpid()))
                          .toUtf8());
        pidFile.close();
        QFile::setPermissions(pidFile.fileName(),
                              QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    }
    return true;
}

QString TempWorkspace::path(const QString &name) const
{
    return QDir(dir_).filePath(name);
}

void TempWorkspace::sweepStale()
{
    const QFileInfoList entries = QDir(base_).entryInfoList(
        QDir::Dirs | QDir::NoDotAndDotDot);
    for (const QFileInfo &entry : entries) {
        if (!entry.isDir())
            continue;
        QString recordedPid;
        QString recordedStart;
        QFile pidFile(QDir(entry.absoluteFilePath()).filePath(QStringLiteral("pid")));
        if (pidFile.open(QIODevice::ReadOnly)) {
            const QStringList lines = QString::fromUtf8(pidFile.readAll())
                                          .split(QLatin1Char('\n'), Qt::SkipEmptyParts);
            if (lines.size() >= 2) {
                recordedPid = lines.at(0).trimmed();
                recordedStart = lines.at(1).trimmed();
            }
        }
        bool live = false;
        bool pidOk = false;
        const qint64 pid = recordedPid.toLongLong(&pidOk);
        if (pidOk && pid > 0 && !recordedStart.isEmpty())
            live = processStartTime(pid) == recordedStart;
        if (!live)
            QDir(entry.absoluteFilePath()).removeRecursively();
    }
}

void TempWorkspace::cleanup()
{
    if (!active_)
        return;
    QDir(dir_).removeRecursively();
    // Remove the shared parent only when it is empty.
    QDir().rmdir(base_);
    active_ = false;
}

} // namespace vb
