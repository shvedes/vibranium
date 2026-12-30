#include "fsbackend.h"
#include "viewproperties.h"
#include "operationsummary.h"
#include "operationprogress.h"
#include "applicationservice.h"
#include "archiveservice.h"
#include "fileaccess.h"
#include "fileentry.h"
#include "filestat.h"
#include "filetree.h"
#include <vb/mediainfo/mediainfo.h>
#include "pathkey.h"
#include "remoteservice.h"
#include "requestidentity.h"

#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QSaveFile>
#include <QSet>
#include <QSocketNotifier>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QThread>
#include <QTimer>
#include <QUrl>

#undef signals
#include <gio/gio.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <fnmatch.h>
#include <mutex>
#include <optional>
#include <poll.h>
#include <signal.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <utility>
#include <unistd.h>
#include <vector>

#ifndef AT_EACCESS
#define AT_EACCESS 0x200
#endif

namespace {

constexpr int kGitSignsDeadlineMs = 2000;

void applyGitSigns(const GitSignProbe &probe, const QByteArray &relativePath,
                   EntryFacts *facts)
{
    if (facts == nullptr || !probe.available)
        return;
    facts->gitStatus = gitSignsForRelative(probe, relativePath, facts->isDir);
    facts->gitStaged = gitStagedForRelative(probe, relativePath, facts->isDir);
    facts->gitUnstaged = gitUnstagedForRelative(probe, relativePath, facts->isDir);
    facts->gitCounts = gitSignCountsText(probe, relativePath, facts->isDir,
                                         facts->gitStatus);
    facts->gitStagedCounts = gitStagedCountsText(probe, relativePath, facts->isDir,
                                                 facts->gitStaged);
    facts->gitUnstagedCounts = gitUnstagedCountsText(probe, relativePath, facts->isDir,
                                                     facts->gitUnstaged);
}

// Read one scalar request field. A key, when present, is authoritative: a
// malformed key fails the request and never falls back to the display string.
bool requestPath(const QJsonObject &request, const char *field, const char *keyField,
                 QByteArray *out, Reply *failure)
{
    // Presence, not truthiness, decides authority: a null or non-string key
    // is malformed and must fail, not select the display path.
    if (request.contains(QLatin1String(keyField))) {
        const QJsonValue key = request.value(QLatin1String(keyField));
        QByteArray raw;
        if (key.isString() && decodePathKey(key.toString().toLatin1(), &raw)) {
            *out = std::move(raw);
            return true;
        }
        *failure = Reply::fail(QStringLiteral("invalid-path"),
                               QStringLiteral("The path identity is malformed"));
        return false;
    }
    if (!decodeRequestPath(request.value(QLatin1String(field)), out)) {
        *failure = Reply::fail(QStringLiteral("invalid-argument"),
                               QStringLiteral("An absolute local path is required"));
        return false;
    }
    return true;
}

// Array elements accept a plain display path or {path, pathKey}. The object
// form lets a caller name an entry whose display text is shared.
bool requestPathValue(const QJsonValue &value, QByteArray *out, int *code)
{
    if (!decodeRequestPath(value, out)) {
        *code = EINVAL;
        return false;
    }
    return true;
}

QString pathText(const QJsonValue &value)
{
    return requestPathText(value);
}

bool resolveOperationPath(const OperationPathField &field, QByteArray *raw,
                          QString *code, QString *message)
{
    if (field.localState == OperationPathField::LocalState::InvalidKey) {
        *code = QStringLiteral("invalid-path");
        *message = QStringLiteral("The path identity is malformed");
        return false;
    }
    if (field.localState != OperationPathField::LocalState::Ready) {
        *code = QStringLiteral("invalid-argument");
        *message = QStringLiteral("An absolute local path is required");
        return false;
    }
    *raw = field.rawPath;
    return true;
}

template<typename T>
StatOperationResult statOperationOutcome(vb::Result<T> outcome)
{
    if (!outcome.ok())
        return BackendError{outcome.errorCode(), outcome.errorMessage()};
    return StatOperationResult(outcome.take());
}

bool requestTouchesRemote(const QJsonObject &request)
{
    const QStringList scalarKeys = {
        QStringLiteral("path"),
        QStringLiteral("root"),
        QStringLiteral("destination"),
    };
    for (const QString &key : scalarKeys) {
        if (RemoteService::isRemoteUri(requestFieldText(request, key)))
            return true;
    }
    const QStringList listKeys = {
        QStringLiteral("paths"),
        QStringLiteral("sources"),
    };
    for (const QString &key : listKeys) {
        const QJsonArray values = request.value(key).toArray();
        for (const QJsonValue &value : values) {
            if (RemoteService::isRemoteUri(pathText(value)))
                return true;
        }
    }
    return false;
}

bool cleanName(const QString &raw, QString *out)
{
    // A POSIX name may legitimately begin or end with whitespace, including a
    // trailing newline. Trimming here renames the user's entry to a different
    // name, so only the structural exclusions are applied.
    const QString &name = raw;
    if (name.isEmpty() || name == QLatin1String(".") || name == QLatin1String("..")
        || name.contains(QLatin1Char('/')) || name.contains(QChar::Null) || !name.isValidUtf16())
        return false;
    *out = name;
    return true;
}

bool exists(const QByteArray &path)
{
    FileStat stat;
    return statPath(path, false, &stat, nullptr);
}

QString directorySnapshot(int fd, bool showHidden)
{
    struct stat status;
    if (::fstat(fd, &status) != 0)
        return {};
    return QStringLiteral("%1:%2:%3:%4:%5:%6")
        .arg(qulonglong(status.st_dev)).arg(qulonglong(status.st_ino))
        .arg(qint64(status.st_mtim.tv_sec)).arg(qint64(status.st_mtim.tv_nsec))
        .arg(qint64(status.st_size)).arg(int(showHidden));
}

// Optional server-side ordering/filtering for `list`, used by the File
// Picker's portal path: when the request carries sort/filter fields the
// backend describes, filters and sorts the whole folder in C++ and pages
// over the result, so the first page is globally correct without the
// frontend materializing the directory. Absent fields keep the historic
// name-ordered paging the File Manager window speaks.

bool mimePatternMatches(const QString &mime, const QString &pattern)
{
    const QString lowered = pattern.toLower();
    if (lowered.isEmpty() || lowered == QLatin1String("*") || lowered == QLatin1String("*/*"))
        return true;
    if (lowered.endsWith(QStringLiteral("/*")))
        return mime.toLower().startsWith(lowered.left(lowered.size() - 1));
    if (lowered.contains('*') || lowered.contains('?'))
        return ::fnmatch(pattern.toUtf8().constData(), mime.toUtf8().constData(), FNM_NOESCAPE) == 0;
    return mime.compare(pattern, Qt::CaseInsensitive) == 0;
}

bool listFilterMatches(const EntryFacts &facts, const ListingOrder &order)
{
    if (facts.isDir)
        return true;
    if (order.minSize >= 0 && qint64(facts.size) < order.minSize)
        return false;
    if (order.maxSize >= 0 && qint64(facts.size) > order.maxSize)
        return false;
    if (order.patterns.isEmpty())
        return true;
    const QByteArray name = facts.name.toUtf8();
    for (const ListingPattern &pattern : order.patterns) {
        if (pattern.type == 1) {
            if (mimePatternMatches(facts.mime, pattern.pattern))
                return true;
        } else if (pattern.type == 2) {
            // Legacy internal-picker glob: the frontend normalized bare
            // extensions to explicit patterns; matching stays
            // case-insensitive with literal brackets/backslashes escaped
            // by the sender, mirroring globToRegExp in FilePickerModel.
            if (::fnmatch(pattern.pattern.toUtf8().constData(), name.constData(),
                          FNM_CASEFOLD | FNM_NOESCAPE) == 0)
                return true;
        } else if (::fnmatch(pattern.pattern.toUtf8().constData(), name.constData(),
                             FNM_NOESCAPE) == 0) {
            return true;
        }
    }
    return false;
}

// Mirrors FilePickerModel.rowComparator (the sort contract both windows
// share): hidden-last pinning, folders-first grouping (except for Type,
// where direction owns the grouping and names inside a type stay
// ascending), then the key column with a name fallback for collisions.
int listOrderCompare(const EntryFacts &a, const EntryFacts &b, const ListingOrder &order)
{
    const auto byName = [](const QString &x, const QString &y) {
        const int cmp = x.toLower().compare(y.toLower());
        return cmp < 0 ? -1 : cmp > 0 ? 1 : 0;
    };
    if (order.hiddenLast && a.hidden != b.hidden)
        return a.hidden ? 1 : -1;
    const bool foldersFirst = order.key != QLatin1String("type") && order.foldersFirst;
    if (foldersFirst && a.isDir != b.isDir)
        return a.isDir ? -1 : 1;
    int result = 0;
    if (order.key == QLatin1String("size"))
        result = a.size < b.size ? -1 : a.size > b.size ? 1 : 0;
    else if (order.key == QLatin1String("modified"))
        result = a.modified < b.modified ? -1 : a.modified > b.modified ? 1 : 0;
    else if (order.key == QLatin1String("created"))
        result = a.created < b.created ? -1 : a.created > b.created ? 1 : 0;
    else if (order.key == QLatin1String("type")) {
        const int typeOrder = byName(a.typeLabel, b.typeLabel);
        if (typeOrder != 0)
            return order.descending ? -typeOrder : typeOrder;
        return byName(a.name, b.name);
    } else {
        result = byName(a.name, b.name);
    }
    if (result == 0 && (order.key == QLatin1String("size")
                        || order.key == QLatin1String("modified")
                        || order.key == QLatin1String("created")))
        result = byName(a.name, b.name);
    return order.descending ? -result : result;
}

QByteArray canonicalRaw(const QByteArray &path)
{
    char buffer[PATH_MAX];
    const char *result = ::realpath(path.constData(), buffer);
    return result != nullptr ? QByteArray(result) : QByteArray();
}

// mkdir -p over raw bytes. QDir::mkpath takes text and would re-encode a
// parent component that is not valid UTF-8.
bool makeParentDirs(const QByteArray &path)
{
    const QByteArray parent = parentRawPath(path);
    if (parent == "/")
        return true;
    QByteArray current;
    for (const QByteArray &part : parent.mid(1).split('/')) {
        current = joinRawPath(current.isEmpty() ? QByteArrayLiteral("/") : current, part);
        if (::mkdir(current.constData(), 0777) != 0 && errno != EEXIST)
            return false;
    }
    return true;
}

// Launch a detached child with raw argv bytes. QProcess takes QString, so a
// name with invalid UTF-8 would be handed to the program as a different path.
//
// The first child becomes a session leader and forks the real program; it
// exits immediately, so the parent's waitpid only reaps the launcher. The
// grandchild is reparented to init when the first child exits. The CLOEXEC
// pipe closes on a successful execv and carries errno on failure, which keeps
// launch errors observable without waiting for the application to exit.
bool spawnDetached(const QList<QByteArray> &arguments)
{
    if (arguments.isEmpty())
        return false;
    const QString found = QStandardPaths::findExecutable(
        QString::fromLocal8Bit(arguments.first()));
    if (found.isEmpty())
        return false;
    const QByteArray executable = QFile::encodeName(found);

    // Build the vector before fork: allocating in the child of a
    // multithreaded process is not async-signal-safe.
    std::vector<char *> argv;
    argv.reserve(size_t(arguments.size()) + 1);
    for (const QByteArray &argument : arguments)
        argv.push_back(const_cast<char *>(argument.constData()));
    argv.push_back(nullptr);

    int pipefd[2];
    if (::pipe2(pipefd, O_CLOEXEC) != 0)
        return false;
    const pid_t child = ::fork();
    if (child < 0) {
        ::close(pipefd[0]);
        ::close(pipefd[1]);
        return false;
    }
    if (child == 0) {
        ::close(pipefd[0]);
        if (::setsid() < 0) {
            const int error = errno;
            (void)!::write(pipefd[1], &error, sizeof(error));
            ::_exit(127);
        }
        const pid_t grandchild = ::fork();
        if (grandchild < 0) {
            const int error = errno;
            (void)!::write(pipefd[1], &error, sizeof(error));
            ::_exit(127);
        }
        if (grandchild > 0)
            ::_exit(0);
        ::execv(executable.constData(), argv.data());
        const int error = errno;
        (void)!::write(pipefd[1], &error, sizeof(error));
        ::_exit(127);
    }
    ::close(pipefd[1]);
    int status = 0;
    while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    int launchError = 0;
    ssize_t received = 0;
    do {
        received = ::read(pipefd[0], &launchError, sizeof(launchError));
    } while (received < 0 && errno == EINTR);
    ::close(pipefd[0]);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0
        && received == 0;
}

// Run one executable file directly from its own folder. The path is already
// raw bytes, so execv receives the exact inode name. The child is detached
// like any other launched application and launch errors remain observable.
bool spawnExecutableDetached(const QByteArray &path)
{
    if (path.isEmpty() || path[0] != '/')
        return false;
    const QByteArray folder = parentRawPath(path);
    std::vector<char *> argv;
    argv.push_back(const_cast<char *>(path.constData()));
    argv.push_back(nullptr);

    int pipefd[2];
    if (::pipe2(pipefd, O_CLOEXEC) != 0)
        return false;
    const pid_t child = ::fork();
    if (child < 0) {
        ::close(pipefd[0]);
        ::close(pipefd[1]);
        return false;
    }
    if (child == 0) {
        ::close(pipefd[0]);
        if (::setsid() < 0) {
            const int error = errno;
            (void)!::write(pipefd[1], &error, sizeof(error));
            ::_exit(127);
        }
        const pid_t grandchild = ::fork();
        if (grandchild < 0) {
            const int error = errno;
            (void)!::write(pipefd[1], &error, sizeof(error));
            ::_exit(127);
        }
        if (grandchild > 0)
            ::_exit(0);
        if (::chdir(folder.constData()) != 0) {
            const int error = errno;
            (void)!::write(pipefd[1], &error, sizeof(error));
            ::_exit(127);
        }
        ::execv(path.constData(), argv.data());
        const int error = errno;
        (void)!::write(pipefd[1], &error, sizeof(error));
        ::_exit(127);
    }
    ::close(pipefd[1]);
    int status = 0;
    while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    int launchError = 0;
    ssize_t received = 0;
    do {
        received = ::read(pipefd[0], &launchError, sizeof(launchError));
    } while (received < 0 && errno == EINTR);
    ::close(pipefd[0]);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0
        && received == 0;
}

// GNU coreutils does not ship a linkable shred library, so the executable is
// the in-process backend's worker: argv is passed without a shell and read by
// the backend itself. PATH wins so a user-installed coreutils is honored; the
// standard directories cover a service environment whose PATH omits sbin.
bool findShredProgram(QByteArray *program)
{
    QString found = QStandardPaths::findExecutable(QStringLiteral("shred"));
    if (found.isEmpty()) {
        const QStringList fallbacks = {
            QStringLiteral("/usr/bin/shred"),
            QStringLiteral("/bin/shred"),
            QStringLiteral("/usr/sbin/shred"),
            QStringLiteral("/sbin/shred"),
            QStringLiteral("/usr/local/bin/shred"),
        };
        for (const QString &candidate : fallbacks) {
            const QFileInfo info(candidate);
            if (info.isFile() && info.isExecutable()) {
                found = candidate;
                break;
            }
        }
    }
    if (found.isEmpty())
        return false;
    *program = QFile::encodeName(found);
    return true;
}

// The size forms GNU shred accepts: bytes, or a scale letter with an optional
// uppercase B/iB suffix (K, KB, KiB, M, G and the rest up to E).
bool shredSizeValid(const QString &size)
{
    static const QRegularExpression pattern(
        QStringLiteral("^[0-9]+(?:[KMGTPEkmgtpe](?:i?B)?|[bB])?$"));
    return pattern.match(size).hasMatch();
}

struct ShredProcessOutcome {
    bool started = false;
    bool succeeded = false;
    bool cancelled = false;
    bool failedToStart = false;
    QByteArray stderrText;
};

// First diagnostic line with shred's program prefix and the target path
// removed, so a failure card reads "failed to open for writing: Permission
// denied" instead of repeating the file name the card already shows.
QString shredErrorText(const QByteArray &stderrText, const QByteArray &rawPath)
{
    QString text = QString::fromLocal8Bit(stderrText).trimmed();
    if (text.isEmpty())
        return QStringLiteral("shred could not overwrite this file");
    const int newline = text.indexOf(QLatin1Char('\n'));
    if (newline >= 0)
        text = text.left(newline).trimmed();
    if (text.startsWith(QLatin1String("shred: ")))
        text = text.mid(7);
    const QString prefix = displayPathText(rawPath) + QStringLiteral(": ");
    if (text.startsWith(prefix))
        text = text.mid(prefix.length());
    return text.isEmpty() ? QStringLiteral("shred could not overwrite this file") : text;
}

// Run one shred invocation to completion, capturing stderr and killing the
// child on cancellation. stdout and stdin are /dev/null; the CLOEXEC error
// pipe reports exec failures before the process exists. The parent polls
// stderr every 40 ms so a chatty child can never block on a full pipe and
// cancellation lands promptly.
ShredProcessOutcome runShredProcess(const QByteArray &program,
                                    const std::vector<QByteArray> &args,
                                    const CancelToken &cancel)
{
    ShredProcessOutcome outcome;
    std::vector<char *> argv;
    argv.reserve(args.size() + 2);
    argv.push_back(const_cast<char *>(program.constData()));
    for (const QByteArray &argument : args)
        argv.push_back(const_cast<char *>(argument.constData()));
    argv.push_back(nullptr);

    // errPipe reports a failed exec: it closes by itself when exec succeeds,
    // and carries errno when it does not. outPipe is the stderr of shred.
    int errPipe[2] = {-1, -1};
    int outPipe[2] = {-1, -1};
    if (::pipe2(errPipe, O_CLOEXEC) != 0) {
        outcome.failedToStart = true;
        return outcome;
    }
    if (::pipe2(outPipe, O_CLOEXEC) != 0) {
        ::close(errPipe[0]);
        ::close(errPipe[1]);
        outcome.failedToStart = true;
        return outcome;
    }
    const pid_t child = ::fork();
    if (child < 0) {
        ::close(errPipe[0]);
        ::close(errPipe[1]);
        ::close(outPipe[0]);
        ::close(outPipe[1]);
        outcome.failedToStart = true;
        return outcome;
    }
    if (child == 0) {
        ::close(errPipe[0]);
        ::close(outPipe[0]);
        const int nullFd = ::open("/dev/null", O_RDWR);
        if (nullFd >= 0) {
            ::dup2(nullFd, STDIN_FILENO);
            ::dup2(nullFd, STDOUT_FILENO);
            if (nullFd > STDERR_FILENO)
                ::close(nullFd);
        }
        ::dup2(outPipe[1], STDERR_FILENO);
        if (outPipe[1] > STDERR_FILENO)
            ::close(outPipe[1]);
        ::execv(program.constData(), argv.data());
        const int error = errno;
        (void)!::write(errPipe[1], &error, sizeof(error));
        ::_exit(127);
    }
    outcome.started = true;
    ::close(errPipe[1]);
    ::close(outPipe[1]);
    const int pipeFlags = ::fcntl(outPipe[0], F_GETFL, 0);
    if (pipeFlags >= 0)
        ::fcntl(outPipe[0], F_SETFL, pipeFlags | O_NONBLOCK);

    constexpr qsizetype maxStderr = 8192;
    QByteArray captured;
    char buffer[2048];
    const auto drain = [&]() {
        for (;;) {
            const ssize_t got = ::read(outPipe[0], buffer, sizeof(buffer));
            if (got > 0) {
                if (captured.size() < maxStderr) {
                    const qsizetype room = maxStderr - captured.size();
                    captured.append(buffer, int(std::min<ssize_t>(got, room)));
                }
                continue;
            }
            if (got < 0 && errno == EINTR)
                continue;
            break;
        }
    };

    int status = 0;
    bool reaped = false;
    bool statusKnown = false;
    bool cancelSent = false;
    bool killSent = false;
    QElapsedTimer cancelClock;
    while (!reaped) {
        drain();
        if (!cancelSent && cancel.cancelled()) {
            cancelSent = true;
            cancelClock.start();
            ::kill(child, SIGTERM);
        // Give shred half a second to stop by itself.
        } else if (cancelSent && !killSent && cancelClock.elapsed() >= 500) {
            killSent = true;
            ::kill(child, SIGKILL);
        }
        const pid_t waited = ::waitpid(child, &status, WNOHANG);
        if (waited == child) {
            reaped = true;
            statusKnown = true;
            break;
        }
        if (waited < 0 && errno != EINTR) {
            reaped = true;
            break;
        }
        struct pollfd descriptor;
        descriptor.fd = outPipe[0];
        descriptor.events = POLLIN;
        descriptor.revents = 0;
        ::poll(&descriptor, 1, 40);
    }
    drain();

    int launchError = 0;
    ssize_t received = 0;
    do {
        received = ::read(errPipe[0], &launchError, sizeof(launchError));
    } while (received < 0 && errno == EINTR);
    ::close(errPipe[0]);
    ::close(outPipe[0]);

    if (received > 0) {
        outcome.failedToStart = true;
        return outcome;
    }
    if (statusKnown && WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        outcome.succeeded = true;
        return outcome;
    }
    if (cancelSent || cancel.cancelled()) {
        outcome.cancelled = true;
        return outcome;
    }
    outcome.stderrText = std::move(captured);
    return outcome;
}

// Keep-both names must retain the original bytes, including non-UTF-8 ones.
QByteArray taggedName(const QByteArray &name, const QByteArray &tag)
{
    const auto dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.size() - 1)
        return name + tag;
    return name.left(dot) + tag + name.mid(dot);
}

QByteArray uniqueTarget(const QByteArray &directory, const QByteArray &name)
{
    for (int i = 1; i <= 10000; ++i) {
        const QByteArray candidate = joinRawPath(directory, i == 1 ? name
            : taggedName(name, QByteArrayLiteral(" (") + QByteArray::number(i) + ')'));
        if (!exists(candidate))
            return candidate;
    }
    return {};
}

// ------------------------------------------------------------------- search

struct SearchResult {
    QVector<EntryFacts> rows;
    QVector<EntryFacts> pending;
    qint64 count = 0;
    qint64 visited = 0;
    bool truncated = false;
    bool published = false;
    bool streaming = false;
    FsBackend::ChunkSink sink;
    QElapsedTimer clock;
    GitSignProbe gitSigns;

    void publish(bool flush)
    {
        if (!streaming || sink == nullptr || pending.isEmpty())
            return;
        constexpr qint64 nextBatch = 160;
        const qint64 threshold = published ? nextBatch : 1;
        if (!flush && pending.size() < threshold && clock.elapsed() < 60)
            return;
        QVector<EntryFacts> batch = std::move(pending);
        pending.clear();
        sink(std::move(batch));
        published = true;
        clock.restart();
    }
};

void searchDirectory(Directory &directory, const QByteArray &path,
                     const QByteArray &relativeRaw, const QString &relative,
                     int depth, const QString &query, bool showHidden, int limit,
                     SearchResult &result, const CancelToken &cancel)
{
    constexpr qint64 visitLimit = 250000;
    if (cancel.cancelled())
        return;
    const qint64 remaining = visitLimit - result.visited;
    if (remaining <= 0 || result.count >= limit) {
        result.truncated = true;
        return;
    }

    // The root is walked incrementally. Materializing every name first made a
    // 100 000-entry root take as long as the whole search before the first
    // match could leave the process; streaming readdir order removes that
    // pre-pass without changing the visit accounting.
    QByteArray name;
    unsigned char type = DT_UNKNOWN;
    while (!cancel.cancelled() && directory.next(&name, &type)) {
        if (result.count >= limit || result.visited >= visitLimit) {
            result.truncated = true;
            return;
        }
        ++result.visited;

        if (!showHidden && name.startsWith('.'))
            continue;

        // The query matches the entry's path relative to the search root, so
        // a folder name in the middle of the path selects the entries beneath
        // it and the result's subtext can show where the hit is.
        const QString entryName = displayNameText(name);
        const QString entryRelative = relative.isEmpty()
            ? entryName
            : relative + QLatin1Char('/') + entryName;
        const QByteArray entryRaw = relativeRaw.isEmpty()
            ? name : relativeRaw + '/' + name;
        if (entryRelative.contains(query, Qt::CaseInsensitive)) {
            EntryFacts facts;
            if (describeAt(directory.fd(), path, name, &facts, nullptr)) {
                // The name carries its own dotfile bit; a plain name inside a
                // dotfile folder inherits that subtree's hidden state so the
                // window's local filter hides both.
                facts.hidden = facts.hidden || hiddenPath(entryRelative);
                applyGitSigns(result.gitSigns, entryRaw, &facts);
                if (result.streaming) {
                    result.pending.append(facts);
                    ++result.count;
                    result.publish(false);
                } else {
                    result.rows.append(facts);
                    ++result.count;
                }
            }
        }

        bool isDirectory = type == DT_DIR;
        if (type == DT_UNKNOWN) {
            FileStat stat;
            if (statAt(directory.fd(), name.constData(), false, &stat, nullptr))
                isDirectory = stat.isDir();
        }
        if (!isDirectory || name == QByteArrayLiteral(".git")
            || name == QByteArrayLiteral("node_modules"))
            continue;
        if (depth >= 48) {
            result.truncated = true;
            continue;
        }
        Directory child = Directory::openAt(directory.fd(), name, nullptr, false);
        if (child.isOpen())
            searchDirectory(child, joinRawPath(path, name), entryRaw, entryRelative,
                            depth + 1, query, showHidden, limit, result, cancel);
        else
            result.truncated = true;
    }
    if (directory.error())
        result.truncated = true;
}

// -------------------------------------------------------------------- trash

struct TrashPaths {
    QByteArray files;
    QByteArray info;
};

TrashPaths trashPaths()
{
    QString dataHome = qEnvironmentVariable("XDG_DATA_HOME");
    if (dataHome.isEmpty())
        dataHome = QDir::homePath() + QStringLiteral("/.local/share");
    const QByteArray root = (dataHome + QStringLiteral("/Trash")).toUtf8();
    return {root + QByteArrayLiteral("/files"), root + QByteArrayLiteral("/info")};
}

QByteArray trashInfoFor(const QByteArray &trashFile)
{
    return joinRawPath(trashPaths().info, nameRawPath(trashFile) + QByteArrayLiteral(".trashinfo"));
}

// The Places row only needs to know whether the Trash holds anything, so this
// stops at the first record instead of reading every item the way the Trash
// view does. The info directory is the source of truth: a record exists for
// each trashed item, including ones whose payload was already removed.
bool trashHasEntries()
{
    Directory directory = Directory::open(trashPaths().info, nullptr);
    if (!directory.isOpen())
        return false;
    QByteArray name;
    unsigned char type = DT_UNKNOWN;
    while (directory.next(&name, &type)) {
        if (name.endsWith(QByteArrayLiteral(".trashinfo")))
            return true;
    }
    return false;
}

struct TrashRecord {
    QByteArray originalPath;
    qint64 deleted = 0;
};

TrashRecord readTrashRecord(const QByteArray &path)
{
    TrashRecord record;
    const int fd = ::open(path.constData(), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0)
        return {};
    struct stat status;
    if (::fstat(fd, &status) != 0 || !S_ISREG(status.st_mode)) {
        ::close(fd);
        return {};
    }
    // Paths can occupy three bytes per encoded byte. Bound malformed records
    // without depending on the size reported by the filesystem.
    constexpr qsizetype maxRecord = 64 * 1024;
    QByteArray text;
    char chunk[4096];
    ssize_t count;
    do {
        count = ::read(fd, chunk, sizeof(chunk));
        if (count > 0) {
            text.append(chunk, int(count));
            if (text.size() > maxRecord)
                break;
        }
    } while (count > 0);
    ::close(fd);
    if (count < 0 || text.size() > maxRecord)
        return {};
    for (const QByteArray &line : text.split('\n')) {
        if (line.startsWith("Path="))
            decodeTrashPath(line.mid(5).trimmed(), &record.originalPath);
        if (line.startsWith("DeletionDate="))
            record.deleted = QDateTime::fromString(QString::fromUtf8(line.mid(13)).trimmed(),
                                                   Qt::ISODate).toMSecsSinceEpoch();
    }
    return record;
}

} // namespace

class StagedOutput {
public:
    StagedOutput(const QByteArray &destination, int fd, const QString &name,
                 const QByteArray &source, const QJsonValue &requestId)
        : destination(destination), canonical(canonicalRawPath(destination)),
          fd(fd), name(name), source(source), requestId(requestId) {}
    ~StagedOutput() { ::close(fd); }

    const QByteArray destination;
    const QByteArray canonical;
    const int fd;
    const QString name;
    const QByteArray source;
    const QJsonValue requestId;

    static QByteArray canonicalRawPath(const QByteArray &path)
    {
        char buffer[PATH_MAX];
        const char *result = ::realpath(path.constData(), buffer);
        return result != nullptr ? QByteArray(result) : QByteArray();
    }
};

// Workers lend the Browse lane a descriptor to private output. The registry
// outlives all lanes, including when a writer is unwinding during shutdown.
class StagedOutputs {
public:
    ~StagedOutputs()
    {
        if (wakeFd >= 0)
            ::close(wakeFd);
    }

    std::shared_ptr<const StagedOutput> observe(const QByteArray &destination, int fd,
                                                const QString &name, const QByteArray &source,
                                                const QJsonValue &requestId)
    {
        if (wakeFd < 0 || fd < 0)
            return {};
        const int duplicate = ::fcntl(fd, F_DUPFD_CLOEXEC, 0);
        if (duplicate < 0)
            return {};
        auto output = std::make_shared<const StagedOutput>(
            destination, duplicate, name, source, requestId);
        {
            const std::lock_guard lock(_mutex);
            _outputs.emplace_back(++_sequence, output);
        }
        ::eventfd_write(wakeFd, 1);
        return output;
    }

    using Active = std::vector<std::pair<quint64, std::shared_ptr<const StagedOutput>>>;
    Active active()
    {
        const std::lock_guard lock(_mutex);
        Active result;
        std::erase_if(_outputs, [&result](const auto &entry) {
            auto output = entry.second.lock();
            if (!output)
                return true;
            result.emplace_back(entry.first, std::move(output));
            return false;
        });
        return result;
    }

    const int wakeFd = ::eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);

private:
    std::mutex _mutex;
    quint64 _sequence = 0;
    std::vector<std::pair<quint64, std::weak_ptr<const StagedOutput>>> _outputs;
};

class DirectoryWatcher : public QObject {
public:
    DirectoryWatcher(FsBackend::ListingEventSink &emitListing, StagedOutputs &outputs)
        : _emitListing(emitListing), _outputs(outputs)
    {
        _flush.setSingleShot(true);
        _flush.setInterval(250);
        connect(&_flush, &QTimer::timeout, this, [this] { publish(); });
        if (_fd >= 0) {
            _notifier.emplace(_fd, QSocketNotifier::Read, this);
            connect(&*_notifier, &QSocketNotifier::activated, this, [this] { readChanges(); });
        }
        _sampleOutputs.setSingleShot(true);
        _sampleOutputs.setInterval(250);
        connect(&_sampleOutputs, &QTimer::timeout, this, [this] { publishOutputs(); });
        if (_outputs.wakeFd >= 0) {
            _outputNotifier.emplace(_outputs.wakeFd, QSocketNotifier::Read, this);
            connect(&*_outputNotifier, &QSocketNotifier::activated, this, [this] {
                eventfd_t count;
                if (::eventfd_read(_outputs.wakeFd, &count) == 0 && !_sampleOutputs.isActive())
                    publishOutputs();
            });
        }
    }

    ~DirectoryWatcher() override
    {
        _notifier.reset();
        if (_fd >= 0)
            ::close(_fd);
    }

    // Slots are named by the client ("main"/"split" per window, namespaced
    // by the window that owns them), so every open window watches its own
    // two directories on the one inotify instance. An empty path retires
    // the slot. The kernel hands back the same descriptor for a path
    // several slots watch, so a descriptor is removed only when its last
    // slot lets go of it.
    void watch(const QByteArray &path, const QString &slotName)
    {
        constexpr uint32_t mask = IN_ONLYDIR | IN_CREATE | IN_DELETE | IN_MOVED_FROM
            | IN_MOVED_TO | IN_MOVE_SELF | IN_DELETE_SELF | IN_MODIFY | IN_ATTRIB;
        const QString key = slotName.isEmpty() ? QStringLiteral("main") : slotName;
        const int descriptor = _fd < 0 || path.isEmpty() ? -1
            : ::inotify_add_watch(_fd, path.constData(), mask);
        Slot &slot = _slots[key];
        bool descriptorShared = false;
        bool pathShared = false;
        for (auto it = _slots.cbegin(); it != _slots.cend(); ++it) {
            if (it.key() == key)
                continue;
            if (slot.descriptor >= 0 && it.value().descriptor == slot.descriptor)
                descriptorShared = true;
            if (!slot.path.isEmpty() && it.value().path == slot.path)
                pathShared = true;
        }
        if (slot.descriptor >= 0 && slot.descriptor != descriptor && !descriptorShared)
            ::inotify_rm_watch(_fd, slot.descriptor);
        if (slot.path != path && !pathShared && !slot.path.isEmpty()) {
            _pending.remove(slot.path);
            if (_publishedOutputs.remove(slot.path))
                emitOutputs(slot.path, {});
        }
        if (path.isEmpty()) {
            _slots.remove(key);
            syncGitWatches();
            return;
        }
        const QByteArray canonical = slot.path == path && slot.descriptor == descriptor
            ? slot.canonical
            : StagedOutput::canonicalRawPath(path);
        QVector<QByteArray> gitDirs;
        QByteArray gitKey;
        if (gitSignWatchDirs(path, &gitDirs) && !gitDirs.isEmpty())
            gitKey = gitDirs.first();
        slot = {path, canonical, descriptor, gitKey, gitDirs};
        syncGitWatches();
        if (!_sampleOutputs.isActive())
            _sampleOutputs.start();
    }

private:
    struct Slot {
        QByteArray path;
        QByteArray canonical;
        int descriptor = -1;
        // Repository metadata watched for live git signs, keyed by gitdir.
        QByteArray gitKey;
        QVector<QByteArray> gitDirs;
    };

    struct Changes {
        QSet<QByteArray> names;
        bool relist = false;
    };

    struct StagedSample {
        FileStat stat;
        ListingEntry entry;
    };

    FsBackend::ListingEventSink &_emitListing;
    StagedOutputs &_outputs;
    int _fd = ::inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    std::optional<QSocketNotifier> _notifier;
    std::optional<QSocketNotifier> _outputNotifier;
    QTimer _flush{this};
    QTimer _sampleOutputs{this};
    QHash<QString, Slot> _slots;
    QHash<QByteArray, int> _gitDirWatch;
    QHash<int, QByteArray> _gitDescriptorKeys;
    QHash<QByteArray, Changes> _pending;
    QHash<QByteArray, QVector<ListingEntry>> _publishedOutputs;
    QHash<QString, StagedSample> _stagedSamples;

    static bool sameEntries(const QVector<ListingEntry> &a, const QVector<ListingEntry> &b)
    {
        if (a.size() != b.size())
            return false;
        for (qsizetype i = 0; i < a.size(); ++i) {
            if (!listingEntryEquals(a.at(i), b.at(i)))
                return false;
        }
        return true;
    }

    void emitOutputs(const QByteArray &path, const QVector<ListingEntry> &entries)
    {
        if (!_emitListing)
            return;
        ListingStagedOutputsEvent event;
        event.path = displayPathText(path);
        event.pathKey = QString::fromLatin1(pathKeyOf(path));
        event.entries = entries;
        _emitListing(event);
    }

    void appendStagedEntry(QVector<ListingEntry> &rows, QHash<QString, StagedSample> &samples,
                           quint64 id, const StagedOutput &output, int fd,
                           const QByteArray &source, const QString &name)
    {
        const QString path = QStringLiteral("pending:/%1/%2").arg(id).arg(name);
        const auto sampled = samples.constFind(path);
        if (sampled != samples.constEnd()) {
            rows.append(sampled->entry);
            return;
        }

        FileStat stat;
        const bool ok = source.isEmpty() ? statFd(fd, &stat, nullptr)
            : statAt(fd, source.constData(), false, &stat, nullptr);
        if (!ok)
            return;
        const auto previous = _stagedSamples.constFind(path);
        if (previous != _stagedSamples.constEnd() && previous->stat == stat) {
            rows.append(previous->entry);
            samples.insert(path, previous.value());
            return;
        }

        ListingEntry entry;
        entry.standard = true;
        describeStaged(fd, source, name, path, stat, &entry.facts);
        entry.hasPending = true;
        entry.pending = true;
        entry.hasRequestId = !output.requestId.isUndefined();
        entry.requestId = output.requestId;
        entry.hasOutputPath = true;
        entry.outputPath = displayPathText(joinRawPath(output.destination, name.toUtf8()));
        rows.append(entry);
        samples.insert(path, {stat, entry});
    }

    void publishOutputs()
    {
        const auto active = _outputs.active();
        QHash<QString, StagedSample> samples;
        bool observing = false;
        QSet<QByteArray> seenPaths;
        for (auto it = _slots.cbegin(); it != _slots.cend(); ++it) {
            const Slot &slot = it.value();
            // Several windows may watch one folder; its staged rows are
            // published once per path, not once per slot.
            if (slot.path.isEmpty() || seenPaths.contains(slot.path))
                continue;
            seenPaths.insert(slot.path);
            QVector<ListingEntry> rows;
            for (const auto &[id, output] : active) {
                if (slot.path != output->destination
                    && (slot.canonical.isEmpty() || slot.canonical != output->canonical))
                    continue;
                observing = true;
                if (output->name.isEmpty()) {
                    Directory directory = Directory::openAt(output->fd, QByteArrayLiteral("."), nullptr);
                    QByteArray name;
                    unsigned char type;
                    while (rows.size() < 20000 && directory.next(&name, &type))
                        appendStagedEntry(rows, samples, id, *output, directory.fd(), name,
                                          displayNameText(name));
                } else {
                    appendStagedEntry(rows, samples, id, *output, output->fd, output->source,
                                      output->name);
                }
            }
            if (!sameEntries(rows, _publishedOutputs.value(slot.path))) {
                if (rows.isEmpty())
                    _publishedOutputs.remove(slot.path);
                else
                    _publishedOutputs.insert(slot.path, rows);
                emitOutputs(slot.path, rows);
            }
        }
        _stagedSamples = std::move(samples);
        if (observing)
            _sampleOutputs.start();
    }

    bool descriptorInUseBySlot(int descriptor) const
    {
        for (auto it = _slots.cbegin(); it != _slots.cend(); ++it) {
            if (it.value().descriptor == descriptor)
                return true;
        }
        return false;
    }

    void syncGitWatches()
    {
        QHash<QByteArray, QByteArray> desired;
        for (auto it = _slots.cbegin(); it != _slots.cend(); ++it) {
            const Slot &slot = it.value();
            if (slot.gitKey.isEmpty())
                continue;
            for (const QByteArray &dir : slot.gitDirs)
                desired.insert(dir, slot.gitKey);
        }
        for (auto it = _gitDirWatch.begin(); it != _gitDirWatch.end();) {
            if (!desired.contains(it.key())) {
                const int descriptor = it.value();
                _gitDescriptorKeys.remove(descriptor);
                if (_fd >= 0 && descriptor >= 0 && !descriptorInUseBySlot(descriptor))
                    ::inotify_rm_watch(_fd, descriptor);
                it = _gitDirWatch.erase(it);
            } else {
                ++it;
            }
        }
        constexpr uint32_t gitMask = IN_ONLYDIR | IN_CREATE | IN_DELETE
            | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE | IN_MODIFY
            | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF;
        for (auto it = desired.cbegin(); it != desired.cend(); ++it) {
            const auto existing = _gitDirWatch.constFind(it.key());
            if (existing != _gitDirWatch.cend()) {
                _gitDescriptorKeys.insert(existing.value(), it.value());
                continue;
            }
            if (_fd < 0)
                continue;
            const int descriptor = ::inotify_add_watch(_fd, it.key().constData(), gitMask);
            if (descriptor < 0)
                continue;
            _gitDirWatch.insert(it.key(), descriptor);
            _gitDescriptorKeys.insert(descriptor, it.value());
        }
    }

    void readChanges()
    {
        alignas(inotify_event) char buffer[16 * 1024];
        const ssize_t count = ::read(_fd, buffer, sizeof(buffer));
        for (ssize_t offset = 0; offset < count;) {
            const auto &event = *reinterpret_cast<const inotify_event *>(buffer + offset);
            offset += sizeof(event) + event.len;
            const bool overflow = event.mask & IN_Q_OVERFLOW;
            const bool retired = event.mask & (IN_MOVE_SELF | IN_DELETE_SELF | IN_UNMOUNT | IN_IGNORED);
            const bool relist = overflow || retired || !event.len;
            const auto gitKey = !overflow && event.wd >= 0
                ? _gitDescriptorKeys.constFind(event.wd)
                : _gitDescriptorKeys.cend();
            if (gitKey != _gitDescriptorKeys.cend()) {
                for (auto slotIt = _slots.begin(); slotIt != _slots.end(); ++slotIt) {
                    if (slotIt.value().gitKey != gitKey.value())
                        continue;
                    Changes &changes = _pending[slotIt.value().path];
                    changes.relist = true;
                    changes.names.clear();
                }
                if (event.mask & IN_IGNORED) {
                    _gitDescriptorKeys.remove(event.wd);
                    for (auto watchIt = _gitDirWatch.begin(); watchIt != _gitDirWatch.end();) {
                        if (watchIt.value() == event.wd)
                            watchIt = _gitDirWatch.erase(watchIt);
                        else
                            ++watchIt;
                    }
                }
            }
            for (auto slotIt = _slots.begin(); slotIt != _slots.end(); ++slotIt) {
                Slot &slot = slotIt.value();
                if (slot.descriptor < 0 || (!overflow && slot.descriptor != event.wd))
                    continue;
                Changes &changes = _pending[slot.path];
                if (retired)
                    slot.descriptor = -1;
                if (changes.relist)
                    continue;
                if (!relist)
                    changes.names.insert(QByteArray(event.name));
                if (relist || changes.names.size() > 128) {
                    changes.relist = true;
                    changes.names.clear();
                }
            }
            if (event.mask & IN_MOVE_SELF)
                ::inotify_rm_watch(_fd, event.wd);
        }
        // A trailing-edge debounce would starve a file with continuous writes.
        if (!_pending.isEmpty() && !_flush.isActive())
            _flush.start();
    }

    void publish()
    {
        const auto batch = std::exchange(_pending, {});
        for (auto it = batch.cbegin(); it != batch.cend(); ++it) {
            const QByteArray &path = it.key();
            ListingChangedEvent event;
            event.path = displayPathText(path);
            event.pathKey = QString::fromLatin1(pathKeyOf(path));
            if (!it->relist)
                appendUpdates(event, path, it->names);
            if (_emitListing)
                _emitListing(event);
        }
    }

    static void appendUpdates(ListingChangedEvent &event, const QByteArray &path,
                              const QSet<QByteArray> &names)
    {
        const Directory directory = Directory::open(path, nullptr);
        if (!directory.isOpen())
            return;
        QVector<ListingEntry> entries;
        QStringList removed;
        for (const QByteArray &name : names) {
            EntryFacts facts;
            int error = 0;
            if (!describeAt(directory.fd(), path, name, &facts, &error, true)) {
                if (error != ENOENT)
                    return;
                removed.append(QString::fromLatin1(pathKeyOf(joinRawPath(path, name))));
                continue;
            }
            if (facts.isRegular && facts.links > 1)
                return; // A hard-link alias needs a fresh listing.
            ListingEntry entry;
            entry.facts = facts;
            entries.append(entry);
        }
        event.hasUpdate = true;
        event.entries = std::move(entries);
        event.removed = std::move(removed);
        struct statvfs space;
        if (::fstatvfs(directory.fd(), &space) == 0) {
            event.hasFreeBytes = true;
            event.freeBytes = qint64(space.f_bavail * space.f_frsize);
        }
    }
};

FsBackend::FsBackend(Emitter emitter, ListingEventSink listingEvents)
    : _emitter(std::move(emitter))
    , _listingEvents(std::move(listingEvents))
    , _templates([this](const QJsonObject &event) {
        if (_emitter)
            _emitter(event);
    })
    , _devices([this](const QJsonObject &event) {
        if (_emitter)
            _emitter(event);
    })
    , _bulkRename([this](const QJsonObject &event) {
        if (_emitter)
            _emitter(event);
    })
    , _stagedOutputs(std::make_unique<StagedOutputs>())
    , _watcher(new DirectoryWatcher(_listingEvents, *_stagedOutputs))
{
}

FsBackend::~FsBackend()
{
    // After attachWatcher the Browse worker owns the watcher and Qt destroys
    // it with its thread. Without an attach (a unit harness) this is still the
    // creating thread and the plain delete is correct.
    if (_watcher != nullptr && !_watcherAttached)
        delete _watcher;
}

void FsBackend::attachWatcher(QThread &thread)
{
    QObject::connect(&thread, &QThread::finished, _watcher, &QObject::deleteLater);
    _watcher->moveToThread(&thread);
    _watcherAttached = true;
}

bool FsBackend::usesAdminSession(const QString &command, const QJsonObject &request)
{
    return DeviceService::usesAdminSession(command, request);
}

Reply FsBackend::handle(const QJsonObject &request, const CancelToken &cancel,
                        const ChunkSink &stream)
{
    const QString command = request.value(QStringLiteral("cmd")).toString();
    if (command == QLatin1String("archiveCapabilities"))
        return ArchiveService::capabilities();
    if (command == QLatin1String("archiveAccess"))
        return ArchiveService::access(request);
    if (command == QLatin1String("archiveResolve"))
        return _trashExtractedArchive(_extraction.resolve(request, cancel), cancel);
    if (command == QLatin1String("archiveDiscard"))
        return _extraction.discard(request);
    if (command == QLatin1String("bulkRenamePreview")
        || command == QLatin1String("bulkRename")
        || command == QLatin1String("bulkRenameUndo")) {
        // Bulk rename is a POSIX operation over raw path bytes. A remote,
        // virtual or archive location has no lossless byte identity here, and
        // its rename primitive cannot promise no-overwrite semantics.
        const QString root = requestFieldText(request, QStringLiteral("root"));
        if (RemoteService::isRemoteUri(root)
            || DeviceService::isAdminPath(root))
            return Reply::fail(QStringLiteral("unsupported"),
                QStringLiteral("Bulk rename is available for local folders only"));
        if (command == QLatin1String("bulkRenamePreview"))
            return _bulkRename.preview(request, cancel);
        if (command == QLatin1String("bulkRenameUndo"))
            return _bulkRename.undo(request, cancel);
        return _bulkRename.execute(request, cancel);
    }
    if (command == QLatin1String("gitSigns")) {
        QByteArray root;
        Reply failure;
        if (!requestPath(request, "root", "rootKey", &root, &failure))
            return failure;
        if (RemoteService::isRemoteUri(displayPathText(root))
            || DeviceService::isAdminPath(displayPathText(root))) {
            return Reply::ok(QJsonObject{
                {QStringLiteral("available"), false},
                {QStringLiteral("entries"), QJsonObject{}},
                {QStringLiteral("summary"), QJsonObject{}},
            });
        }
        GitSignProbe probe;
        probeGitSigns(root, cancel, kGitSignsDeadlineMs, &probe);
        QJsonObject entries;
        if (probe.available) {
            QSet<QByteArray> paths;
            auto addPaths = [&paths](const QHash<QByteArray, quint16> &map) {
                for (auto it = map.cbegin(); it != map.cend(); ++it)
                    paths.insert(it.key());
            };
            addPaths(probe.exact);
            addPaths(probe.aggregate);
            addPaths(probe.staged.exact);
            addPaths(probe.staged.aggregate);
            addPaths(probe.unstaged.exact);
            addPaths(probe.unstaged.aggregate);
            for (const QByteArray &key : paths) {
                if (!probe.relPrefix.isEmpty()
                    && key != probe.relPrefix
                    && !key.startsWith(probe.relPrefix + '/'))
                    continue;
                QByteArray relative = key;
                if (!probe.relPrefix.isEmpty()) {
                    if (key == probe.relPrefix)
                        continue;
                    relative = key.mid(probe.relPrefix.size() + 1);
                }
                if (relative.isEmpty())
                    continue;
                const bool isDir = probe.aggregate.contains(key)
                    || probe.staged.aggregate.contains(key)
                    || probe.unstaged.aggregate.contains(key);
                const quint16 status = quint16(probe.exact.value(key, GitSignNone)
                    | probe.aggregate.value(key, GitSignNone));
                const quint16 staged = quint16(
                    probe.staged.exact.value(key, GitSignNone)
                    | probe.staged.aggregate.value(key, GitSignNone));
                const quint16 unstaged = quint16(
                    probe.unstaged.exact.value(key, GitSignNone)
                    | probe.unstaged.aggregate.value(key, GitSignNone));
                if (status == GitSignNone && staged == GitSignNone
                    && unstaged == GitSignNone)
                    continue;
                // Address the entry through the folder the user opened, not
                // the resolved workdir: a repository reached through a symlink
                // keeps its visible path identity.
                const QByteArray absolute = root == "/"
                    ? QByteArrayLiteral("/") + relative
                    : root + '/' + relative;
                QJsonObject item;
                item.insert(QStringLiteral("path"), displayPathText(absolute));
                item.insert(QStringLiteral("name"), displayNameText(nameRawPath(absolute)));
                item.insert(QStringLiteral("gitStatus"), int(status));
                item.insert(QStringLiteral("gitStaged"), int(staged));
                item.insert(QStringLiteral("gitUnstaged"), int(unstaged));
                item.insert(QStringLiteral("gitCounts"),
                            gitSignCountsText(probe, relative, isDir, status));
                item.insert(QStringLiteral("gitStagedCounts"),
                            gitStagedCountsText(probe, relative, isDir, staged));
                item.insert(QStringLiteral("gitUnstagedCounts"),
                            gitUnstagedCountsText(probe, relative, isDir, unstaged));
                entries.insert(QString::fromLatin1(pathKeyOf(absolute)), item);
            }
        }
        QJsonObject summary{
            {QStringLiteral("staged"), double(probe.summary.staged)},
            {QStringLiteral("unstaged"), double(probe.summary.unstaged)},
            {QStringLiteral("untracked"), double(probe.summary.untracked)},
            {QStringLiteral("conflicts"), double(probe.summary.conflicts)},
            {QStringLiteral("restorable"), double(probe.summary.restorable)},
        };
        return Reply::ok(QJsonObject{{QStringLiteral("available"), probe.available},
                                     {QStringLiteral("entries"), entries},
                                     {QStringLiteral("summary"), summary}});
    }
    if (command == QLatin1String("gitStage")
        || command == QLatin1String("gitUnstage")
        || command == QLatin1String("gitDiscard")
        || command == QLatin1String("gitRestore")
        || command == QLatin1String("gitStageAll")
        || command == QLatin1String("gitUnstageAll")
        || command == QLatin1String("gitDiscardAll")
        || command == QLatin1String("gitRestoreAll")) {
        QByteArray root;
        Reply failure;
        if (!requestPath(request, "root", "rootKey", &root, &failure))
            return failure;
        const QString rootText = displayPathText(root);
        if (RemoteService::isRemoteUri(rootText) || DeviceService::isAdminPath(rootText))
            return Reply::fail(QStringLiteral("unavailable"),
                               QStringLiteral("Git actions are available for local folders only"));
        if (command == QLatin1String("gitStageAll")
            || command == QLatin1String("gitUnstageAll")
            || command == QLatin1String("gitDiscardAll")
            || command == QLatin1String("gitRestoreAll")) {
            const GitActionResult whole = command == QLatin1String("gitStageAll")
                ? gitStageAll(root)
                : command == QLatin1String("gitUnstageAll")
                    ? gitUnstageAll(root)
                    : command == QLatin1String("gitDiscardAll")
                        ? gitDiscardAll(root)
                        : gitRestoreAll(root);
            if (!whole.ok)
                return Reply::fail(whole.code.isEmpty() ? QStringLiteral("git-failed")
                                                       : whole.code,
                                   whole.message.isEmpty()
                                       ? QStringLiteral("Could not complete the Git action")
                                       : whole.message);
            return Reply::ok(QJsonObject{{QStringLiteral("count"), 1}});
        }
        const QJsonValue values = request.value(QStringLiteral("paths"));
        if (!values.isArray() || values.toArray().isEmpty())
            return Reply::fail(QStringLiteral("invalid-argument"),
                               QStringLiteral("No files are selected"));
        QVector<QByteArray> paths;
        for (const QJsonValue &value : values.toArray()) {
            QByteArray raw;
            if (!decodeRequestPath(value, &raw))
                return Reply::fail(QStringLiteral("invalid-path"),
                                   QStringLiteral("A selected path identity is malformed"));
            paths.append(std::move(raw));
        }
        const GitActionResult result = command == QLatin1String("gitStage")
            ? gitStagePaths(root, paths)
            : command == QLatin1String("gitUnstage")
                ? gitUnstagePaths(root, paths)
                : command == QLatin1String("gitDiscard")
                    ? gitDiscardPaths(root, paths)
                    : gitRestorePaths(root, paths);
        if (!result.ok)
            return Reply::fail(result.code.isEmpty() ? QStringLiteral("git-failed")
                                                    : result.code,
                               result.message.isEmpty()
                                   ? QStringLiteral("Could not complete the Git action")
                                   : result.message);
        return Reply::ok(QJsonObject{{QStringLiteral("count"), double(paths.size())}});
    }
    if (command == QLatin1String("archiveCompress") || command == QLatin1String("archiveExtract")) {
        OperationProgress progress(_emitter, request);
        const ArchiveService::Progress report = [&progress](
            ArchiveService::Phase phase, const QString &path, qint64 done, qint64 total,
            const ArchiveService::Counts &counts, const ArchiveService::Counts &totals) {
            progress.publish(path, done, total, counts.bytes, totals.bytes,
                             counts.files, totals.files, counts.folders, totals.folders,
                             phase == ArchiveService::Phase::Preparing);
        };
        const ObserveStagedOutput observe = [this, &request](
            const QByteArray &destination, int fd, const QString &name, const QByteArray &source) {
            return _stagedOutputs->observe(destination, fd, name, source,
                                           request.value(QStringLiteral("id")));
        };
        const Reply reply = command == QLatin1String("archiveCompress")
            ? ArchiveService::compress(request, cancel, report, observe)
            : _trashExtractedArchive(_extraction.extract(request, cancel, report, observe), cancel);
        return withNotice(reply, progress.settle());
    }
    if (const auto parsed = statOperationCommandFromJson(request)) {
        return statOperationResultToReply(
            handleStatOperation(*parsed, request.value(QStringLiteral("id")), cancel));
    }
    if (command == QLatin1String("openTerminal") && requestTouchesRemote(request))
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("A terminal opens local folders only"));
    if (command == QLatin1String("execute") && requestTouchesRemote(request))
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("Executable files run from local folders only"));
    if (command == QLatin1String("list") || command == QLatin1String("unwatch")) {
        const auto parsed = listingCommandFromJson(request);
        if (!parsed)
            return Reply::fail(QStringLiteral("unknown-command"),
                               QStringLiteral("Unknown command: %1").arg(command));
        if (const auto *list = std::get_if<ListingRequest>(&*parsed)) {
            ListingChunkSink typedStream;
            if (stream && list->stream) {
                typedStream = [&stream](ListingBatch batch) {
                    QVector<EntryFacts> facts;
                    facts.reserve(batch.entries.size());
                    for (const ListingEntry &entry : batch.entries)
                        facts.append(entry.facts);
                    stream(std::move(facts));
                };
            }
            const vb::Result<ListingResult> result = handleListing(*list, cancel, typedStream);
            if (!result.ok())
                return Reply::fail(result.errorCode(), result.errorMessage());
            return Reply::okJson(listingResultToJson(result.value()));
        }
        const UnwatchResult ignored = handleUnwatch(std::get<UnwatchRequest>(*parsed)).value();
        Q_UNUSED(ignored)
        return Reply::ok();
    }
    if (command == QLatin1String("places"))
        return _devices.places(cancel, [] { return trashHasEntries(); });
    if (command == QLatin1String("locations"))
        return _devices.locations(cancel, [] { return trashHasEntries(); });
    if (command == QLatin1String("networks"))
        return _devices.networks(cancel);
    if (command == QLatin1String("diagnostics"))
        return _devices.diagnostics(cancel);
    if (command == QLatin1String("printStatus"))
        return _cups.status(request, cancel);
    if (command == QLatin1String("printCapabilities"))
        return _cups.capabilities(request, cancel);
    if (command == QLatin1String("printSubmit"))
        return _cups.submit(request, cancel);
    if (command == QLatin1String("printJobs"))
        return _cups.jobs(request, cancel);
    if (command == QLatin1String("printCancel"))
        return _cups.cancelJob(request, cancel);
    if (command == QLatin1String("thumbnail")) {
        const QString thumbnailPath = requestFieldText(request, QStringLiteral("path"));
        if (RemoteService::isRemoteUri(thumbnailPath))
            return _thumbnails.thumbnail(request, cancel);
        // Local thumbnails are resolved below.
        // Resolve once, on the lane that will decode, and pass the raw bytes
        // on. A display name that is ambiguous is refused here rather than
        // thumbnailing one of the candidates.
        QByteArray raw;
        Reply failure;
        if (!requestPath(request, "path", "pathKey", &raw, &failure))
            return failure;
        QJsonObject resolved = request;
        resolved.insert(QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(raw)));
        resolved.insert(QStringLiteral("path"), displayPathText(raw));
        return _thumbnails.thumbnail(resolved, cancel);
    }
    if (command == QLatin1String("thumbnailCacheInfo"))
        return _thumbnails.info();
    if (command == QLatin1String("clearThumbnailCache"))
        return _thumbnails.clear();
    if (command == QLatin1String("deviceInfo"))
        return _devices.deviceInfo(request, cancel);
    if (command == QLatin1String("deviceHealth"))
        return _devices.deviceHealth(request, cancel);
    if (command == QLatin1String("deviceHealthAttributes"))
        return _devices.deviceHealthAttributes(request, cancel);
    if (command == QLatin1String("deviceHealthRefresh"))
        return _devices.deviceHealthRefresh(request, cancel);
    if (command == QLatin1String("deviceHealthSample"))
        return _devices.deviceHealthSample(request, cancel);
    if (command == QLatin1String("setMountPoint"))
        return _devices.setMountPoint(request, cancel);
    if (command == QLatin1String("mount"))
        return _devices.mount(request, cancel);
    if (command == QLatin1String("unlock"))
        return _devices.unlock(request, cancel);
    if (command == QLatin1String("unmount"))
        return _devices.unmount(request, cancel);
    if (command == QLatin1String("lock"))
        return _devices.lock(request, cancel);
    if (command == QLatin1String("powerOff"))
        return _devices.powerOff(request, cancel);
    if (command == QLatin1String("networkUsage"))
        return RemoteService::networkUsage(request.value(QStringLiteral("uris")).toArray(),
                                           cancel);
    if (command == QLatin1String("mediaInfo"))
        return _mediaInfo(request, cancel);
    if (command == QLatin1String("search")) {
        const QString root = requestFieldText(request, QStringLiteral("root"));
        if (RemoteService::isRemoteUri(root))
            return RemoteService::search(root,
                request.value(QStringLiteral("query")).toString(),
                request.value(QStringLiteral("showHidden")).toBool(),
                request.value(QStringLiteral("limit")).toInt(500), cancel, stream);
        return _search(request, cancel, stream);
    }
    if (command == QLatin1String("open"))
        return _open(request, cancel);
    if (command == QLatin1String("execute"))
        return _execute(request);
    if (command == QLatin1String("openTerminal"))
        return _openTerminal(request);
    if (command == QLatin1String("applications"))
        return ApplicationService::applications();
    if (command == QLatin1String("openWithCandidates"))
        return ApplicationService::candidates(request);
    if (command == QLatin1String("openWith"))
        return _openWith(request);
    if (command == QLatin1String("templates"))
        return Reply::ok(_templates.list());
    if (command == QLatin1String("newFromTemplate"))
        return _newFromTemplate(request);
    if (command == QLatin1String("readFolderView")) {
        if (RemoteService::isRemoteUri(requestFieldText(request, QStringLiteral("path"))))
            return Reply::ok(QJsonObject{{
                {QStringLiteral("mode"), QString()},
            }});
        QByteArray folder;
        Reply failure;
        if (!requestPath(request, "path", "pathKey", &folder, &failure))
            return failure;
        if (DeviceService::isAdminPath(displayPathText(folder)))
            return Reply::ok(QJsonObject{{
                {QStringLiteral("mode"), QString()},
            }});
        return Reply::ok(QJsonObject{{
            {QStringLiteral("mode"), ViewProperties::readMode(folder)},
        }});
    }
    if (command == QLatin1String("writeFolderView")) {
        if (RemoteService::isRemoteUri(requestFieldText(request, QStringLiteral("path"))))
            return Reply::fail(QStringLiteral("unsupported"),
                               QStringLiteral("View properties are stored in local folders only"));
        QByteArray folder;
        Reply failure;
        if (!requestPath(request, "path", "pathKey", &folder, &failure))
            return failure;
        if (DeviceService::isAdminPath(displayPathText(folder)))
            return Reply::fail(QStringLiteral("unsupported"),
                               QStringLiteral("View properties are stored in local folders only"));
        QString code;
        QString message;
        if (!ViewProperties::writeMode(folder,
                request.value(QStringLiteral("mode")).toString(), &code, &message))
            return Reply::fail(code, message);
        return Reply::ok();
    }
    return Reply::fail(QStringLiteral("unknown-command"),
                       QStringLiteral("Unknown command: %1").arg(command));
}

vb::Result<UnwatchResult> FsBackend::handleUnwatch(const UnwatchRequest &request)
{
    _watcher->watch({}, request.watchSlot);
    return UnwatchResult{};
}

StatOperationResult FsBackend::handleStatOperation(const StatOperationRequest &request,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel)
{
    // Each operation has up to three backends, tried in this order: remote
    // URIs, the admin session for root browsing, then the local filesystem.
    if (const auto *stat = std::get_if<StatRequest>(&request)) {
        if (RemoteService::isRemoteUri(stat->path.requested))
            return statOperationOutcome(RemoteService::stat(
                stat->path.requested, stat->countChildren, stat->username,
                stat->password, cancel));
        QByteArray path;
        QString code;
        QString message;
        if (!resolveOperationPath(stat->path, &path, &code, &message))
            return BackendError{code, message};
        const QString display = displayPathText(path);
        if (DeviceService::isAdminPath(display))
            return statOperationOutcome(_devices.adminStat(display, cancel));
        return statOperationOutcome(_stat(*stat, cancel));
    }
    if (const auto *caps = std::get_if<CapabilitiesRequest>(&request)) {
        if (RemoteService::isRemoteUri(caps->path.requested))
            return statOperationOutcome(RemoteService::capabilities(
                caps->path.requested, cancel));
        QByteArray path;
        QString code;
        QString message;
        if (!resolveOperationPath(caps->path, &path, &code, &message))
            return BackendError{code, message};
        const QString display = displayPathText(path);
        if (DeviceService::isAdminPath(display))
            return statOperationOutcome(_devices.adminCapabilities(display, cancel));
        return statOperationOutcome(_capabilities(*caps, cancel));
    }
    if (const auto *usage = std::get_if<UsageRequest>(&request)) {
        if (RemoteService::isRemoteUri(usage->path.requested))
            return BackendError{QStringLiteral("unavailable"),
                                QStringLiteral("Folder size is not available for network locations")};
        QByteArray path;
        QString code;
        QString message;
        if (!resolveOperationPath(usage->path, &path, &code, &message))
            return BackendError{code, message};
        const QString display = displayPathText(path);
        if (DeviceService::isAdminPath(display))
            return statOperationOutcome(_devices.adminUsage(display, cancel));
        return statOperationOutcome(_usage(*usage, cancel));
    }
    if (const auto *create = std::get_if<CreateEntryRequest>(&request)) {
        if (RemoteService::isRemoteUri(create->path.requested)) {
            return create->file
                ? statOperationOutcome(RemoteService::newFile(create->path.requested, cancel))
                : statOperationOutcome(RemoteService::mkdir(create->path.requested, cancel));
        }
        if (DeviceService::isAdminPath(create->path.requested)) {
            return create->file
                ? statOperationOutcome(_devices.adminNewFile(create->path.requested, cancel))
                : statOperationOutcome(_devices.adminMkdir(create->path.requested, cancel));
        }
        return create->file ? statOperationOutcome(_newFile(*create))
                            : statOperationOutcome(_mkdir(*create));
    }
    if (const auto *rename = std::get_if<RenameEntryRequest>(&request)) {
        if (RemoteService::isRemoteUri(rename->path.requested))
            return statOperationOutcome(RemoteService::rename(
                rename->path.requested, rename->name, cancel));
        if (DeviceService::isAdminPath(rename->path.requested))
            return statOperationOutcome(_devices.adminRename(
                rename->path.requested, rename->name, cancel));
        return statOperationOutcome(_rename(*rename));
    }
    if (const auto *exec = std::get_if<SetExecutableRequest>(&request)) {
        if (RemoteService::isRemoteUri(exec->path.requested))
            return statOperationOutcome(RemoteService::setExecutable(
                exec->path.requested, exec->executable, cancel));
        if (DeviceService::isAdminPath(exec->path.requested))
            return statOperationOutcome(_devices.adminSetExecutable(
                exec->path.requested, exec->executable, cancel));
        return statOperationOutcome(_setExecutable(*exec));
    }
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request)) {
        if (statOperationTouchesRemote(request)) {
            QStringList sources;
            for (const OperationPathValue &value : conflicts->sources)
                sources.append(value.display);
            return statOperationOutcome(RemoteService::conflicts(
                sources, conflicts->destination.requested, cancel));
        }
        return statOperationOutcome(_conflicts(*conflicts, cancel));
    }
    if (const auto *transfer = std::get_if<TransferRequest>(&request)) {
        if (statOperationTouchesRemote(request)) {
            QStringList sources;
            for (const OperationPathValue &value : transfer->sources)
                sources.append(value.display);
            OperationProgress progress(_emitter, id,
                transfer->cut() ? QStringLiteral("move") : QStringLiteral("copy"));
            const RemoteService::Report report = [&progress](const auto &...values) {
                progress.publish(values...);
            };
            auto outcome = RemoteService::copy(
                sources, transfer->destination.requested, transfer->cut(),
                transfer->overwrite, transfer->overwritePaths, transfer->skipPaths,
                transfer->renames, cancel, report);
            if (!outcome.ok())
                return BackendError{outcome.errorCode(), outcome.errorMessage()};
            TransferResult result = outcome.take();
            result.hasNotice = true;
            result.notice = progress.settle();
            return StatOperationResult(std::move(result));
        }
        if (statOperationUsesAdminSession(request))
            return statOperationOutcome(_devices.adminCopy(*transfer, id, cancel));
        return statOperationOutcome(_copy(*transfer, id, cancel));
    }
    if (const auto *trash = std::get_if<TrashRequest>(&request)) {
        if (statOperationTouchesRemote(request)) {
            QStringList paths;
            for (const OperationPathValue &value : trash->paths)
                paths.append(value.display);
            OperationProgress progress(_emitter, id, QStringLiteral("trash"));
            const RemoteService::Report report = [&progress](const auto &...values) {
                progress.publish(values...);
            };
            auto outcome = RemoteService::trash(paths, cancel, report);
            if (!outcome.ok())
                return BackendError{outcome.errorCode(), outcome.errorMessage()};
            TrashResult result = outcome.take();
            result.hasNotice = true;
            result.notice = progress.settle();
            return StatOperationResult(std::move(result));
        }
        // The admin session cannot trash, and a silent delete would be worse.
        for (const OperationPathValue &value : trash->paths) {
            if (DeviceService::isAdminPath(value.display))
                return BackendError{QStringLiteral("unavailable"),
                                    QStringLiteral("Root browsing has no Trash")};
        }
        return statOperationOutcome(_trash(*trash, id, cancel));
    }
    if (std::holds_alternative<TrashListRequest>(request))
        return statOperationOutcome(_trashList(cancel));
    if (const auto *restore = std::get_if<RestoreTrashRequest>(&request))
        return statOperationOutcome(_restoreTrash(*restore, id, cancel));
    if (const auto *empty = std::get_if<EmptyTrashRequest>(&request))
        return statOperationOutcome(_emptyTrash(*empty, id, cancel));
    if (const auto *shred = std::get_if<ShredRequest>(&request)) {
        if (statOperationTouchesRemote(request))
            return BackendError{QStringLiteral("unavailable"),
                                QStringLiteral("Shredding is available for local files only")};
        if (statOperationUsesAdminSession(request))
            return BackendError{QStringLiteral("unavailable"),
                                QStringLiteral("Root-only files cannot be shredded")};
        return statOperationOutcome(_shred(*shred, id, cancel));
    }
    // Only delete is left.
    const auto &remove = std::get<DeleteRequest>(request);
    if (statOperationTouchesRemote(request)) {
        QStringList paths;
        for (const OperationPathValue &value : remove.paths)
            paths.append(value.display);
        OperationProgress progress(_emitter, id, QStringLiteral("delete"));
        const RemoteService::Report report = [&progress](const auto &...values) {
            progress.publish(values...);
        };
        auto outcome = RemoteService::remove(paths, cancel, report);
        if (!outcome.ok())
            return BackendError{outcome.errorCode(), outcome.errorMessage()};
        DeleteResult result = outcome.take();
        result.hasNotice = true;
        result.notice = progress.settle();
        return StatOperationResult(std::move(result));
    }
    if (statOperationUsesAdminSession(request))
        return statOperationOutcome(_devices.adminRemove(remove, id, cancel));
    return statOperationOutcome(_remove(remove, id, cancel));
}

vb::Result<ListingResult> FsBackend::handleListing(const ListingRequest &request,
                                                   const CancelToken &cancel,
                                                   const ListingChunkSink &stream)
{
    const ListingChunkSink effectiveStream =
        request.stream && stream ? stream : ListingChunkSink();
    if (RemoteService::isRemoteUri(request.path.requested))
        return RemoteService::list(request, cancel, effectiveStream);
    QByteArray path;
    if (request.path.localState == ListingPathIdentity::LocalState::InvalidKey) {
        return vb::Result<ListingResult>::fail(QStringLiteral("invalid-path"),
                                               QStringLiteral("The path identity is malformed"));
    }
    if (request.path.localState != ListingPathIdentity::LocalState::Ready) {
        return vb::Result<ListingResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("An absolute local path is required"));
    }
    path = request.path.rawPath;
    const bool showHidden = request.showHidden;
    // Admin reads run through GIO on the Devices lane and cannot be split here;
    // they still answer with the complete list, and the window replaces its
    // model when the final reply says `streamed` is false.
    const bool streamed = bool(effectiveStream);
    if (DeviceService::isAdminPath(displayPathText(path)))
        return _devices.adminList(displayPathText(path), showHidden, cancel);
    if (cancel.cancelled()) {
        return vb::Result<ListingResult>::fail(QStringLiteral("cancelled"),
                                               QStringLiteral("The folder read was cancelled"));
    }
    int openError = 0;
    Directory directory = Directory::open(path, &openError);
    if (openError == ENOENT) {
        return vb::Result<ListingResult>::fail(QStringLiteral("not-found"),
                                               QStringLiteral("This folder does not exist"));
    }
    if (openError == ENOTDIR) {
        return vb::Result<ListingResult>::fail(QStringLiteral("not-directory"),
                                               QStringLiteral("This path is not a folder"));
    }
    FileStat folderStat;
    if (!directory.isOpen() || !statFd(directory.fd(), &folderStat, nullptr)) {
        return vb::Result<ListingResult>::fail(
            QStringLiteral("unreadable"),
            QStringLiteral("Could not read the folder %1").arg(displayPathText(path)));
    }

    // Validate the cursor against the open directory before scanning. A
    // continuation cannot change the path spelling or hidden-file policy
    // (server-side sort/filter fields are folded into the snapshot too).
    const ListingOrder &order = request.order;
    const QString snapshotBase = directorySnapshot(directory.fd(), showHidden);
    const QString snapshot = snapshotBase.isEmpty() ? QString()
        : order.active ? snapshotBase + "|" + order.stamp() : snapshotBase;
    const QByteArray cursorPath = request.cursorState == ListingRequest::CursorState::Valid
        ? request.cursorPath : QByteArray();
    if (request.cursorState != ListingRequest::CursorState::Absent) {
        if (request.cursorState != ListingRequest::CursorState::Valid
            || parentRawPath(cursorPath) != path || snapshot.isEmpty()
            || request.snapshot != snapshot) {
            return vb::Result<ListingResult>::fail(
                QStringLiteral("stale-listing"),
                QStringLiteral("The folder or listing cursor changed"));
        }
    }
    _watcher->watch(path, request.watchSlot);

    // Keep the normal listing's name storage proportional to the requested
    // page. Exceptionally wide directories use the existing global name cap,
    // which must be applied before splitting folders from files.
    constexpr qsizetype scanLimit = 250000;
    const qsizetype pageLimit = qsizetype(std::clamp<qint64>(request.limit, 1, 50000));
    const bool useOrdered = order.active;
    DirectoryPage page;
    QVector<DirEntry> names;
    if (!useOrdered) {
        page = selectDirectoryPage(directory, showHidden, nameRawPath(cursorPath),
                                   pageLimit, scanLimit, cancel);
    }
    bool truncated = false;
    if (useOrdered || page.overScanLimit) {
        if (page.overScanLimit)
            directory.rewind();
        names = sortedEntries(directory, showHidden, scanLimit, cancel, &truncated, nullptr);
    } else {
        names = std::move(page.entries);
    }
    if (directory.error()) {
        return vb::Result<ListingResult>::fail(
            QStringLiteral("unreadable"),
            QStringLiteral("Could not read the folder %1").arg(displayPathText(path)));
    }
    if (cancel.cancelled()) {
        return vb::Result<ListingResult>::fail(QStringLiteral("cancelled"),
                                               QStringLiteral("The folder read was cancelled"));
    }
    if (page.cursorMissing) {
        return vb::Result<ListingResult>::fail(
            QStringLiteral("stale-listing"),
            QStringLiteral("The folder changed while it was being read"));
    }
    // Server-side ordering/filtering: describe everything once, filter,
    // sort, then page over the result. The default path below keeps the
    // historic describe-per-page-emission for the File Manager window.
    QVector<EntryFacts> orderedStorage;
    const QVector<EntryFacts> *orderedPtr = nullptr;
    if (useOrdered) {
        // Continuations re-walk the same snapshot; reuse the described,
        // filtered, sorted vector instead of stat-ing the folder again
        // per page. The cache key is the snapshot (which folds in the
        // sort/filter stamp), so any directory change rebuilds it.
        const QString cacheKey = QString::fromLatin1(pathKeyOf(path)) + "|" + snapshot;
        if (_orderedCache && _orderedCache->path == path && _orderedCache->key == cacheKey) {
            orderedPtr = &_orderedCache->facts;
            truncated = _orderedCache->truncated;
        } else {
            orderedStorage.reserve(names.size());
            for (const DirEntry &entry : names) {
                if (cancel.cancelled())
                    break;
                EntryFacts facts;
                if (!describeAt(directory.fd(), path, entry.name, &facts, nullptr, true))
                    continue;
                if (listFilterMatches(facts, order))
                    orderedStorage.append(facts);
            }
            if (cancel.cancelled()) {
                return vb::Result<ListingResult>::fail(
                    QStringLiteral("cancelled"),
                    QStringLiteral("The folder read was cancelled"));
            }
            std::stable_sort(orderedStorage.begin(), orderedStorage.end(),
                             [&order](const EntryFacts &a, const EntryFacts &b) {
                                 return listOrderCompare(a, b, order) < 0;
                             });
            orderedPtr = &orderedStorage;
            _orderedCache = OrderedCache{path, cacheKey, orderedStorage, truncated};
        }
    }
    qsizetype start = 0;
    if (useOrdered && !cursorPath.isEmpty()) {
        const auto found = std::find_if(orderedPtr->begin(), orderedPtr->end(),
            [&cursorPath](const EntryFacts &entry) { return entry.pathBytes == cursorPath; });
        if (found == orderedPtr->end()) {
            return vb::Result<ListingResult>::fail(
                QStringLiteral("stale-listing"),
                QStringLiteral("The folder changed while it was being read"));
        }
        start = (found - orderedPtr->begin()) + 1;
    } else if (page.overScanLimit && !cursorPath.isEmpty()) {
        const QByteArray lastName = nameRawPath(cursorPath);
        const auto found = std::find_if(names.begin(), names.end(),
            [&lastName](const DirEntry &entry) { return entry.name == lastName; });
        if (found == names.end()) {
            return vb::Result<ListingResult>::fail(
                QStringLiteral("stale-listing"),
                QStringLiteral("The folder changed while it was being read"));
        }
        start = (found - names.begin()) + 1;
    }
    const qsizetype totalCount = useOrdered ? orderedPtr->size() : names.size();
    const qsizetype end = std::min(start + pageLimit, totalCount);
    const bool hasMore = page.hasMore || end < totalCount;

    ListingResult result;
    result.source = ListingSource::Local;
    result.inGitRepo = gitSignsRepoAvailable(path);
    result.hasEntries = !streamed;
    result.streamed = streamed;
    result.truncated = truncated;
    result.hasMore = hasMore;
    result.path = displayPathText(path);
    result.pathKey = QString::fromLatin1(pathKeyOf(path));
    result.name = path == "/" ? displayPathText(path)
                              : displayNameText(nameRawPath(path));
    result.parent = displayPathText(parentRawPath(path));
    result.parentKey = QString::fromLatin1(pathKeyOf(parentRawPath(path)));
    // The raw identity of the folder itself. Bulk rename resolves the
    // immediate children of this exact directory instead of decoding the
    // display path, which can be lossy for a name that is not UTF-8.
    result.rootKey = QString::fromLatin1(pathKeyOf(path));
    result.owner = userName(folderStat.uid);
    result.group = groupName(folderStat.gid);
    result.snapshot = snapshot;
    result.ordered = useOrdered;
    result.filtered = useOrdered && !order.patterns.isEmpty();
    result.showHidden = showHidden;

    const auto countFacts = [&result](const EntryFacts &facts) {
        if (facts.isDir)
            ++result.stats.folders;
        else {
            ++result.stats.files;
            result.stats.bytes += qint64(facts.size);
        }
    };
    // Send a small first frame for early paint, then amortize framing and
    // model updates over larger batches. The budget is estimated from the row
    // fields, not JSON bytes: a folder of long names must not produce a
    // multi-megabyte frame that blocks every later response in the pipe.
    constexpr int streamBatch = 1024;
    constexpr qsizetype frameBudget = 256 * 1024;
    int batchSize = 256;
    int inBatch = 0;
    qsizetype batchBytes = 0;
    QVector<ListingEntry> batch;
    const auto entrySize = [](const EntryFacts &facts) -> qsizetype {
        return 320 + facts.name.toUtf8().size() + facts.path.toUtf8().size()
            + facts.mime.toUtf8().size() + facts.kind.toUtf8().size()
            + facts.typeLabel.toUtf8().size() + facts.permissions.toUtf8().size()
            + facts.owner.toUtf8().size() + facts.group.toUtf8().size()
            + facts.target.toUtf8().size() + facts.pathBytes.size() * 2;
    };
    const auto emitBatch = [&] {
        if (batch.isEmpty())
            return;
        effectiveStream(ListingBatch{std::exchange(batch, {})});
        inBatch = 0;
        batchBytes = 0;
        batchSize = streamBatch;
    };
    const auto addEntry = [&](const EntryFacts &facts) {
        ListingEntry entry;
        entry.facts = facts;
        if (!streamed) {
            result.entries.append(entry);
            return;
        }
        batch.append(std::move(entry));
        ++inBatch;
        batchBytes += entrySize(facts);
        if (inBatch >= batchSize || batchBytes >= frameBudget)
            emitBatch();
    };
    for (qsizetype index = start; index < end; ++index) {
        if (cancel.cancelled())
            break;
        if (useOrdered) {
            const EntryFacts &orderedFacts = (*orderedPtr)[index];
            countFacts(orderedFacts);
            addEntry(orderedFacts);
            continue;
        }
        const DirEntry &entry = names[index];
        EntryFacts facts;
        // Executables are classified from a 256-byte head so the listing can
        // paint binary/script glyphs without a second request. Only files with
        // the executable bit set pay for the open; nothing else is read.
        if (!describeAt(directory.fd(), path, entry.name, &facts, nullptr, true))
            continue; // removed between readdir and stat: omit the race
        countFacts(facts);
        addEntry(facts);
    }
    if (streamed && !batch.isEmpty() && !cancel.cancelled())
        emitBatch();
    if (cancel.cancelled()) {
        return vb::Result<ListingResult>::fail(QStringLiteral("cancelled"),
                                               QStringLiteral("The folder read was cancelled"));
    }

    struct statvfs space;
    const bool haveSpace = ::fstatvfs(directory.fd(), &space) == 0;
    const AccessCheck directoryAccess = directoryModifiable(directory.fd());
    result.writable = directoryAccess.allowed;
    result.writableReason = result.writable ? QString() : directoryAccess.reason;
    result.writableState = result.writable ? QStringLiteral("supported")
                                           : QStringLiteral("denied");
    result.freeBytes = haveSpace ? qint64(space.f_bavail * space.f_frsize) : -1;
    result.totalBytes = haveSpace ? qint64(space.f_blocks * space.f_frsize) : -1;
    result.cursor = hasMore && end > start
        ? QString::fromLatin1(useOrdered ? pathKeyOf((*orderedPtr)[end - 1].pathBytes)
                                         : pathKeyOf(joinRawPath(path, names[end - 1].name)))
        : QString();
    return result;
}

vb::Result<StatResult> FsBackend::_stat(const StatRequest &request,
                                        const CancelToken &cancel)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<StatResult>::fail(code, message);

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return vb::Result<StatResult>::fail(QStringLiteral("not-found"),
                                            QStringLiteral("This path does not exist"));

    StatResult result;
    result.source = StatSource::Local;
    result.entry.standard = true;
    result.entry.facts = facts;
    const QByteArray parent = parentRawPath(path);
    result.parent = displayPathText(parent);
    result.parentKey = QString::fromLatin1(pathKeyOf(parent));
    result.inode = facts.inode;
    result.links = facts.links;
    result.canonical = QFileInfo(displayPathText(path)).canonicalFilePath();
    result.accessed = facts.accessed;

    // Details for a folder whose direct `.git` marked it as a repository.
    // libgit2 runs in-process and opens this folder only, never a parent.
    if (facts.isDir && facts.isGitRepo) {
        GitInfo git;
        if (probeGitRepository(path, cancel, &git)) {
            result.hasGit = true;
            result.git = std::move(git);
        }
    }

    // Exact, and only when the caller asks: a directory scan on the Browse
    // lane would otherwise delay navigation of a large folder.
    if (facts.isDir && request.countChildren) {
        Directory children = Directory::open(path, nullptr);
        qint64 count = 0;
        QByteArray name;
        unsigned char type = DT_UNKNOWN;
        while (children.next(&name, &type)) {
            if (cancel.cancelled())
                break;
            ++count;
        }
        result.hasChildCount = true;
        result.childCount = count;
    }
    return result;
}

vb::Result<CapabilitiesResult> FsBackend::_capabilities(const CapabilitiesRequest &request,
                                                         const CancelToken &cancel)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<CapabilitiesResult>::fail(code, message);
    const QString display = displayPathText(path);
    if (cancel.cancelled())
        return vb::Result<CapabilitiesResult>::fail(
            QStringLiteral("cancelled"), QStringLiteral("The capability read was cancelled"));

    // The target as a directory (following a final symlink, as navigation
    // would) and as an entry in its parent. Both answers ride in one reply:
    // a folder row needs its own create capability and its parent-judged
    // rename capability, a file row needs only the latter.
    FileStat directoryStat;
    int directoryError = 0;
    const int directoryFd = openDirectoryFd(path, &directoryStat, &directoryError);
    const bool isDir = directoryFd >= 0;
    DirectoryCapabilities dirCaps;
    if (isDir)
        dirCaps = directoryCapabilities(directoryFd);

    const QByteArray parent = parentRawPath(path);
    const QByteArray name = nameRawPath(path);
    FileStat parentStat;
    int parentError = 0;
    const int parentFd = openDirectoryFd(parent, &parentStat, &parentError);
    FileStat entry;
    const bool haveEntry = parentFd >= 0 && !name.isEmpty()
        && statAt(parentFd, name.constData(), false, &entry, nullptr);
    if (!isDir && !haveEntry) {
        if (directoryFd >= 0)
            ::close(directoryFd);
        if (parentFd >= 0)
            ::close(parentFd);
        return vb::Result<CapabilitiesResult>::fail(
            directoryError == ENOENT || parentError == ENOENT
                ? QStringLiteral("not-found") : QStringLiteral("unreadable"),
            QStringLiteral("This path does not exist"));
    }

    AccessCheck removable;
    if (haveEntry && parentFd >= 0) {
        removable = entryRemovable(parentFd, name.constData(), entry, parentStat);
    } else {
        removable.allowed = false;
        removable.reason = QStringLiteral("The filesystem root cannot be renamed or removed");
    }

    DirectoryCapabilities parentCaps;
    if (parentFd >= 0)
        parentCaps = directoryCapabilities(parentFd);

    bool readable = true;
    bool entryWritable = removable.allowed;
    if (!isDir && parentFd >= 0 && !name.isEmpty()) {
        // A symlink is judged by its parent for removal; its target's
        // readability only decides whether copying through it can work.
        readable = ::faccessat(parentFd, name.constData(), R_OK, AT_EACCESS) == 0;
        entryWritable = entry.isSymlink()
            ? removable.allowed
            : ::faccessat(parentFd, name.constData(), W_OK, AT_EACCESS) == 0;
    }

    // Local answers come from the kernel, so they are always confirmed
    // one way or the other; the state field keeps the wire shape
    // identical to the remote tri-state.
    const auto confirmedState = [](bool allowed) {
        return allowed ? QStringLiteral("supported") : QStringLiteral("denied");
    };
    CapabilitiesResult result;
    result.path = display;
    result.isDir = isDir;
    result.readable = isDir ? dirCaps.readable : readable;
    result.includeAccessReasons = true;
    result.readReason = isDir ? dirCaps.readReason : QString();
    result.traversable = isDir ? dirCaps.traversable : parentCaps.traversable;
    result.traverseReason = isDir ? dirCaps.traverseReason : parentCaps.traverseReason;
    result.create = isDir && dirCaps.creatable;
    result.createState = confirmedState(isDir && dirCaps.creatable);
    result.createReason = isDir ? dirCaps.createReason
                                : QStringLiteral("This path is not a folder");
    result.rename = removable.allowed;
    result.renameState = confirmedState(removable.allowed);
    result.renameReason = removable.reason;
    result.remove = removable.allowed;
    result.removeState = confirmedState(removable.allowed);
    result.removeReason = removable.reason;
    result.writable = isDir ? dirCaps.creatable : entryWritable;
    if (directoryFd >= 0)
        ::close(directoryFd);
    if (parentFd >= 0)
        ::close(parentFd);
    return result;
}

vb::Result<UsageResult> FsBackend::_usage(const UsageRequest &request,
                                          const CancelToken &cancel)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<UsageResult>::fail(code, message);

    FileStat stat;
    if (!statPath(path, false, &stat, nullptr))
        return vb::Result<UsageResult>::fail(QStringLiteral("not-found"),
                                             QStringLiteral("This path does not exist"));

    qint64 files = 0;
    qint64 bytes = 0;
    qint64 folders = 0;
    bool truncated = false;
    if (!stat.isDir() || stat.isSymlink()) {
        if (!stat.isSymlink()) {
            files = 1;
            bytes = qint64(stat.size);
        }
    } else {
        const TreeTotals totals = measureTree(path, cancel, 500000, 64, false);
        files = totals.files;
        folders = totals.folders;
        bytes = totals.bytes;
        truncated = totals.truncated;
    }

    UsageResult result;
    result.path = displayPathText(path);
    result.hasPathKey = true;
    result.pathKey = QString::fromLatin1(pathKeyOf(path));
    result.bytes = bytes;
    result.files = files;
    result.folders = folders;
    result.truncated = truncated;
    return result;
}

Reply FsBackend::_mediaInfo(const QJsonObject &request, const CancelToken &cancel)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    if (RemoteService::isRemoteUri(requested)) {
        return Reply::ok(QJsonObject{{
            {QStringLiteral("path"), requested},
            {QStringLiteral("media"), QJsonValue(QJsonValue::Null)},
        }});
    }
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The media probe was cancelled"));

    const QString display = displayPathText(path);
    QJsonObject result{
        {QStringLiteral("path"), display},
        {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))},
    };

    // MediaInfoLib accepts a text path only. A name that is not canonical
    // UTF-8 cannot be handed over without addressing a different file, so the
    // probe reports no media instead of opening the wrong entry.
    const bool addressable = isCanonicalNameText(nameRawPath(path))
        && display.toUtf8() == path;
    vb::mediainfo::MediaFacts facts;
    const bool found = addressable
        && !DeviceService::isAdminPath(display)
        && vb::mediainfo::mediaFactsForPath(display, &facts);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The media probe was cancelled"));
    if (!found) {
        result.insert(QStringLiteral("media"), QJsonValue(QJsonValue::Null));
        return Reply::ok(result);
    }

    const QJsonObject media{
        {QStringLiteral("kind"), facts.kind},
        {QStringLiteral("container"), facts.container},
        {QStringLiteral("format"), facts.format},
        {QStringLiteral("video"), facts.video},
        {QStringLiteral("audio"), facts.audio},
        {QStringLiteral("artist"), facts.artist},
        {QStringLiteral("title"), facts.title},
        {QStringLiteral("album"), facts.album},
        {QStringLiteral("year"), facts.year},
        {QStringLiteral("description"), facts.description},
        {QStringLiteral("albumArtist"), facts.albumArtist},
        {QStringLiteral("composer"), facts.composer},
        {QStringLiteral("genre"), facts.genre},
        {QStringLiteral("track"), facts.track},
        {QStringLiteral("disc"), facts.disc},
        {QStringLiteral("encoder"), facts.encoder},
        {QStringLiteral("comment"), facts.comment},
        {QStringLiteral("copyright"), facts.copyright},
        {QStringLiteral("channelLayout"), facts.channelLayout},
        {QStringLiteral("codecProfile"), facts.codecProfile},
        {QStringLiteral("scanType"), facts.scanType},
        {QStringLiteral("hdrFormat"), facts.hdrFormat},
        {QStringLiteral("colorPrimaries"), facts.colorPrimaries},
        {QStringLiteral("colorTransfer"), facts.colorTransfer},
        {QStringLiteral("colorSpace"), facts.colorSpace},
        {QStringLiteral("durationMs"), double(facts.durationMs)},
        {QStringLiteral("width"), double(facts.width)},
        {QStringLiteral("height"), double(facts.height)},
        {QStringLiteral("channels"), double(facts.channels)},
        {QStringLiteral("sampleRate"), double(facts.sampleRate)},
        {QStringLiteral("frameRate"), double(facts.frameRate)},
        {QStringLiteral("audioBitDepth"), double(facts.audioBitDepth)},
        {QStringLiteral("videoBitDepth"), double(facts.videoBitDepth)},
        {QStringLiteral("imageBitDepth"), double(facts.imageBitDepth)},
        {QStringLiteral("bitRate"), double(facts.bitRate)},
        {QStringLiteral("streamBitRate"), double(facts.streamBitRate)},
    };
    result.insert(QStringLiteral("media"), media);
    return Reply::ok(result);
}

Reply FsBackend::_search(const QJsonObject &request, const CancelToken &cancel,
                         const ChunkSink &stream)
{
    QByteArray root;
    Reply failure;
    if (!requestPath(request, "root", "rootKey", &root, &failure))
        return failure;
    const QString query = request.value(QStringLiteral("query")).toString().trimmed();
    const int limit = qBound(1, request.value(QStringLiteral("limit")).toInt(500), 2000);
    const bool showHidden = request.value(QStringLiteral("showHidden")).toBool();
    if (DeviceService::isAdminPath(displayPathText(root)))
        return _devices.adminSearch(displayPathText(root), query, showHidden, limit, cancel);

    if (query.isEmpty()) {
        return Reply::ok(QJsonObject{
            {QStringLiteral("root"), displayPathText(root)},
            {QStringLiteral("rootKey"), QString::fromLatin1(pathKeyOf(root))},
            {QStringLiteral("query"), QString()},
            {QStringLiteral("entries"), QJsonArray{}},
            {QStringLiteral("truncated"), false},
            {QStringLiteral("visited"), 0},
            {QStringLiteral("count"), 0},
        });
    }
    FileStat rootStat;
    if (!statPath(root, true, &rootStat, nullptr) || !rootStat.isDir())
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("The search root is not a folder"));

    SearchResult search;
    search.streaming = stream != nullptr;
    search.sink = stream;
    search.clock.start();
    Directory directory = Directory::open(root, nullptr);
    if (!directory.isOpen())
        return Reply::fail(QStringLiteral("unreadable"),
                           QStringLiteral("Could not read the search root"));
    // Search walks are interactive and stream first hits; a dirty repository
    // must not delay them when Git signs are disabled. Existing callers that
    // omit the flag keep the historical probe behavior.
    const bool probeSigns = !request.contains(QStringLiteral("gitSigns"))
        || request.value(QStringLiteral("gitSigns")).toBool();
    if (probeSigns && !cancel.cancelled())
        probeGitSigns(root, cancel, kGitSignsDeadlineMs, &search.gitSigns);
    searchDirectory(directory, root, QByteArray(), QString(), 0, query, showHidden,
                    limit, search, cancel);
    search.publish(true);

    QJsonArray entries;
    for (const EntryFacts &facts : search.rows)
        entries.append(searchEntryToJsonObject(facts));
    QJsonObject result{
        {QStringLiteral("root"), displayPathText(root)},
        {QStringLiteral("rootKey"), QString::fromLatin1(pathKeyOf(root))},
        {QStringLiteral("query"), query},
        {QStringLiteral("entries"), entries},
        {QStringLiteral("truncated"), search.truncated},
        {QStringLiteral("visited"), double(search.visited)},
        {QStringLiteral("count"), double(search.count)},
    };
    if (search.streaming)
        result.insert(QStringLiteral("streamed"), true);
    return Reply::ok(result);
}

vb::Result<EntryOperationResult> FsBackend::_mkdir(const CreateEntryRequest &request)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<EntryOperationResult>::fail(code, message);
    if (path == "/")
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("invalid-name"),
                                                       QStringLiteral("Choose a name"));
    const QByteArray parent = parentRawPath(path);
    FileStat parentStat;
    if (!statPath(parent, true, &parentStat, nullptr) || !parentStat.isDir())
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("not-found"), QStringLiteral("The parent folder does not exist"));
    if (exists(path))
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("exists"),
            QStringLiteral("A file or folder with that name already exists"));
    if (::mkdir(path.constData(), 0777) != 0)
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"),
                                                       QStringLiteral("Could not create the folder"));

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"),
                                                       QStringLiteral("Could not read the new folder"));
    EntryOperationResult result;
    result.entry.standard = true;
    result.entry.facts = facts;
    return result;
}

// Raw-command companion to _newFile: a template copy is a local-only file
// creation. Paths stay raw bytes through requestidentity just like the other
// file operations, and the template source is the absolute path published by
// the discovery command. The icon/discovery layer never constructs a template,
// so this path only has to refuse non-local destinations and copy bytes.
Reply FsBackend::_newFromTemplate(const QJsonObject &request)
{
    const QJsonValue pathValue = request.value(QStringLiteral("path"));
    const QString displayPath = requestPathText(pathValue);
    if (RemoteService::isRemoteUri(displayPath)) {
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("Templates are available for local folders only"));
    }
    QByteArray path;
    QString code;
    QString message;
    if (!decodeRequestPath(pathValue, &path)) {
        return Reply::fail(QStringLiteral("invalid-path"),
                           QStringLiteral("The path identity is malformed"));
    }
    if (path == "/")
        return Reply::fail(QStringLiteral("invalid-name"), QStringLiteral("Choose a name"));
    if (DeviceService::isAdminPath(displayPathText(path)))
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("Templates are available for local folders only"));
    const QString source = request.value(QStringLiteral("template")).toString();
    if (!TemplateService::createFromTemplate(path, source, &code, &message))
        return Reply::fail(code.isEmpty() ? QStringLiteral("failed") : code,
                           message.isEmpty() ? QStringLiteral("Could not create the file")
                                             : message);
    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not read the new file"));
    ListingEntry entry;
    entry.standard = true;
    entry.facts = facts;
    return Reply::ok(QJsonObject{{
        QStringLiteral("entry"), listingEntryToJsonObject(entry),
    }});
}

vb::Result<EntryOperationResult> FsBackend::_newFile(const CreateEntryRequest &request)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<EntryOperationResult>::fail(code, message);
    if (path == "/")
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("invalid-name"),
                                                       QStringLiteral("Choose a name"));
    const QByteArray parent = parentRawPath(path);
    FileStat parentStat;
    if (!statPath(parent, true, &parentStat, nullptr) || !parentStat.isDir())
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("not-found"), QStringLiteral("The parent folder does not exist"));
    if (exists(path))
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("exists"),
            QStringLiteral("A file or folder with that name already exists"));
    const int fd = ::open(path.constData(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0)
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"),
                                                       QStringLiteral("Could not create the file"));
    ::close(fd);

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"),
                                                       QStringLiteral("Could not read the new file"));
    EntryOperationResult result;
    result.entry.standard = true;
    result.entry.facts = facts;
    return result;
}

// The executable bit only. The properties popup turns the x bit on or off for
// a file; the read/write bits keep their value and folders are refused because
// clearing x on one removes traversal access to its whole subtree.
vb::Result<SetExecutableResult> FsBackend::_setExecutable(const SetExecutableRequest &request)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<SetExecutableResult>::fail(code, message);
    FileStat stat;
    if (!statPath(path, false, &stat, nullptr))
        return vb::Result<SetExecutableResult>::fail(QStringLiteral("not-found"),
                                                      QStringLiteral("This path does not exist"));
    if (!stat.isRegular())
        return vb::Result<SetExecutableResult>::fail(
            QStringLiteral("unsupported"),
            QStringLiteral("Only regular files can change executable permissions"));
    const quint32 current = stat.mode & 07777u;
    const quint32 next = request.executable ? (current | 0111u) : (current & ~0111u);
    if (next != current && ::fchmodat(AT_FDCWD, path.constData(), next, AT_SYMLINK_NOFOLLOW) != 0) {
        const int error = errno;
        if (error == EPERM || error == EACCES)
            return vb::Result<SetExecutableResult>::fail(
                QStringLiteral("permission-denied"),
                QStringLiteral("You do not have permission to change this file"));
        return vb::Result<SetExecutableResult>::fail(
            QStringLiteral("failed"), QStringLiteral("Could not change the executable bit"));
    }
    SetExecutableResult result;
    result.path = displayPathText(path);
    result.hasPathKey = true;
    result.pathKey = QString::fromLatin1(pathKeyOf(path));
    result.mode = next;
    result.octal = QString::number(next, 8).rightJustified(4, QLatin1Char('0'));
    result.permissions = permissionsFromMode(next);
    result.executable = (next & 0111u) != 0;
    return result;
}

vb::Result<EntryOperationResult> FsBackend::_rename(const RenameEntryRequest &request)
{
    QByteArray path;
    QString code;
    QString message;
    if (!resolveOperationPath(request.path, &path, &code, &message))
        return vb::Result<EntryOperationResult>::fail(code, message);
    if (path == "/")
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("refused"), QStringLiteral("The filesystem root cannot be renamed"));
    if (!exists(path))
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("not-found"),
                                                       QStringLiteral("This path does not exist"));
    QString name;
    if (!cleanName(request.name, &name))
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("invalid-name"), QStringLiteral("Choose a name without a slash"));
    const QByteArray targetPath = joinRawPath(parentRawPath(path), name.toUtf8());

    EntryFacts facts;
    if (targetPath == path) {
        if (describePath(path, &facts, nullptr)) {
            EntryOperationResult result;
            result.entry.standard = true;
            result.entry.facts = facts;
            return result;
        }
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("not-found"),
                                                       QStringLiteral("This path does not exist"));
    }
    if (exists(targetPath))
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("exists"),
            QStringLiteral("A file or folder with that name already exists"));

    QString error;
    const auto outcome = renameNoReplace(path, targetPath, &error);
    if (outcome == RenameResult::CrossDevice) {
        // A rename across filesystems is a copy plus a source removal, which
        // is what the previous QFile fallback did. The copy keeps raw names.
        CancelToken crossDevice;
        CopyState copy(crossDevice);
        QString copyError;
        if (!copyTree(path, targetPath, copy, &copyError))
            return vb::Result<EntryOperationResult>::fail(
                QStringLiteral("failed"), QStringLiteral("Could not rename the entry"));
        QString removeError;
        if (!removeTree(path, &removeError))
            return vb::Result<EntryOperationResult>::fail(
                QStringLiteral("failed"),
                QStringLiteral("Copied, but could not remove the original: %1").arg(removeError));
    } else if (outcome == RenameResult::Failed) {
        return vb::Result<EntryOperationResult>::fail(
            QStringLiteral("failed"), QStringLiteral("Could not rename the entry"));
    }

    if (!describePath(targetPath, &facts, nullptr))
        return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"),
                                                       QStringLiteral("Could not read the new name"));
    EntryOperationResult result;
    result.entry.standard = true;
    result.entry.facts = facts;
    return result;
}

// A paste is planned before it runs. This read-only pass lets the window ask
// about an existing target instead of silently creating "(copy)" or
// overwriting it; the actual transfer still goes through _copy.
vb::Result<ConflictsResult> FsBackend::_conflicts(const ConflictsRequest &request,
                                                    const CancelToken &cancel)
{
    if (request.sources.isEmpty())
        return vb::Result<ConflictsResult>::fail(QStringLiteral("invalid-argument"),
                                                  QStringLiteral("Choose at least one entry"));
    QByteArray destination;
    QString code;
    QString message;
    if (!resolveOperationPath(request.destination, &destination, &code, &message))
        return vb::Result<ConflictsResult>::fail(code, message);
    FileStat destinationStat;
    if (!statPath(destination, true, &destinationStat, nullptr) || !destinationStat.isDir())
        return vb::Result<ConflictsResult>::fail(QStringLiteral("not-directory"),
                                                  QStringLiteral("The destination is not a folder"));

    QVector<ConflictItem> conflicts;
    for (const OperationPathValue &value : request.sources) {
        if (cancel.cancelled())
            break;
        if (!value.valid)
            continue;
        const QByteArray &source = value.rawPath;
        FileStat stat;
        if (!statPath(source, false, &stat, nullptr))
            continue;
        const QByteArray target = joinRawPath(destination, nameRawPath(source));
        if (!exists(target))
            continue;
        ConflictItem item;
        item.path = displayPathText(source);
        item.hasPathKey = true;
        item.pathKey = QString::fromLatin1(pathKeyOf(source));
        item.name = displayNameText(nameRawPath(source));
        item.target = displayPathText(target);
        item.hasTargetKey = true;
        item.targetKey = QString::fromLatin1(pathKeyOf(target));
        item.isDir = stat.isDir() && !stat.isSymlink();
        item.size = stat.size;
        conflicts.append(item);
    }
    ConflictsResult result;
    result.destination = displayPathText(destination);
    result.hasDestinationKey = true;
    result.destinationKey = QString::fromLatin1(pathKeyOf(destination));
    result.conflicts = conflicts;
    result.cancelled = cancel.cancelled();
    return result;
}

vb::Result<TransferResult> FsBackend::_copy(const TransferRequest &request,
                                             const QJsonValue &id,
                                             const CancelToken &cancel)
{
    if (request.sources.isEmpty())
        return vb::Result<TransferResult>::fail(QStringLiteral("invalid-argument"),
                                                 QStringLiteral("Choose at least one entry"));
    QByteArray destination;
    QString code;
    QString message;
    if (!resolveOperationPath(request.destination, &destination, &code, &message))
        return vb::Result<TransferResult>::fail(code, message);
    FileStat destinationStat;
    if (!statPath(destination, true, &destinationStat, nullptr) || !destinationStat.isDir())
        return vb::Result<TransferResult>::fail(QStringLiteral("not-directory"),
                                                 QStringLiteral("The destination is not a folder"));
    const bool cut = request.cut();
    const bool overwriteAll = request.overwrite;
    const QStringList &overwritePaths = request.overwritePaths;
    const QStringList &skipPaths = request.skipPaths;
    const QHash<QString, QString> &renames = request.renames;

    CopyState state(cancel);
    OperationProgress progress(_emitter, id,
        cut ? QStringLiteral("move") : QStringLiteral("copy"));
    const auto publish = [&](const QByteArray &path) {
        progress.publish(displayPathText(path), state.done, state.total, state.done, state.total,
                         state.filesDone, state.filesTotal,
                         state.foldersDone, state.foldersTotal);
    };
    state.progress = publish;
    // Planning a tree is preparation. The per-entry callback lets a slow scan
    // cross the preparation threshold and show its card before data moves.
    progress.publish(displayPathText(destination), 0, 0, 0, 0, 0, 0, 0, 0, true);

    struct Source {
        QByteArray path;
        QByteArray name;
        TreeTotals totals;
    };
    QList<Source> plan;
    QStringList targets;
    QStringList targetKeys;
    QVector<OperationFailure> failed;
    QStringList skipped;
    const auto appendFailure = [&failed](const QString &path, const QString &message,
                                         bool withKey = false,
                                         const QByteArray *raw = nullptr) {
        OperationFailure failure;
        failure.path = path;
        failure.message = message;
        if (withKey && raw != nullptr) {
            failure.hasPathKey = true;
            failure.pathKey = QString::fromLatin1(pathKeyOf(*raw));
        }
        failed.append(failure);
    };
    const QByteArray destinationRoot = canonicalRaw(destination);
    const auto renamedName = [&](const QByteArray &source) -> QString {
        const QString byKey = renames
            .value(QString::fromLatin1(pathKeyOf(source))).trimmed();
        if (!byKey.isEmpty())
            return byKey;
        return renames.value(displayPathText(source)).trimmed();
    };
    const auto overwriteSource = [&](const QByteArray &source) {
        if (overwriteAll)
            return true;
        if (overwritePaths.isEmpty())
            return false;
        if (overwritePaths.contains(QString::fromLatin1(pathKeyOf(source))))
            return true;
        return overwritePaths.contains(displayPathText(source));
    };
    const auto skipSource = [&](const QByteArray &source) {
        if (skipPaths.isEmpty())
            return false;
        if (skipPaths.contains(QString::fromLatin1(pathKeyOf(source))))
            return true;
        return skipPaths.contains(displayPathText(source));
    };
    for (const OperationPathValue &value : request.sources) {
        if (cancel.cancelled())
            break;
        if (!value.valid) {
            appendFailure(value.display, QStringLiteral("The path identity is malformed"));
            continue;
        }
        const QByteArray &source = value.rawPath;
        if (skipSource(source)) {
            skipped.append(displayPathText(source));
            continue;
        }
        FileStat stat;
        if (!statPath(source, false, &stat, nullptr)) {
            appendFailure(displayPathText(source), QStringLiteral("No such file or directory"),
                          true, &source);
            continue;
        }
        if (!stat.isSymlink() && stat.isDir()
            && withinDirectory(destinationRoot, canonicalRaw(source))) {
            appendFailure(displayPathText(source),
                          QStringLiteral("A folder cannot be copied into itself"),
                          true, &source);
            continue;
        }
        if (cut && canonicalRaw(parentRawPath(source)) == destinationRoot
            && renamedName(source).isEmpty()) {
            skipped.append(displayPathText(source));
            continue;
        }
        const QByteArray shown = source;
        const TreeTotals totals = measureTree(source, cancel, 0, 64, true,
            [&] { progress.publish(displayPathText(shown), 0, 0, 0, 0, 0, 0, 0, 0, true); });
        state.total += totals.bytes;
        state.filesTotal += totals.files;
        state.foldersTotal += totals.folders;
        plan.append({source, nameRawPath(source), totals});
    }
    publish({});

    for (const Source &item : plan) {
        if (cancel.cancelled())
            break;
        const QByteArray &source = item.path;
        const bool overwriteItem = overwriteSource(source);
        QByteArray requestedName = item.name;
        const QString renamed = renamedName(source);
        if (!renamed.isEmpty()) {
            // Only the leaf is accepted: a pasted name must never walk out of
            // the destination the user chose.
            QString leaf;
            if (!cleanName(renamed, &leaf)) {
                appendFailure(displayPathText(source),
                              QStringLiteral("Choose a valid target name"));
                continue;
            }
            requestedName = leaf.toUtf8();
        }
        QByteArray target = joinRawPath(destination, requestedName);
        // Pasting a file into its own folder is a real conflict now: the
        // window asks for a new name instead of silently skipping the copy.
        // Rename suffixes the name; Overwrite must never delete the source
        // because in this case the source and target are the same path.
        if (overwriteItem) {
            const QByteArray realSource = joinRawPath(canonicalRaw(parentRawPath(source)),
                                                      item.name);
            const QByteArray realTarget = joinRawPath(destinationRoot, requestedName);
            if (realSource == realTarget) {
                skipped.append(displayPathText(source));
                continue;
            }
            if (withinDirectory(realSource, realTarget)) {
                appendFailure(displayPathText(source),
                              QStringLiteral("Cannot replace a parent of the source"),
                              true, &source);
                continue;
            }
        } else {
            target = uniqueTarget(destination, requestedName);
        }
        if (target == source) {
            skipped.append(displayPathText(source));
            continue;
        }
        if (target.isEmpty()) {
            appendFailure(displayPathText(source),
                          QStringLiteral("Could not choose a target name"));
            continue;
        }
        QString error;
        QByteArray stagingPath;
        std::shared_ptr<const StagedOutput> stagedOutput;
        QByteArray output = target;
        if (overwriteItem && exists(target)) {
            QByteArray pattern = joinRawPath(destination, QByteArrayLiteral(".vb-replace-XXXXXX"));
            pattern.append('\0');
            if (::mkdtemp(pattern.data()) == nullptr) {
                appendFailure(displayPathText(source),
                              QStringLiteral("Could not stage the replacement"));
                continue;
            }
            stagingPath = QByteArray(pattern.constData());
            output = joinRawPath(stagingPath, QByteArrayLiteral("entry"));
            const Directory staged = Directory::open(stagingPath, nullptr);
            stagedOutput = _stagedOutputs->observe(
                destination, staged.fd(), displayNameText(nameRawPath(target)),
                QByteArrayLiteral("entry"), id);
        }
        bool renamedSource = false;
        if (cut) {
            const auto outcome = renameNoReplace(source, output, &error);
            renamedSource = outcome == RenameResult::Moved;
            if (outcome == RenameResult::Failed) {
                if (!stagingPath.isEmpty()) {
                    QString ignored;
                    removeTree(stagingPath, &ignored);
                }
                appendFailure(displayPathText(source), error);
                continue;
            }
        }
        if (!renamedSource && !copyTree(source, output, state, &error)) {
            // A staging directory belongs to this attempt; leaving it behind
            // would show up as a stray.vb-replace-* in the destination.
            if (!stagingPath.isEmpty()) {
                QString ignored;
                removeTree(stagingPath, &ignored);
            }
            if (cancel.cancelled())
                break;
            appendFailure(displayPathText(source), error, true, &source);
            continue;
        }
        stagedOutput.reset();
        if (!stagingPath.isEmpty()
            && (cancel.cancelled() || !publishReplacement(output, target, &error))) {
            if (renamedSource) {
                QString rollbackError;
                if (renameNoReplace(output, source, &rollbackError) != RenameResult::Moved) {
                    error = QStringLiteral("The original is at %1. Could not restore it: %2")
                                .arg(displayPathText(output), rollbackError);
                    // The stage still owns the only copy of the source.
                    OperationFailure failure;
                    failure.path = displayPathText(source);
                    failure.message = error;
                    failure.hasRecoveryPathKey = true;
                    failure.recoveryPathKey = QString::fromLatin1(pathKeyOf(output));
                    failed.append(failure);
                    continue;
                }
            }
            QString ignored;
            removeTree(stagingPath, &ignored);
            if (!error.isEmpty())
                appendFailure(displayPathText(source), error);
            continue;
        }
        if (!stagingPath.isEmpty()) {
            QString stagingError;
            if (!removeTree(stagingPath, &stagingError)) {
                appendFailure(displayPathText(target),
                              QStringLiteral("Could not remove the replaced entry at %1")
                                  .arg(displayPathText(output)));
            }
        }
        if (renamedSource) {
            state.done += item.totals.bytes;
            state.filesDone += item.totals.files;
            state.foldersDone += item.totals.folders;
            publish(source);
        } else if (cut) {
            QString removeError;
            if (!removeTree(source, &removeError, {}, &cancel)) {
                appendFailure(displayPathText(source),
                              QStringLiteral("Copied, but could not remove the original: %1")
                                  .arg(removeError));
            }
        }
        targets.append(displayPathText(target));
        targetKeys.append(QString::fromLatin1(pathKeyOf(target)));
    }
    publish({});
    const bool cancelled = cancel.cancelled();

    const qint64 elapsed = progress.elapsed();
    TransferResult result;
    result.targets = targets;
    result.hasTargetKeys = true;
    result.targetKeys = targetKeys;
    result.failed = failed;
    result.skipped = skipped;
    result.moved = cut;
    result.hasMoved = true;
    result.cancelled = cancelled;
    result.bytes = state.done;
    result.hasBytes = true;
    result.summary = operationSummaryTyped(state.filesDone, state.foldersDone,
                                           state.done, elapsed);
    result.hasSummary = true;
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

vb::Result<TrashResult> FsBackend::_trash(const TrashRequest &request, const QJsonValue &id,
                                           const CancelToken &cancel)
{
    const QVector<OperationPathValue> &paths = request.paths;
    if (paths.isEmpty())
        return vb::Result<TrashResult>::fail(QStringLiteral("invalid-argument"),
                                              QStringLiteral("Choose at least one entry"));

    const TrashPaths trash = trashPaths();
    const QByteArray &filesDir = trash.files;
    const QByteArray &infoDir = trash.info;
    if (!makeParentDirs(joinRawPath(filesDir, QByteArrayLiteral("x")))
        || !makeParentDirs(joinRawPath(infoDir, QByteArrayLiteral("x"))))
        return vb::Result<TrashResult>::fail(QStringLiteral("failed"),
                                              QStringLiteral("Could not create the trash folders"));

    QStringList trashed;
    QVector<OperationFailure> failed;
    const auto appendFailure = [&failed](const QString &path, const QString &message) {
        OperationFailure failure;
        failure.path = path;
        failure.message = message;
        failed.append(failure);
    };
    qint64 trashedFiles = 0;
    qint64 trashedFolders = 0;
    qint64 trashedBytes = 0;
    bool countsExact = true;
    const qint64 total = paths.size();
    bool cancelled = false;
    // An undefined id marks a quiet trash: the caller (for example archive
    // extraction with trashSource) already owns the operation card.
    OperationProgress progress(id.isUndefined() ? Emitter{} : _emitter, id, QStringLiteral("trash"));
    progress.publish({}, 0, total, 0, 0, 0, total);
    for (int index = 0; index < paths.size(); ++index) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        const OperationPathValue &value = paths.at(index);
        progress.publish(value.display, index, total, 0, 0, trashed.size(), total);
        if (!value.valid) {
            appendFailure(value.display, QStringLiteral("The path identity is malformed"));
            continue;
        }
        const QByteArray &path = value.rawPath;
        const QByteArray home = QDir::homePath().toUtf8();
        if (path == "/" || path == home) {
            appendFailure(displayPathText(path),
                          QStringLiteral("This location cannot be moved to the trash"));
            continue;
        }
        FileStat stat;
        if (!statPath(path, false, &stat, nullptr)) {
            appendFailure(displayPathText(path), QStringLiteral("No such file or directory"));
            continue;
        }
        if (!stat.isSymlink() && stat.isDir()
            && withinDirectory(canonicalRaw(filesDir), canonicalRaw(path))) {
            appendFailure(displayPathText(path), QStringLiteral("The folder contains the Trash"));
            continue;
        }
        // A payload and its metadata share a name. Reserve the record
        // exclusively, including when another writer has not moved its file yet.
        const QByteArray leaf = nameRawPath(path);
        QByteArray target;
        QByteArray recordPath;
        int recordFd = -1;
        for (int i = 1; i <= 10000 && !cancel.cancelled(); ++i) {
            const QByteArray name = i == 1 ? leaf
                : taggedName(leaf, QByteArrayLiteral(" ") + QByteArray::number(i));
            target = joinRawPath(filesDir, name);
            if (exists(target))
                continue;
            recordPath = joinRawPath(infoDir, name + QByteArrayLiteral(".trashinfo"));
            recordFd = ::open(recordPath.constData(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            if (recordFd >= 0 || errno != EEXIST)
                break;
        }
        if (recordFd < 0) {
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            appendFailure(displayPathText(path),
                          QStringLiteral("Could not reserve a trash record"));
            continue;
        }
        const QByteArray record = QByteArrayLiteral("[Trash Info]\nPath=")
            + encodeTrashPath(path)
            + QByteArrayLiteral("\nDeletionDate=")
            + QDateTime::currentDateTime().toString(QStringLiteral("yyyy-MM-ddTHH:mm:ss")).toUtf8()
            + QByteArrayLiteral("\n");
        ssize_t written = 0;
        while (written < record.size()) {
            const ssize_t count = ::write(recordFd, record.constData() + written,
                                          size_t(record.size() - written));
            if (count < 0 && errno == EINTR)
                continue;
            if (count <= 0)
                break;
            written += count;
        }
        const bool synced = written == record.size() && ::fsync(recordFd) == 0;
        const bool recordOk = ::close(recordFd) == 0 && synced;
        if (!recordOk) {
            ::unlink(recordPath.constData());
            appendFailure(displayPathText(path),
                          QStringLiteral("Could not write the trash record"));
            continue;
        }
        QString error;
        auto outcome = renameNoReplace(path, target, &error);
        if (outcome == RenameResult::CrossDevice) {
            CopyState state(cancel);
            if (copyTree(path, target, state, &error)) {
                // Source removal can fail partway. Preserve the complete copy
                // and its restore record once removal has started.
                if (!removeTree(path, &error, {}, &cancel))
                    appendFailure(displayPathText(path), error);
                outcome = RenameResult::Moved;
            }
        }
        if (outcome != RenameResult::Moved) {
            ::unlink(recordPath.constData());
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            appendFailure(displayPathText(path), error);
            continue;
        }
        trashed.append(displayPathText(target));
        if (stat.isDir() && !stat.isSymlink()) {
            ++trashedFolders;
            // A folder's contents are not counted: measuring the tree just to
            // print a total would add a full traversal to a rename.
            countsExact = false;
        } else {
            ++trashedFiles;
            trashedBytes += qint64(stat.size);
        }
    }
    const qint64 elapsed = progress.elapsed();
    progress.publish({}, trashed.size(), total, 0, 0, trashed.size(), total);
    TrashResult result;
    result.trashed = trashed;
    result.failed = failed;
    result.cancelled = cancelled;
    result.summary = operationSummaryTyped(trashedFiles, trashedFolders, trashedBytes,
                                           elapsed, countsExact);
    result.hasSummary = true;
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

Reply FsBackend::_trashExtractedArchive(const Reply &reply, const CancelToken &cancel)
{
    const QByteArray source = _extraction.takeTrashSource();
    if (!reply.isOk() || source.isEmpty())
        return reply;
    TrashRequest request;
    OperationPathValue value;
    value.display = displayPathText(source);
    value.valid = true;
    value.rawPath = source;
    request.paths.append(value);
    const auto outcome = _trash(request, QJsonValue(), cancel);
    if (!outcome.ok())
        return Reply::fail(outcome.errorCode(), outcome.errorMessage());
    const TrashResult &result = outcome.value();
    if (result.cancelled)
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The archive operation was cancelled."));
    if (!result.failed.isEmpty())
        return Reply::fail(QStringLiteral("trash-failed"),
            QStringLiteral("The archive was extracted, but it could not be moved to the Trash: %1")
                .arg(result.failed.first().message));
    if (result.trashed.isEmpty())
        return Reply::fail(QStringLiteral("trash-failed"),
            QStringLiteral("The archive was extracted, but it could not be moved to the Trash."));
    return reply;
}

vb::Result<TrashListResult> FsBackend::_trashList(const CancelToken &cancel)
{
    const TrashPaths paths = trashPaths();
    QVector<TrashEntry> entries;
    qint64 count = 0;

    int openError = 0;
    Directory records = Directory::open(paths.info, &openError);
    if (records.isOpen()) {
        QByteArray recordName;
        unsigned char type = DT_UNKNOWN;
        while (!cancel.cancelled() && records.next(&recordName, &type)) {
            if (!recordName.endsWith(QByteArrayLiteral(".trashinfo")))
                continue;
            const QByteArray name = recordName.chopped(10);
            if (name.isEmpty())
                continue;
            const QByteArray trashFile = joinRawPath(paths.files, name);
            FileStat stat;
            if (!statPath(trashFile, false, &stat, nullptr))
                continue;
            const TrashRecord record = readTrashRecord(joinRawPath(paths.info, recordName));
            if (record.originalPath.isEmpty())
                continue;

            EntryFacts facts;
            if (!describePath(trashFile, &facts, nullptr))
                continue;
            facts.name = displayNameText(nameRawPath(record.originalPath));
            facts.path = displayPathText(trashFile);
            facts.pathBytes = trashFile;
            facts.typeLabel = QStringLiteral("Trash item");
            facts.modified = record.deleted;

            TrashEntry entry;
            entry.entry.standard = true;
            entry.entry.facts = facts;
            entry.trashPath = displayPathText(trashFile);
            entry.originalPath = displayPathText(record.originalPath);
            entry.originalPathKey = QString::fromLatin1(pathKeyOf(record.originalPath));
            entry.deleted = record.deleted;
            entries.append(entry);
            ++count;
        }
    }

    TrashListResult result;
    result.entries = entries;
    result.count = count;
    return result;
}

vb::Result<RestoreTrashResult> FsBackend::_restoreTrash(const RestoreTrashRequest &request,
                                                        const QJsonValue &id,
                                                        const CancelToken &cancel)
{
    const QVector<OperationPathValue> &paths = request.paths;
    if (paths.isEmpty())
        return vb::Result<RestoreTrashResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("Choose at least one trash entry"));
    const TrashPaths trash = trashPaths();
    QStringList restored;
    QVector<OperationFailure> failed;
    const auto appendFailure = [&failed](const QString &path, const QString &message) {
        OperationFailure failure;
        failure.path = path;
        failure.message = message;
        failed.append(failure);
    };
    qint64 restoredFiles = 0;
    qint64 restoredFolders = 0;
    qint64 restoredBytes = 0;
    bool countsExact = true;
    const qint64 total = paths.size();
    bool cancelled = false;
    // Each entry is restored independently: a bad record or a
    // failed move lands in `failed` and never stops the remaining
    // entries. The trash info record is unlinked only after its
    // data file has actually moved (or been copied across
    // devices and the source removed).
    OperationProgress progress(_emitter, id, QStringLiteral("restore"));
    progress.publish({}, 0, total, 0, 0, 0, total);
    for (int index = 0; index < paths.size(); ++index) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        const OperationPathValue &value = paths.at(index);
        progress.publish(value.display, index, total, 0, 0, restored.size(), total);
        if (!value.valid || parentRawPath(value.rawPath) != trash.files) {
            appendFailure(value.display, QStringLiteral("Not a trash entry"));
            continue;
        }
        const QByteArray &trashFile = value.rawPath;
        const QByteArray recordPath = trashInfoFor(trashFile);
        const QByteArray original = readTrashRecord(recordPath).originalPath;
        QByteArray target;
        if (original.isEmpty() || !cleanRawPath(original, &target)) {
            appendFailure(displayPathText(trashFile),
                          QStringLiteral("The trash record has no usable original path"));
            continue;
        }
        if (!makeParentDirs(target)) {
            appendFailure(displayPathText(trashFile),
                          QStringLiteral("Could not create the original folder"));
            continue;
        }
        const QByteArray destination = uniqueTarget(parentRawPath(target), nameRawPath(target));
        if (destination.isEmpty()) {
            appendFailure(displayPathText(trashFile),
                          QStringLiteral("Could not choose a target name"));
            continue;
        }
        QString error;
        auto outcome = renameNoReplace(trashFile, destination, &error);
        if (outcome == RenameResult::CrossDevice) {
            CopyState state(cancel);
            if (copyTree(trashFile, destination, state, &error)) {
                if (!removeTree(trashFile, &error, {}, &cancel)) {
                    // Both the completed destination and the remaining Trash
                    // entry are recoverable if source removal stops midway.
                    restored.append(displayPathText(destination));
                } else {
                    outcome = RenameResult::Moved;
                }
            }
        }
        if (outcome != RenameResult::Moved) {
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            appendFailure(displayPathText(trashFile), error);
            continue;
        }
        ::unlink(recordPath.constData());
        restored.append(displayPathText(destination));
        FileStat restoredStat;
        if (statPath(destination, false, &restoredStat, nullptr)) {
            if (restoredStat.isDir() && !restoredStat.isSymlink()) {
                ++restoredFolders;
                countsExact = false;
            } else {
                ++restoredFiles;
                restoredBytes += qint64(restoredStat.size);
            }
        }
    }
    const qint64 elapsed = progress.elapsed();
    progress.publish({}, restored.size(), total, 0, 0, restored.size(), total);
    RestoreTrashResult result;
    result.restored = restored;
    result.failed = failed;
    result.cancelled = cancelled;
    result.summary = operationSummaryTyped(restoredFiles, restoredFolders, restoredBytes,
                                           elapsed, countsExact);
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

vb::Result<EmptyTrashResult> FsBackend::_emptyTrash(const EmptyTrashRequest &,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel)
{
    const TrashPaths paths = trashPaths();
    const QByteArray folders[] = {paths.files, paths.info};
    qint64 removed = 0;
    qint64 total = 0;
    qint64 plannedFiles = 0;
    qint64 plannedFolders = 0;
    qint64 plannedBytes = 0;
    bool allPlanned = true;
    OperationProgress progress(_emitter, id, QStringLiteral("emptyTrash"));
    progress.publish(displayPathText(paths.files), 0, 0, 0, 0, 0, 0, 0, 0, true);
    for (const QByteArray &folder : folders) {
        Directory children = Directory::open(folder, nullptr);
        if (!children.isOpen())
            continue;
        QByteArray name;
        unsigned char type = DT_UNKNOWN;
        while (!cancel.cancelled() && children.next(&name, &type)) {
            const QByteArray path = joinRawPath(folder, name);
            const TreeTotals tree = measureTree(path, cancel, 0, 64, true,
                [&] { progress.publish(displayPathText(paths.files), 0, 0, 0, 0, 0, 0, 0, 0, true); });
            total += tree.files + tree.folders;
            plannedFiles += tree.files;
            plannedFolders += tree.folders;
            plannedBytes += tree.bytes;
        }
    }
    qint64 done = 0;
    progress.publish({}, 0, total);
    QVector<OperationFailure> failed;
    qint64 failedFiles = 0;
    qint64 failedFolders = 0;
    for (const QByteArray &folder : folders) {
        Directory children = Directory::open(folder, nullptr);
        if (!children.isOpen())
            continue;
        QByteArray name;
        unsigned char type = DT_UNKNOWN;
        while (!cancel.cancelled() && children.next(&name, &type)) {
            if (folder == paths.info && name.endsWith(QByteArrayLiteral(".trashinfo"))) {
                FileStat payload;
                if (statPath(joinRawPath(paths.files, name.chopped(10)), false, &payload, nullptr))
                    continue;
            }
            const QByteArray path = joinRawPath(folder, name);
            QString error;
            if (removeTree(path, &error, [&](const QByteArray &gone) {
                    ++done;
                    progress.publish(displayPathText(gone), done, total, 0, 0, done, total);
                }, &cancel)) {
                // Thumbnails shown for Trash rows are keyed by the Trash path.
                if (folder == paths.files)
                    _thumbnails.forget(path);
                ++removed;
            } else if (!cancel.cancelled()) {
                // A permission failure leaves a tree behind. Count what the
                // user can see so the notification can say how many files and
                // folders are still there, not just that one entry failed.
                const TreeTotals left = measureTree(path, cancel, 0, 64, true);
                failedFiles += left.files;
                failedFolders += left.folders;
                OperationFailure failure;
                failure.path = displayPathText(path);
                failure.message = error;
                failure.hasCounts = true;
                failure.files = left.files;
                failure.folders = left.folders;
                failed.append(failure);
            }
        }
    }
    const bool cancelled = cancel.cancelled();
    progress.publish({}, done, total, 0, 0, done, total);
    const qint64 elapsed = progress.elapsed();
    // The sizing pass above already visited both Trash folders; an empty run
    // reports exactly what it measured. A partial failure or cancellation
    // leaves only the removed-entry count as a lower bound.
    const bool counted = allPlanned && failed.isEmpty() && !cancelled;
    EmptyTrashResult result;
    result.removed = removed;
    result.failed = failed;
    result.failedFiles = failedFiles;
    result.failedFolders = failedFolders;
    result.cancelled = cancelled;
    result.summary = counted
        ? operationSummaryTyped(plannedFiles, plannedFolders, plannedBytes, elapsed)
        : operationSummaryTyped(done, 0, 0, elapsed, false);
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

vb::Result<DeleteResult> FsBackend::_remove(const DeleteRequest &request,
                                            const QJsonValue &id,
                                            const CancelToken &cancel)
{
    const QVector<OperationPathValue> &paths = request.paths;
    if (paths.isEmpty())
        return vb::Result<DeleteResult>::fail(QStringLiteral("invalid-argument"),
                                               QStringLiteral("Choose at least one entry"));

    QStringList deleted;
    QVector<OperationFailure> failed;
    const auto appendFailure = [&failed](const QString &path, const QString &message) {
        OperationFailure failure;
        failure.path = path;
        failure.message = message;
        failed.append(failure);
    };
    qint64 total = 0;
    qint64 plannedFiles = 0;
    qint64 plannedFolders = 0;
    qint64 plannedBytes = 0;
    bool allPlanned = true;
    OperationProgress progress(_emitter, id, QStringLiteral("delete"));
    progress.publish(paths.first().display, 0, 0, 0, 0, 0, 0, 0, 0, true);
    const QByteArray home = QDir::homePath().toUtf8();
    for (const OperationPathValue &value : paths) {
        if (cancel.cancelled())
            break;
        if (value.valid && value.rawPath != "/" && value.rawPath != home) {
            const QByteArray &counted = value.rawPath;
            const TreeTotals tree = measureTree(counted, cancel, 0, 64, true,
                [&] { progress.publish(displayPathText(counted), 0, 0, 0, 0, 0, 0, 0, 0, true); });
            total += tree.files + tree.folders;
            // The counting pass already statted every entry; the summary
            // reuses it instead of inventing one file per selection.
            plannedFiles += tree.files;
            plannedFolders += tree.folders;
            plannedBytes += tree.bytes;
        } else {
            allPlanned = false;
        }
    }
    qint64 done = 0;
    bool cancelled = false;
    progress.publish({}, 0, total, 0, 0, 0, total);
    for (const OperationPathValue &value : paths) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        if (!value.valid) {
            appendFailure(value.display, QStringLiteral("The path identity is malformed"));
            continue;
        }
        const QByteArray &path = value.rawPath;
        if (path == "/" || path == home) {
            appendFailure(displayPathText(path), QStringLiteral("This location is protected"));
            continue;
        }
        QString error;
        if (!removeTree(path, &error, [&](const QByteArray &gone) {
                const qint64 next = ++done;
                progress.publish(displayPathText(gone), next, total, 0, 0, next, total);
            }, &cancel)) {
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            appendFailure(displayPathText(path), error);
            continue;
        }
        // Permanent removal succeeded. Trash moves never reach this call, so
        // a recoverable file keeps its thumbnail; a folder forgets every
        // cached variant of the entries that lived below it.
        _thumbnails.forget(path);
        const TrashPaths trash = trashPaths();
        if (parentRawPath(path) == trash.files)
            ::unlink(trashInfoFor(path).constData());
        deleted.append(displayPathText(path));
    }
    progress.publish({}, done, total, 0, 0, done, total);
    const qint64 elapsed = progress.elapsed();
    const bool counted = allPlanned && failed.isEmpty() && !cancelled;
    DeleteResult result;
    result.deleted = deleted;
    result.failed = failed;
    result.cancelled = cancelled;
    result.summary = counted
        ? operationSummaryTyped(plannedFiles, plannedFolders, plannedBytes, elapsed)
        : operationSummaryTyped(done, 0, 0, elapsed, false);
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

vb::Result<ShredResult> FsBackend::_shred(const ShredRequest &request,
                                          const QJsonValue &id,
                                          const CancelToken &cancel)
{
    if (request.paths.isEmpty())
        return vb::Result<ShredResult>::fail(QStringLiteral("invalid-argument"),
                                               QStringLiteral("Choose at least one file"));
    if (request.iterations < 0 || request.iterations > 100)
        return vb::Result<ShredResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("The number of passes must be between 0 and 100"));
    const QString removeMode = request.removeMode.trimmed().toLower();
    if (request.remove && removeMode != QLatin1String("wipesync")
        && removeMode != QLatin1String("wipe")
        && removeMode != QLatin1String("unlink"))
        return vb::Result<ShredResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("Unknown file removal method"));
    const QString size = request.size.trimmed();
    if (!size.isEmpty() && !shredSizeValid(size))
        return vb::Result<ShredResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("The size must be bytes or use a suffix such as K, M or G"));
    const QString randomSource = request.randomSource.trimmed();
    if (!randomSource.isEmpty()
        && (randomSource.contains(QChar::Null)
            || !randomSource.startsWith(QLatin1Char('/'))))
        return vb::Result<ShredResult>::fail(
            QStringLiteral("invalid-argument"),
            QStringLiteral("The random source must be an absolute path"));

    QByteArray program;
    if (!findShredProgram(&program))
        return vb::Result<ShredResult>::fail(
            QStringLiteral("unavailable"),
            QStringLiteral("GNU shred is not available. Install coreutils."));

    // The whole selection is validated before any byte is written. A folder
    // or a non-regular entry refuses the request outright so the backend
    // enforces the same rule the menu applies; a file that vanished since the
    // listing keeps its own per-file failure instead of blocking its
    // siblings.
    struct PlannedShred {
        bool ready = false;
        QString failure;
    };
    QVector<PlannedShred> planned;
    planned.reserve(request.paths.size());
    qint64 plannedBytes = 0;
    for (const OperationPathValue &value : request.paths) {
        PlannedShred entry;
        if (!value.valid || value.rawPath.isEmpty() || value.rawPath[0] != '/') {
            entry.failure = QStringLiteral("The path identity is malformed");
        } else {
            FileStat stat;
            int statError = 0;
            if (statPath(value.rawPath, false, &stat, &statError)) {
                if (stat.isDir())
                    return vb::Result<ShredResult>::fail(
                        QStringLiteral("invalid-argument"),
                        QStringLiteral("Folders cannot be shredded"));
                if (!stat.isRegular())
                    return vb::Result<ShredResult>::fail(
                        QStringLiteral("invalid-argument"),
                        QStringLiteral("Only regular files can be shredded"));
                entry.ready = true;
                plannedBytes += qint64(stat.size);
            } else if (statError == ENOENT || statError == ENOTDIR) {
                entry.failure = QStringLiteral("This file no longer exists");
            } else if (statError == EACCES || statError == EPERM) {
                entry.failure = QStringLiteral("Permission denied");
            } else {
                entry.failure = QStringLiteral("This file cannot be shredded");
            }
        }
        planned.append(entry);
    }

    std::vector<QByteArray> baseArgs;
    baseArgs.push_back(QByteArrayLiteral("--iterations=")
        + QByteArray::number(request.iterations));
    if (request.zero)
        baseArgs.push_back(QByteArrayLiteral("-z"));
    if (request.remove)
        baseArgs.push_back(QByteArrayLiteral("--remove=") + removeMode.toLatin1());
    if (request.force)
        baseArgs.push_back(QByteArrayLiteral("--force"));
    if (request.exact)
        baseArgs.push_back(QByteArrayLiteral("-x"));
    if (!size.isEmpty())
        baseArgs.push_back(QByteArrayLiteral("--size=") + size.toUtf8());
    if (!randomSource.isEmpty()) {
        baseArgs.push_back(QByteArrayLiteral("--random-source=")
            + QFile::encodeName(randomSource));
    }

    QStringList shredded;
    QVector<OperationFailure> failed;
    const auto appendFailure = [&failed](const OperationPathValue &value,
                                         const QString &display, const QString &message) {
        OperationFailure failure;
        failure.path = display;
        if (!value.rawPath.isEmpty()) {
            failure.hasPathKey = true;
            failure.pathKey = QString::fromLatin1(pathKeyOf(value.rawPath));
        }
        failure.message = message;
        failed.append(failure);
    };

    const qint64 total = request.paths.size();
    qint64 done = 0;
    bool cancelled = false;
    OperationProgress progress(_emitter, id, QStringLiteral("shred"));
    progress.publish(request.paths.first().display, 0, total, 0, 0, 0, total);
    for (qsizetype i = 0; i < request.paths.size(); ++i) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        const OperationPathValue &value = request.paths.at(i);
        const PlannedShred &entry = planned.at(i);
        const QString display = value.rawPath.isEmpty()
            ? value.display : displayPathText(value.rawPath);
        if (!entry.ready) {
            appendFailure(value, display, entry.failure);
            continue;
        }
        progress.publish(display, done, total, 0, 0, done, total);
        std::vector<QByteArray> args = baseArgs;
        args.push_back(QByteArrayLiteral("--"));
        args.push_back(value.rawPath);
        const ShredProcessOutcome outcome = runShredProcess(program, args, cancel);
        if (outcome.succeeded) {
            // The bytes are gone even when the entry stays (--remove omitted):
            // every cached thumbnail of the old content is stale.
            _thumbnails.forget(value.rawPath);
            shredded.append(display);
            ++done;
            progress.publish(display, done, total, 0, 0, done, total);
        } else if (outcome.cancelled || cancel.cancelled()) {
            cancelled = true;
            break;
        } else {
            appendFailure(value, display,
                outcome.failedToStart ? QStringLiteral("Could not start shred")
                    : shredErrorText(outcome.stderrText, value.rawPath));
        }
    }
    progress.publish({}, done, total, 0, 0, done, total);
    const qint64 elapsed = progress.elapsed();
    const bool counted = failed.isEmpty() && !cancelled
        && shredded.size() == request.paths.size();
    ShredResult result;
    result.shredded = shredded;
    result.failed = failed;
    result.cancelled = cancelled;
    result.summary = counted
        ? operationSummaryTyped(shredded.size(), 0, plannedBytes, elapsed)
        : operationSummaryTyped(done, 0, 0, elapsed, false);
    result.hasNotice = true;
    result.notice = progress.settle();
    return result;
}

Reply FsBackend::_open(const QJsonObject &request, const CancelToken &cancel)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    if (RemoteService::isRemoteUri(requested))
        return RemoteService::open(requested,
            request.value(QStringLiteral("username")).toString(),
            request.value(QStringLiteral("password")).toString(), cancel);
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (DeviceService::isAdminPath(displayPathText(path)))
        return _devices.adminOpen(displayPathText(path), cancel);
    FileStat stat;
    if (!statPath(path, false, &stat, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));
    // Open the raw path through GIO: the GFile percent-encodes the actual
    // bytes, so a name that is not valid UTF-8 reaches the handler intact.
    GFile *file = g_file_new_for_path(path.constData());
    gchar *uri = g_file_get_uri(file);
    GAppLaunchContext *context = g_app_launch_context_new();
    QByteArray token = qgetenv("XDG_ACTIVATION_TOKEN");
    if (token.isEmpty())
        token = qgetenv("DESKTOP_STARTUP_ID");
    if (!token.isEmpty()) {
        g_app_launch_context_setenv(context, "XDG_ACTIVATION_TOKEN", token.constData());
        g_app_launch_context_setenv(context, "DESKTOP_STARTUP_ID", token.constData());
    }
    GError *launchError = nullptr;
    const gboolean launched = uri != nullptr
        && g_app_info_launch_default_for_uri(uri, context, &launchError);
    if (launchError != nullptr)
        g_error_free(launchError);
    g_object_unref(context);
    g_free(uri);
    g_object_unref(file);
    if (!launched)
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not launch the default application"));
    return Reply::ok(QJsonObject{
        {QStringLiteral("path"), displayPathText(path)},
        {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))},
    });
}

Reply FsBackend::_execute(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (DeviceService::isAdminPath(displayPathText(path)))
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("Root-only files cannot be executed here"));
    FileStat stat;
    if (!statPath(path, true, &stat, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));
    if (!stat.isRegular())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Only regular files can be run"));
    if (::access(path.constData(), X_OK) != 0)
        return Reply::fail(QStringLiteral("denied"),
                           QStringLiteral("This file is not executable"));
    if (!spawnExecutableDetached(path))
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not execute the file"));
    return Reply::ok(QJsonObject{
        {QStringLiteral("path"), displayPathText(path)},
        {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))},
    });
}

// A chosen application is launched by the native service, which hands the
// unchanged paths to GIO. The window never builds an argv or a shell command.
Reply FsBackend::_openWith(const QJsonObject &request)
{
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    if (paths.isEmpty())
        return ApplicationService::launch(request);
    QJsonArray uris;
    for (const QJsonValue &value : paths) {
        QByteArray raw;
        int code = 0;
        if (!requestPathValue(value, &raw, &code))
            return Reply::fail(QStringLiteral("invalid-path"),
                               QStringLiteral("The path identity is malformed"));
        FileStat facts;
        if (!statPath(raw, false, &facts, nullptr))
            return Reply::fail(QStringLiteral("not-found"),
                               QStringLiteral("This path does not exist"));
        uris.append(QString::fromLatin1(fileUriOf(raw)));
    }
    QJsonObject forwarded = request;
    forwarded.insert(QStringLiteral("uris"), uris);
    return ApplicationService::launch(forwarded);
}

Reply FsBackend::_openTerminal(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    FileStat stat;
    if (!statPath(path, true, &stat, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));
    const QByteArray folder = stat.isDir() ? path : parentRawPath(path);
    // xdg-terminal-exec treats its trailing operands as the command to run
    // inside the terminal, not as a working directory. A bare folder there
    // makes the terminal try to exec a directory and exit; --dir is the
    // working-directory option.
    if (!spawnDetached({QByteArrayLiteral("xdg-terminal-exec"),
                        QByteArrayLiteral("--dir=") + folder}))
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not launch a terminal"));
    return Reply::ok(QJsonObject{
        {QStringLiteral("path"), displayPathText(folder)},
        {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(folder))},
    });
}
