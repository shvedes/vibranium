#include "fsbackend.h"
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
#include <QProcess>
#include <QSaveFile>
#include <QSet>
#include <QSocketNotifier>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QThread>
#include <QTimer>
#include <QUrl>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <fnmatch.h>
#include <mutex>
#include <optional>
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
struct ListOrder {
    QString key = QStringLiteral("name");
    bool descending = false;
    bool foldersFirst = true;
    bool hiddenLast = false;
    // (0 glob, 1 MIME, 2 legacy case-insensitive glob)
    QVector<QPair<quint32, QString>> patterns;
    qint64 minSize = -1;
    qint64 maxSize = -1;
    bool active = false;
    QString stamp() const
    {
        QStringList parts{key, descending ? "1" : "0", foldersFirst ? "1" : "0",
                          hiddenLast ? "1" : "0",
                          QStringLiteral("%1:%2").arg(minSize).arg(maxSize)};
        for (const auto &pattern : patterns)
            parts.append(QStringLiteral("%1:%2").arg(pattern.first).arg(pattern.second));
        return parts.join("|");
    }
};

ListOrder parseListOrder(const QJsonObject &request)
{
    ListOrder order;
    const bool hasSort = request.contains(QStringLiteral("sortKey"))
        || request.contains(QStringLiteral("sortDescending"))
        || request.contains(QStringLiteral("foldersFirst"))
        || request.contains(QStringLiteral("hiddenLast"));
    const QJsonValue patterns = request.value(QStringLiteral("filterPatterns"));
    const bool hasSize = request.contains(QStringLiteral("minSize"))
        || request.contains(QStringLiteral("maxSize"));
    if (!hasSort && !patterns.isArray() && !hasSize)
        return order;
    order.active = true;
    const QString key = request.value(QStringLiteral("sortKey")).toString();
    if (key == QLatin1String("size") || key == QLatin1String("modified")
        || key == QLatin1String("type"))
        order.key = key;
    order.descending = request.value(QStringLiteral("sortDescending")).toBool();
    order.foldersFirst = request.value(QStringLiteral("foldersFirst")).toBool(true);
    order.hiddenLast = request.value(QStringLiteral("hiddenLast")).toBool();
    if (hasSize) {
        order.minSize = request.value(QStringLiteral("minSize")).toInteger(-1);
        order.maxSize = request.value(QStringLiteral("maxSize")).toInteger(-1);
    }
    if (patterns.isArray()) {
        for (const QJsonValue &entry : patterns.toArray()) {
            const QJsonObject pattern = entry.toObject();
            order.patterns.append({quint32(pattern.value(QStringLiteral("type")).toInt()),
                                   pattern.value(QStringLiteral("pattern")).toString()});
        }
    }
    return order;
}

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

bool listFilterMatches(const EntryFacts &facts, const ListOrder &order)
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
    for (const auto &pattern : order.patterns) {
        if (pattern.first == 1) {
            if (mimePatternMatches(facts.mime, pattern.second))
                return true;
        } else if (pattern.first == 2) {
            // Legacy internal-picker glob: the frontend normalized bare
            // extensions to explicit patterns; matching stays
            // case-insensitive with literal brackets/backslashes escaped
            // by the sender, mirroring globToRegExp in FilePickerModel.
            if (::fnmatch(pattern.second.toUtf8().constData(), name.constData(),
                          FNM_CASEFOLD | FNM_NOESCAPE) == 0)
                return true;
        } else if (::fnmatch(pattern.second.toUtf8().constData(), name.constData(),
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
int listOrderCompare(const EntryFacts &a, const EntryFacts &b, const ListOrder &order)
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
    else if (order.key == QLatin1String("type")) {
        const int typeOrder = byName(a.typeLabel, b.typeLabel);
        if (typeOrder != 0)
            return order.descending ? -typeOrder : typeOrder;
        return byName(a.name, b.name);
    } else {
        result = byName(a.name, b.name);
    }
    if (result == 0 && (order.key == QLatin1String("size")
                        || order.key == QLatin1String("modified")))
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
    // A streamed search fills `pending` and publishes it in batches, so the
    // window paints the first hits instead of waiting for the whole walk.
    // A plain search keeps building `rows` for its single terminal reply.
    QByteArray rows;
    QByteArray pending;
    qint64 count = 0;
    qint64 pendingCount = 0;
    qint64 visited = 0;
    bool truncated = false;
    bool published = false;
    bool streaming = false;
    FsBackend::ChunkSink sink;
    QElapsedTimer clock;

    // The count threshold bounds the bytes per frame; the elapsed check keeps
    // a sparse walk from holding a single match back behind a full batch.
    void publish(bool flush)
    {
        if (!streaming || sink == nullptr || pending.isEmpty())
            return;
        // The first match is published on its own so the window can paint a
        // result at the earliest possible moment; the remaining batches
        // bound the bytes per frame.
        constexpr qint64 firstBatch = 1;
        constexpr qint64 nextBatch = 160;
        const qint64 threshold = published ? nextBatch : firstBatch;
        if (!flush && pendingCount < threshold && clock.elapsed() < 60)
            return;
        QByteArray body;
        body.reserve(pending.size() + 16);
        body += "\"entries\":[";
        body += pending;
        body += ']';
        sink(std::move(body));
        pending.clear();
        pendingCount = 0;
        published = true;
        clock.restart();
    }
};

void searchDirectory(Directory &directory, const QByteArray &path,
                     const QString &relative, int depth, const QString &query,
                     bool showHidden, int limit, SearchResult &result,
                     const CancelToken &cancel)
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
        if (entryRelative.contains(query, Qt::CaseInsensitive)) {
            EntryFacts facts;
            if (describeAt(directory.fd(), path, name, &facts, nullptr)) {
                // The name carries its own dotfile bit; a plain name inside a
                // dotfile folder inherits that subtree's hidden state so the
                // window's local filter hides both.
                facts.hidden = facts.hidden || hiddenPath(entryRelative);
                QByteArray &target = result.streaming ? result.pending : result.rows;
                if (!target.isEmpty())
                    target += ',';
                appendEntry(target, facts);
                ++result.count;
                if (result.streaming) {
                    ++result.pendingCount;
                    result.publish(false);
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
            searchDirectory(child, joinRawPath(path, name), entryRelative,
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
    DirectoryWatcher(FsBackend::Emitter &emitEvent, StagedOutputs &outputs)
        : _emit(emitEvent), _outputs(outputs)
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
            return;
        }
        const QByteArray canonical = slot.path == path && slot.descriptor == descriptor
            ? slot.canonical
            : StagedOutput::canonicalRawPath(path);
        slot = {path, canonical, descriptor};
        if (!_sampleOutputs.isActive())
            _sampleOutputs.start();
    }

private:
    struct Slot {
        QByteArray path;
        QByteArray canonical;
        int descriptor = -1;
    };

    struct Changes {
        QSet<QByteArray> names;
        bool relist = false;
    };

    struct StagedSample {
        FileStat stat;
        QJsonObject entry;
    };

    FsBackend::Emitter &_emit;
    StagedOutputs &_outputs;
    int _fd = ::inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    std::optional<QSocketNotifier> _notifier;
    std::optional<QSocketNotifier> _outputNotifier;
    QTimer _flush{this};
    QTimer _sampleOutputs{this};
    QHash<QString, Slot> _slots;
    QHash<QByteArray, Changes> _pending;
    QHash<QByteArray, QJsonArray> _publishedOutputs;
    QHash<QString, StagedSample> _stagedSamples;

    void emitOutputs(const QByteArray &path, const QJsonArray &entries)
    {
        if (_emit) {
            _emit(QJsonObject{{QStringLiteral("event"), QStringLiteral("stagedOutputs")},
                              {QStringLiteral("path"), displayPathText(path)},
                              {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))},
                              {QStringLiteral("entries"), entries}});
        }
    }

    void appendStagedEntry(QJsonArray &rows, QHash<QString, StagedSample> &samples,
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

        EntryFacts facts;
        describeStaged(fd, source, name, path, stat, &facts);
        QByteArray encoded;
        appendEntry(encoded, facts);
        QJsonObject entry = QJsonDocument::fromJson(encoded).object();
        entry.insert(QStringLiteral("pending"), true);
        entry.insert(QStringLiteral("requestId"), output.requestId);
        entry.insert(QStringLiteral("outputPath"),
                     displayPathText(joinRawPath(output.destination, name.toUtf8())));
        rows.append(entry);
        samples.insert(path, {stat, std::move(entry)});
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
            QJsonArray rows;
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
            if (rows != _publishedOutputs.value(slot.path)) {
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
            QJsonObject event{{QStringLiteral("event"), QStringLiteral("changed")},
                              {QStringLiteral("path"), displayPathText(path)},
                              {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))}};
            if (!it->relist)
                appendUpdates(event, path, it->names);
            if (_emit)
                _emit(event);
        }
    }

    static void appendUpdates(QJsonObject &event, const QByteArray &path,
                              const QSet<QByteArray> &names)
    {
        const Directory directory = Directory::open(path, nullptr);
        if (!directory.isOpen())
            return;
        QByteArray entries = "[";
        QJsonArray removed;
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
            if (entries.size() > 1)
                entries += ',';
            appendEntry(entries, facts);
        }
        entries += ']';
        event.insert(QStringLiteral("entries"), QJsonDocument::fromJson(entries).array());
        event.insert(QStringLiteral("removed"), removed);
        struct statvfs space;
        if (::fstatvfs(directory.fd(), &space) == 0)
            event.insert(QStringLiteral("freeBytes"), qint64(space.f_bavail * space.f_frsize));
    }
};

FsBackend::FsBackend(Emitter emitter)
    : _emitter(std::move(emitter))
    , _devices([this](const QJsonObject &event) {
        if (_emitter)
            _emitter(event);
    })
    , _bulkRename([this](const QJsonObject &event) {
        if (_emitter)
            _emitter(event);
    })
    , _stagedOutputs(std::make_unique<StagedOutputs>())
    , _watcher(new DirectoryWatcher(_emitter, *_stagedOutputs))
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
        return _extraction.resolve(request, cancel);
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
            : _extraction.extract(request, cancel, report, observe);
        return withNotice(reply, progress.settle());
    }
    // GIO backs both browsing and mutation for network locations. A URI never
    // reaches the POSIX helpers: every command that can name one is routed to
    // RemoteService here, including a mixed local/remote paste.
    const QString requestPathText = requestFieldText(request, QStringLiteral("path"));
    if (RemoteService::isRemoteUri(requestPathText)) {
        if (command == QLatin1String("mkdir"))
            return RemoteService::mkdir(requestPathText, cancel);
        if (command == QLatin1String("newFile"))
            return RemoteService::newFile(requestPathText, cancel);
        if (command == QLatin1String("rename"))
            return RemoteService::rename(requestPathText,
                request.value(QStringLiteral("name")).toString(), cancel);
        if (command == QLatin1String("setExecutable"))
            return RemoteService::setExecutable(requestPathText,
                request.value(QStringLiteral("executable")).toBool(), cancel);
    }
    if (command == QLatin1String("conflicts") && requestTouchesRemote(request))
        return RemoteService::conflicts(
            request.value(QStringLiteral("sources")).toArray(),
            requestFieldText(request, QStringLiteral("destination")), cancel);
    const bool transfer = command == QLatin1String("copy") || command == QLatin1String("move");
    if ((transfer || command == QLatin1String("trash") || command == QLatin1String("delete"))
        && requestTouchesRemote(request)) {
        const bool cut = command == QLatin1String("move") || request.value(QStringLiteral("cut")).toBool();
        OperationProgress progress(_emitter, request, transfer && cut ? QStringLiteral("move") : command);
        const RemoteService::Report report = [&progress](const auto &...values) {
            progress.publish(values...);
        };
        const auto paths = request.value(transfer ? QStringLiteral("sources") : QStringLiteral("paths")).toArray();
        const Reply reply = transfer
            ? RemoteService::copy(paths, requestFieldText(request, QStringLiteral("destination")), cut,
                                  request.value(QStringLiteral("overwrite")).toBool(),
                                  request.value(QStringLiteral("renames")).toObject(), cancel, report)
            : command == QLatin1String("trash")
                ? RemoteService::trash(paths, cancel, report)
                : RemoteService::remove(paths, cancel, report);
        return withNotice(reply, progress.settle());
    }
    if ((command == QLatin1String("usage") || command == QLatin1String("openTerminal"))
        && requestTouchesRemote(request)) {
        return Reply::fail(QStringLiteral("unavailable"),
                           command == QLatin1String("usage")
                               ? QStringLiteral("Folder size is not available for network locations")
                               : QStringLiteral("A terminal opens local folders only"));
    }
    if (command == QLatin1String("list"))
        return _list(request, cancel, stream);
    if (command == QLatin1String("unwatch")) {
        _watcher->watch({}, request.value(QStringLiteral("watchSlot")).toString());
        return Reply::ok();
    }
    if (command == QLatin1String("stat"))
        return _stat(request, cancel);
    if (command == QLatin1String("capabilities"))
        return _capabilities(request, cancel);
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
        if (RemoteService::isRemoteUri(requestPathText))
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
    if (command == QLatin1String("mount"))
        return _devices.mount(request, cancel);
    if (command == QLatin1String("unlock"))
        return _devices.unlock(request, cancel);
    if (command == QLatin1String("unmount"))
        return _devices.unmount(request, cancel);
    if (command == QLatin1String("usage"))
        return _usage(request, cancel);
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
    if (command == QLatin1String("mkdir"))
        return usesAdminSession(command, request) ? _devices.adminMkdir(request, cancel) : _mkdir(request);
    if (command == QLatin1String("newFile"))
        return usesAdminSession(command, request) ? _devices.adminNewFile(request, cancel) : _newFile(request);
    if (command == QLatin1String("rename"))
        return usesAdminSession(command, request) ? _devices.adminRename(request, cancel) : _rename(request);
    if (command == QLatin1String("setExecutable"))
        return usesAdminSession(command, request) ? _devices.adminSetExecutable(request, cancel) : _setExecutable(request);
    if (command == QLatin1String("conflicts"))
        return _conflicts(request, cancel);
    if (transfer)
        return usesAdminSession(command, request) ? _devices.adminCopy(request, cancel) : _copy(request, cancel);
    if (command == QLatin1String("trash")) {
        const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
        for (const QJsonValue &value : paths) {
            if (DeviceService::isAdminPath(pathText(value)))
                return Reply::fail(QStringLiteral("unavailable"),
                                   QStringLiteral("Root browsing has no Trash"));
        }
        return _trash(request, cancel);
    }
    if (command == QLatin1String("trashList"))
        return _trashList(cancel);
    if (command == QLatin1String("restoreTrash"))
        return _restoreTrash(request, cancel);
    if (command == QLatin1String("emptyTrash"))
        return _emptyTrash(request, cancel);
    if (command == QLatin1String("delete")) {
        if (usesAdminSession(command, request))
            return _devices.adminRemove(request, cancel);
        return _remove(request, cancel);
    }
    if (command == QLatin1String("open"))
        return _open(request, cancel);
    if (command == QLatin1String("openTerminal"))
        return _openTerminal(request);
    if (command == QLatin1String("applications"))
        return ApplicationService::applications();
    if (command == QLatin1String("openWithCandidates"))
        return ApplicationService::candidates(request);
    if (command == QLatin1String("openWith"))
        return _openWith(request);
    return Reply::fail(QStringLiteral("unknown-command"),
                       QStringLiteral("Unknown command: %1").arg(command));
}

Reply FsBackend::_list(const QJsonObject &request, const CancelToken &cancel,
                        const ChunkSink &stream)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    const bool showHidden = request.value(QStringLiteral("showHidden")).toBool();
    const QString username = request.value(QStringLiteral("username")).toString();
    const QString password = request.value(QStringLiteral("password")).toString();
    if (RemoteService::isRemoteUri(requested))
        return RemoteService::list(requested, showHidden, username, password, cancel, stream);
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    // Admin reads run through GIO on the Devices lane and cannot be split here;
    // they still answer with the complete list, and the window replaces its
    // model when the final reply says `streamed` is false.
    const bool streamed = bool(stream) && request.value(QStringLiteral("stream")).toBool();
    if (DeviceService::isAdminPath(displayPathText(path)))
        return _devices.adminList(displayPathText(path), showHidden, cancel);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The folder read was cancelled"));
    int openError = 0;
    Directory directory = Directory::open(path, &openError);
    if (openError == ENOENT)
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This folder does not exist"));
    if (openError == ENOTDIR)
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("This path is not a folder"));
    FileStat folderStat;
    if (!directory.isOpen() || !statFd(directory.fd(), &folderStat, nullptr))
        return Reply::fail(QStringLiteral("unreadable"),
                           QStringLiteral("Could not read the folder %1")
                               .arg(displayPathText(path)));

    // Validate the cursor against the open directory before scanning. A
    // continuation cannot change the path spelling or hidden-file policy
    // (server-side sort/filter fields are folded into the snapshot too).
    const ListOrder order = parseListOrder(request);
    const QString snapshotBase = directorySnapshot(directory.fd(), showHidden);
    const QString snapshot = snapshotBase.isEmpty() ? QString()
        : order.active ? snapshotBase + "|" + order.stamp() : snapshotBase;
    const QJsonValue cursorValue = request.value(QStringLiteral("cursor"));
    QByteArray cursorPath;
    if (!cursorValue.isUndefined() && !cursorValue.isNull()) {
        if (!cursorValue.isString()
            || !decodePathKey(cursorValue.toString().toLatin1(), &cursorPath)
            || parentRawPath(cursorPath) != path || snapshot.isEmpty()
            || request.value(QStringLiteral("snapshot")).toString() != snapshot) {
            return Reply::fail(QStringLiteral("stale-listing"),
                               QStringLiteral("The folder or listing cursor changed"));
        }
    }
    _watcher->watch(path, request.value(QStringLiteral("watchSlot")).toString());

    // A bounded enumeration policy: the window pages through this vector with
    // a cursor instead of receiving only the first 20 000 names with no way to
    // reach the rest. 250 000 entries is roughly 30 MiB of transient name
    // storage, and a directory beyond it reports an explicit truncation.
    constexpr qsizetype scanLimit = 250000;
    bool truncated = false;
    int readError = 0;
    QVector<DirEntry> names = sortedEntries(directory, showHidden, scanLimit, cancel,
                                            &truncated, &readError);
    if (readError)
        return Reply::fail(QStringLiteral("unreadable"),
                           QStringLiteral("Could not read the folder %1")
                               .arg(displayPathText(path)));
    // The default window order is folders first, then name. Emitting folders
    // first keeps the common case append-only: a later batch rarely has to be
    // inserted above rows that already painted (and already loaded an icon).
    // Other sort keys still work because the window merges every batch.
    // A non-streamed refresh may be followed by a streamed continuation.
    // Framing must never change which entries fall on either side of a cursor.
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The folder read was cancelled"));
    std::stable_partition(names.begin(), names.end(),
                          [](const DirEntry &entry) { return entry.type == DT_DIR; });
    // Server-side ordering/filtering: describe everything once, filter,
    // sort, then page over the result. The default path below keeps the
    // historic describe-per-page-emission for the File Manager window.
    QVector<EntryFacts> orderedStorage;
    const QVector<EntryFacts> *orderedPtr = nullptr;
    const bool useOrdered = order.active;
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
            if (cancel.cancelled())
                return Reply::fail(QStringLiteral("cancelled"),
                                   QStringLiteral("The folder read was cancelled"));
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
            return Reply::fail(QStringLiteral("stale-listing"),
                               QStringLiteral("The folder changed while it was being read"));
        }
        start = (found - orderedPtr->begin()) + 1;
    } else if (!cursorPath.isEmpty()) {
        const QByteArray lastName = nameRawPath(cursorPath);
        const auto found = std::find_if(names.begin(), names.end(),
            [&lastName](const DirEntry &entry) { return entry.name == lastName; });
        if (found == names.end()) {
            return Reply::fail(QStringLiteral("stale-listing"),
                               QStringLiteral("The folder changed while it was being read"));
        }
        start = (found - names.begin()) + 1;
    }
    const qsizetype pageLimit = qsizetype(std::clamp<qint64>(
        request.value(QStringLiteral("limit")).toInteger(20000), 1, 50000));
    const qsizetype totalCount = useOrdered ? orderedPtr->size() : names.size();
    const qsizetype end = std::min(start + pageLimit, totalCount);
    const bool hasMore = end < totalCount;

    QByteArray result;
    if (!streamed) {
        result.reserve((end - start) * 420 + 512);
        result += "{\"entries\":[";
    } else {
        result += '{';
    }
    bool first = true;
    int folders = 0;
    int files = 0;
    qint64 bytes = 0;
    // Send a small first frame for early paint, then amortize framing and
    // model updates over larger batches. The budget is encoded bytes, not row
    // count: a folder of long names must not produce a multi-megabyte frame
    // that blocks every later response in the pipe.
    constexpr int streamBatch = 1024;
    constexpr qsizetype frameBudget = 256 * 1024;
    int batchSize = 256;
    constexpr auto chunkPrefix = "\"entries\":[";
    QByteArray chunk;
    if (streamed) {
        chunk.reserve(batchSize * 420);
        chunk += chunkPrefix;
    }
    const auto emitChunk = [&] {
        chunk += ']';
        stream(std::exchange(chunk, {}));
    };
    int inChunk = 0;
    for (qsizetype index = start; index < end; ++index) {
        if (cancel.cancelled())
            break;
        if (useOrdered) {
            const EntryFacts &orderedFacts = (*orderedPtr)[index];
            if (orderedFacts.isDir)
                ++folders;
            else {
                ++files;
                bytes += qint64(orderedFacts.size);
            }
            if (streamed) {
                if (inChunk > 0)
                    chunk += ',';
                appendEntry(chunk, orderedFacts);
                if (++inChunk < batchSize && chunk.size() < frameBudget)
                    continue;
                emitChunk();
                batchSize = streamBatch;
                chunk.reserve(batchSize * 420);
                chunk += chunkPrefix;
                inChunk = 0;
            } else {
                if (!first)
                    result += ',';
                first = false;
                appendEntry(result, orderedFacts);
            }
            continue;
        }
        const DirEntry &entry = names[index];
        EntryFacts facts;
        // Executables are classified from a 256-byte head so the listing can
        // paint binary/script glyphs without a second request. Only files with
        // the executable bit set pay for the open; nothing else is read.
        if (!describeAt(directory.fd(), path, entry.name, &facts, nullptr, true))
            continue; // removed between readdir and stat: omit the race
        if (facts.isDir)
            ++folders;
        else {
            ++files;
            bytes += qint64(facts.size);
        }
        if (streamed) {
            if (inChunk > 0)
                chunk += ',';
            appendEntry(chunk, facts);
            if (++inChunk < batchSize && chunk.size() < frameBudget)
                continue;
            emitChunk();
            batchSize = streamBatch;
            chunk.reserve(batchSize * 420);
            chunk += chunkPrefix;
            inChunk = 0;
        } else {
            if (!first)
                result += ',';
            first = false;
            appendEntry(result, facts);
        }
    }
    if (streamed && inChunk > 0 && !cancel.cancelled())
        emitChunk();
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The folder read was cancelled"));
    if (!streamed)
        result += "],";

    struct statvfs space;
    const bool haveSpace = ::fstatvfs(directory.fd(), &space) == 0;
    const AccessCheck directoryAccess = directoryModifiable(directory.fd());
    const bool writable = directoryAccess.allowed;
    const qint64 freeBytes = haveSpace ? qint64(space.f_bavail * space.f_frsize) : -1;
    const qint64 totalBytes = haveSpace ? qint64(space.f_blocks * space.f_frsize) : -1;

    result += "\"path\":";
    appendJsonString(result, displayPathText(path));
    result += ",\"pathKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(path)));
    result += ",\"name\":";
    appendJsonString(result, path == "/" ? displayPathText(path)
                                         : displayNameText(nameRawPath(path)));
    result += ",\"parent\":";
    appendJsonString(result, displayPathText(parentRawPath(path)));
    result += ",\"parentKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(parentRawPath(path))));
    // The raw identity of the folder itself. Bulk rename resolves the
    // immediate children of this exact directory instead of decoding the
    // display path, which can be lossy for a name that is not UTF-8.
    result += ",\"rootKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(path)));
    result += ",\"owner\":";
    appendJsonString(result, userName(folderStat.uid));
    result += ",\"group\":";
    appendJsonString(result, groupName(folderStat.gid));
    result += ",\"streamed\":";
    result += streamed ? "true" : "false";
    result += ",\"truncated\":";
    result += truncated ? "true" : "false";
    result += ",\"hasMore\":";
    result += hasMore ? "true" : "false";
    result += ",\"snapshot\":";
    appendJsonString(result, snapshot);
    result += ",\"cursor\":";
    appendJsonString(result, hasMore && end > start
        ? QString::fromLatin1(useOrdered ? pathKeyOf((*orderedPtr)[end - 1].pathBytes)
                                         : pathKeyOf(joinRawPath(path, names[end - 1].name)))
        : QString());
    if (useOrdered) {
        result += ",\"sorted\":true,\"filtered\":";
        result += order.patterns.isEmpty() ? "false" : "true";
    }
    result += ",\"showHidden\":";
    result += showHidden ? "true" : "false";
    result += ",\"writable\":";
    result += writable ? "true" : "false";
    result += ",\"writableReason\":";
    appendJsonString(result, writable ? QString() : directoryAccess.reason);
    result += ",\"writableState\":";
    appendJsonString(result, writable ? QStringLiteral("supported") : QStringLiteral("denied"));
    result += ",\"freeBytes\":";
    result += QByteArray::number(freeBytes);
    result += ",\"totalBytes\":";
    result += QByteArray::number(totalBytes);
    result += ",\"stats\":{\"folders\":";
    result += QByteArray::number(folders);
    result += ",\"files\":";
    result += QByteArray::number(files);
    result += ",\"bytes\":";
    result += QByteArray::number(qlonglong(bytes));
    result += "}}";

    return Reply::okJson(std::move(result));
}

Reply FsBackend::_stat(const QJsonObject &request, const CancelToken &cancel)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    const QString username = request.value(QStringLiteral("username")).toString();
    const QString password = request.value(QStringLiteral("password")).toString();
    // The interactive path never pays for a full child count: navigation needs
    // existence and metadata, and a caller that wants the exact number asks
    // for it explicitly with countChildren.
    const bool countChildren = request.value(QStringLiteral("countChildren")).toBool(false);
    if (RemoteService::isRemoteUri(requested))
        return RemoteService::stat(requested, countChildren, username, password, cancel);
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (DeviceService::isAdminPath(displayPathText(path)))
        return _devices.adminStat(displayPathText(path), cancel);

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));

    QByteArray result;
    result.reserve(640);
    result += '{';
    appendEntryBody(result, facts);
    // access(2)-style read bit for the real credentials. The folder menu uses
    // it, together with executable, to disable Open original location before
    // the click instead of letting the navigation fail.
    result += ",\"readable\":";
    result += facts.readable ? "true" : "false";
    result += ",\"parent\":";
    appendJsonString(result, displayPathText(parentRawPath(path)));
    result += ",\"parentKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(parentRawPath(path))));
    result += ",\"inode\":";
    result += QByteArray::number(qulonglong(facts.inode));
    result += ",\"links\":";
    result += QByteArray::number(qulonglong(facts.links));
    result += ",\"canonical\":";
    appendJsonString(result, QFileInfo(displayPathText(path)).canonicalFilePath());
    result += ",\"accessed\":";
    result += QByteArray::number(qlonglong(facts.accessed));

    // Exact, and only when the caller asks: a directory scan on the Browse
    // lane would otherwise delay navigation of a large folder.
    if (facts.isDir && countChildren) {
        Directory children = Directory::open(path, nullptr);
        qint64 count = 0;
        QByteArray name;
        unsigned char type = DT_UNKNOWN;
        while (children.next(&name, &type)) {
            if (cancel.cancelled())
                break;
            ++count;
        }
        result += ",\"childCount\":";
        result += QByteArray::number(qlonglong(count));
    }
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply FsBackend::_capabilities(const QJsonObject &request, const CancelToken &cancel)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    if (RemoteService::isRemoteUri(requested))
        return RemoteService::capabilities(requested, cancel);
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    const QString display = displayPathText(path);
    if (DeviceService::isAdminPath(display))
        return _devices.adminCapabilities(display, cancel);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The capability read was cancelled"));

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
        return Reply::fail(directoryError == ENOENT || parentError == ENOENT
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
    QJsonObject result{
        {QStringLiteral("path"), display},
        {QStringLiteral("isDir"), isDir},
        {QStringLiteral("readable"), isDir ? dirCaps.readable : readable},
        {QStringLiteral("readReason"), isDir ? dirCaps.readReason : QString()},
        {QStringLiteral("traversable"), isDir ? dirCaps.traversable : parentCaps.traversable},
        {QStringLiteral("traverseReason"),
         isDir ? dirCaps.traverseReason : parentCaps.traverseReason},
        {QStringLiteral("create"), isDir && dirCaps.creatable},
        {QStringLiteral("createState"), confirmedState(isDir && dirCaps.creatable)},
        {QStringLiteral("createReason"),
         isDir ? dirCaps.createReason
                : QStringLiteral("This path is not a folder")},
        {QStringLiteral("rename"), removable.allowed},
        {QStringLiteral("renameState"), confirmedState(removable.allowed)},
        {QStringLiteral("renameReason"), removable.reason},
        {QStringLiteral("remove"), removable.allowed},
        {QStringLiteral("removeState"), confirmedState(removable.allowed)},
        {QStringLiteral("removeReason"), removable.reason},
        {QStringLiteral("writable"), isDir ? dirCaps.creatable : entryWritable},
    };
    if (directoryFd >= 0)
        ::close(directoryFd);
    if (parentFd >= 0)
        ::close(parentFd);
    return Reply::ok(result);
}

Reply FsBackend::_usage(const QJsonObject &request, const CancelToken &cancel)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (DeviceService::isAdminPath(displayPathText(path)))
        return _devices.adminUsage(displayPathText(path), cancel);

    FileStat stat;
    if (!statPath(path, false, &stat, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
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

    QByteArray result;
    result.reserve(192);
    result += "{\"path\":";
    appendJsonString(result, displayPathText(path));
    result += ",\"pathKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(path)));
    result += ",\"bytes\":";
    result += QByteArray::number(qlonglong(bytes));
    result += ",\"files\":";
    result += QByteArray::number(qlonglong(files));
    result += ",\"folders\":";
    result += QByteArray::number(qlonglong(folders));
    result += ",\"truncated\":";
    result += truncated ? "true" : "false";
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply FsBackend::_mediaInfo(const QJsonObject &request, const CancelToken &cancel)
{
    const QString requested = requestFieldText(request, QStringLiteral("path"));
    if (RemoteService::isRemoteUri(requested)) {
        QByteArray remote = "{\"path\":";
        appendJsonString(remote, requested);
        remote += ",\"media\":null}";
        return Reply::okJson(std::move(remote));
    }
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The media probe was cancelled"));

    QByteArray result;
    result += "{\"path\":";
    appendJsonString(result, displayPathText(path));
    result += ",\"pathKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(path)));
    result += ",\"media\":";

    // MediaInfoLib accepts a text path only. A name that is not canonical
    // UTF-8 cannot be handed over without addressing a different file, so the
    // probe reports no media instead of opening the wrong entry.
    const bool addressable = isCanonicalNameText(nameRawPath(path))
        && displayPathText(path).toUtf8() == path;
    vb::mediainfo::MediaFacts facts;
    const bool found = addressable
        && !DeviceService::isAdminPath(displayPathText(path))
        && vb::mediainfo::mediaFactsForPath(displayPathText(path), &facts);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The media probe was cancelled"));
    if (!found) {
        result += "null}";
        return Reply::okJson(std::move(result));
    }

    result += "{\"kind\":";
    appendJsonString(result, facts.kind);
    result += ",\"container\":";
    appendJsonString(result, facts.container);
    result += ",\"format\":";
    appendJsonString(result, facts.format);
    result += ",\"video\":";
    appendJsonString(result, facts.video);
    result += ",\"audio\":";
    appendJsonString(result, facts.audio);
    result += ",\"artist\":";
    appendJsonString(result, facts.artist);
    result += ",\"title\":";
    appendJsonString(result, facts.title);
    result += ",\"album\":";
    appendJsonString(result, facts.album);
    result += ",\"year\":";
    appendJsonString(result, facts.year);
    result += ",\"description\":";
    appendJsonString(result, facts.description);
    result += ",\"albumArtist\":";
    appendJsonString(result, facts.albumArtist);
    result += ",\"composer\":";
    appendJsonString(result, facts.composer);
    result += ",\"genre\":";
    appendJsonString(result, facts.genre);
    result += ",\"track\":";
    appendJsonString(result, facts.track);
    result += ",\"disc\":";
    appendJsonString(result, facts.disc);
    result += ",\"encoder\":";
    appendJsonString(result, facts.encoder);
    result += ",\"comment\":";
    appendJsonString(result, facts.comment);
    result += ",\"copyright\":";
    appendJsonString(result, facts.copyright);
    result += ",\"channelLayout\":";
    appendJsonString(result, facts.channelLayout);
    result += ",\"codecProfile\":";
    appendJsonString(result, facts.codecProfile);
    result += ",\"scanType\":";
    appendJsonString(result, facts.scanType);
    result += ",\"hdrFormat\":";
    appendJsonString(result, facts.hdrFormat);
    result += ",\"colorPrimaries\":";
    appendJsonString(result, facts.colorPrimaries);
    result += ",\"colorTransfer\":";
    appendJsonString(result, facts.colorTransfer);
    result += ",\"colorSpace\":";
    appendJsonString(result, facts.colorSpace);
    result += ",\"durationMs\":";
    result += QByteArray::number(qlonglong(facts.durationMs));
    result += ",\"width\":";
    result += QByteArray::number(facts.width);
    result += ",\"height\":";
    result += QByteArray::number(facts.height);
    result += ",\"channels\":";
    result += QByteArray::number(facts.channels);
    result += ",\"sampleRate\":";
    result += QByteArray::number(facts.sampleRate);
    result += ",\"frameRate\":";
    result += QByteArray::number(facts.frameRate, 'f', 3);
    result += ",\"audioBitDepth\":";
    result += QByteArray::number(facts.audioBitDepth);
    result += ",\"videoBitDepth\":";
    result += QByteArray::number(facts.videoBitDepth);
    result += ",\"imageBitDepth\":";
    result += QByteArray::number(facts.imageBitDepth);
    result += ",\"bitRate\":";
    result += QByteArray::number(qlonglong(facts.bitRate));
    result += ",\"streamBitRate\":";
    result += QByteArray::number(qlonglong(facts.streamBitRate));
    result += "}}";
    return Reply::okJson(std::move(result));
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
        QByteArray empty = "{\"root\":";
        appendJsonString(empty, displayPathText(root));
        empty += ",\"rootKey\":";
        appendJsonString(empty, QString::fromLatin1(pathKeyOf(root)));
        empty += ",\"query\":\"\",\"entries\":[],\"truncated\":false,\"visited\":0,\"count\":0}";
        return Reply::okJson(std::move(empty));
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
    searchDirectory(directory, root, QString(), 0, query, showHidden, limit, search, cancel);
    search.publish(true);

    QByteArray result;
    result.reserve(search.rows.size() + 256);
    result += "{\"root\":";
    appendJsonString(result, displayPathText(root));
    result += ",\"rootKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(root)));
    result += ",\"query\":";
    appendJsonString(result, query);
    // A streamed search has already published every row; its terminal reply
    // only carries the totals, and the window keeps the merged batches.
    result += ",\"entries\":[";
    result += search.rows;
    result += "],\"truncated\":";
    result += search.truncated ? "true" : "false";
    result += ",\"visited\":";
    result += QByteArray::number(qlonglong(search.visited));
    result += ",\"count\":";
    result += QByteArray::number(qlonglong(search.count));
    if (search.streaming)
        result += ",\"streamed\":true";
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply FsBackend::_mkdir(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (path == "/")
        return Reply::fail(QStringLiteral("invalid-name"), QStringLiteral("Choose a name"));
    const QByteArray parent = parentRawPath(path);
    FileStat parentStat;
    if (!statPath(parent, true, &parentStat, nullptr) || !parentStat.isDir())
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("The parent folder does not exist"));
    if (exists(path))
        return Reply::fail(QStringLiteral("exists"),
                           QStringLiteral("A file or folder with that name already exists"));
    if (::mkdir(path.constData(), 0777) != 0)
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not create the folder"));

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not read the new folder"));
    QByteArray result;
    result += "{\"entry\":";
    appendEntry(result, facts);
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply FsBackend::_newFile(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (path == "/")
        return Reply::fail(QStringLiteral("invalid-name"), QStringLiteral("Choose a name"));
    const QByteArray parent = parentRawPath(path);
    FileStat parentStat;
    if (!statPath(parent, true, &parentStat, nullptr) || !parentStat.isDir())
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("The parent folder does not exist"));
    if (exists(path))
        return Reply::fail(QStringLiteral("exists"),
                           QStringLiteral("A file or folder with that name already exists"));
    const int fd = ::open(path.constData(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0)
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not create the file"));
    ::close(fd);

    EntryFacts facts;
    if (!describePath(path, &facts, nullptr))
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not read the new file"));
    QByteArray result;
    result += "{\"entry\":";
    appendEntry(result, facts);
    result += '}';
    return Reply::okJson(std::move(result));
}

// The executable bit only. The properties popup turns the x bit on or off for
// a file; the read/write bits keep their value and folders are refused because
// clearing x on one removes traversal access to its whole subtree.
Reply FsBackend::_setExecutable(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    FileStat stat;
    if (!statPath(path, false, &stat, nullptr))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));
    if (!stat.isRegular())
        return Reply::fail(QStringLiteral("unsupported"),
                           QStringLiteral("Only regular files can change executable permissions"));
    const quint32 current = stat.mode & 07777u;
    const quint32 next = request.value(QStringLiteral("executable")).toBool()
        ? (current | 0111u) : (current & ~0111u);
    if (next != current && ::fchmodat(AT_FDCWD, path.constData(), next, AT_SYMLINK_NOFOLLOW) != 0) {
        const int error = errno;
        if (error == EPERM || error == EACCES)
            return Reply::fail(QStringLiteral("permission-denied"),
                               QStringLiteral("You do not have permission to change this file"));
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not change the executable bit"));
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("path"), displayPathText(path)},
        {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(path))},
        {QStringLiteral("mode"), double(next)},
        {QStringLiteral("octal"),
         QString::number(next, 8).rightJustified(4, QLatin1Char('0'))},
        {QStringLiteral("permissions"), permissionsFromMode(next)},
        {QStringLiteral("executable"), (next & 0111u) != 0},
    });
}

Reply FsBackend::_rename(const QJsonObject &request)
{
    QByteArray path;
    Reply failure;
    if (!requestPath(request, "path", "pathKey", &path, &failure))
        return failure;
    if (path == "/")
        return Reply::fail(QStringLiteral("refused"),
                           QStringLiteral("The filesystem root cannot be renamed"));
    if (!exists(path))
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("This path does not exist"));
    QString name;
    if (!cleanName(request.value(QStringLiteral("name")).toString(), &name))
        return Reply::fail(QStringLiteral("invalid-name"),
                           QStringLiteral("Choose a name without a slash"));
    const QByteArray targetPath = joinRawPath(parentRawPath(path), name.toUtf8());

    EntryFacts facts;
    if (targetPath == path) {
        if (describePath(path, &facts, nullptr)) {
            QByteArray result = "{\"entry\":";
            appendEntry(result, facts);
            result += '}';
            return Reply::okJson(std::move(result));
        }
        return Reply::fail(QStringLiteral("not-found"), QStringLiteral("This path does not exist"));
    }
    if (exists(targetPath))
        return Reply::fail(QStringLiteral("exists"),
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
            return Reply::fail(QStringLiteral("failed"),
                               QStringLiteral("Could not rename the entry"));
        QString removeError;
        if (!removeTree(path, &removeError))
            return Reply::fail(QStringLiteral("failed"),
                               QStringLiteral("Copied, but could not remove the original: %1")
                                   .arg(removeError));
    } else if (outcome == RenameResult::Failed) {
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not rename the entry"));
    }

    if (!describePath(targetPath, &facts, nullptr))
        return Reply::fail(QStringLiteral("failed"), QStringLiteral("Could not read the new name"));
    QByteArray result = "{\"entry\":";
    appendEntry(result, facts);
    result += '}';
    return Reply::okJson(std::move(result));
}

// A paste is planned before it runs. This read-only pass lets the window ask
// about an existing target instead of silently creating "(copy)" or
// overwriting it; the actual transfer still goes through _copy.
Reply FsBackend::_conflicts(const QJsonObject &request, const CancelToken &cancel)
{
    const QJsonArray sources = request.value(QStringLiteral("sources")).toArray();
    if (sources.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    QByteArray destination;
    Reply failure;
    if (!requestPath(request, "destination", "destinationKey", &destination, &failure))
        return failure;
    FileStat destinationStat;
    if (!statPath(destination, true, &destinationStat, nullptr) || !destinationStat.isDir())
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("The destination is not a folder"));

    QJsonArray conflicts;
    for (const QJsonValue &value : sources) {
        if (cancel.cancelled())
            break;
        QByteArray source;
        int code = 0;
        if (!requestPathValue(value, &source, &code))
            continue;
        FileStat stat;
        if (!statPath(source, false, &stat, nullptr))
            continue;
        const QByteArray target = joinRawPath(destination, nameRawPath(source));
        if (!exists(target))
            continue;
        conflicts.append(QJsonObject{
            {QStringLiteral("path"), displayPathText(source)},
            {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(source))},
            {QStringLiteral("name"), displayNameText(nameRawPath(source))},
            {QStringLiteral("target"), displayPathText(target)},
            {QStringLiteral("targetKey"), QString::fromLatin1(pathKeyOf(target))},
            {QStringLiteral("isDir"), stat.isDir() && !stat.isSymlink()},
            {QStringLiteral("size"), double(stat.size)},
        });
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("destination"), displayPathText(destination)},
        {QStringLiteral("destinationKey"), QString::fromLatin1(pathKeyOf(destination))},
        {QStringLiteral("conflicts"), conflicts},
        {QStringLiteral("cancelled"), cancel.cancelled()},
    });
}

Reply FsBackend::_copy(const QJsonObject &request, const CancelToken &cancel)
{
    const QJsonArray sources = request.value(QStringLiteral("sources")).toArray();
    if (sources.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    QByteArray destination;
    Reply failure;
    if (!requestPath(request, "destination", "destinationKey", &destination, &failure))
        return failure;
    FileStat destinationStat;
    if (!statPath(destination, true, &destinationStat, nullptr) || !destinationStat.isDir())
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("The destination is not a folder"));
    const bool cut = request.value(QStringLiteral("cut")).toBool()
        || request.value(QStringLiteral("cmd")).toString() == QLatin1String("move");
    const bool overwrite = request.value(QStringLiteral("overwrite")).toBool();
    const QJsonObject renames = request.value(QStringLiteral("renames")).toObject();

    CopyState state(cancel);
    OperationProgress progress(_emitter, request,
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
    QJsonArray targets;
    QJsonArray targetKeys;
    QJsonArray failed;
    QJsonArray skipped;
    const QByteArray destinationRoot = canonicalRaw(destination);
    const auto renamedName = [&](const QByteArray &source) -> QString {
        const QString byKey = renames
            .value(QString::fromLatin1(pathKeyOf(source))).toString().trimmed();
        if (!byKey.isEmpty())
            return byKey;
        return renames.value(displayPathText(source)).toString().trimmed();
    };
    for (const QJsonValue &value : sources) {
        if (cancel.cancelled())
            break;
        QByteArray source;
        int code = 0;
        if (!requestPathValue(value, &source, &code)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), pathText(value)},
                {QStringLiteral("message"), QStringLiteral("The path identity is malformed")},
            });
            continue;
        }
        FileStat stat;
        if (!statPath(source, false, &stat, nullptr)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(source)},
                {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(source))},
                {QStringLiteral("message"), QStringLiteral("No such file or directory")},
            });
            continue;
        }
        if (!stat.isSymlink() && stat.isDir()
            && withinDirectory(destinationRoot, canonicalRaw(source))) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(source)},
                {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(source))},
                {QStringLiteral("message"), QStringLiteral("A folder cannot be copied into itself")},
            });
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
        QByteArray requestedName = item.name;
        const QString renamed = renamedName(source);
        if (!renamed.isEmpty()) {
            // Only the leaf is accepted: a pasted name must never walk out of
            // the destination the user chose.
            QString leaf;
            if (!cleanName(renamed, &leaf)) {
                failed.append(QJsonObject{{"path", displayPathText(source)},
                                          {"message", QStringLiteral("Choose a valid target name")}});
                continue;
            }
            requestedName = leaf.toUtf8();
        }
        QByteArray target = joinRawPath(destination, requestedName);
        // Pasting a file into its own folder is a real conflict now: the
        // window asks for a new name instead of silently skipping the copy.
        // Keep Both suffixes the name; Overwrite must never delete the source
        // because in this case the source and target are the same path.
        if (overwrite) {
            const QByteArray realSource = joinRawPath(canonicalRaw(parentRawPath(source)),
                                                      item.name);
            const QByteArray realTarget = joinRawPath(destinationRoot, requestedName);
            if (realSource == realTarget) {
                skipped.append(displayPathText(source));
                continue;
            }
            if (withinDirectory(realSource, realTarget)) {
                failed.append(QJsonObject{
                    {"path", displayPathText(source)},
                    {"pathKey", QString::fromLatin1(pathKeyOf(source))},
                    {"message", QStringLiteral("Cannot replace a parent of the source")},
                });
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
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(source)},
                {QStringLiteral("message"), QStringLiteral("Could not choose a target name")},
            });
            continue;
        }
        QString error;
        QByteArray stagingPath;
        std::shared_ptr<const StagedOutput> stagedOutput;
        QByteArray output = target;
        if (overwrite && exists(target)) {
            QByteArray pattern = joinRawPath(destination, QByteArrayLiteral(".vb-replace-XXXXXX"));
            pattern.append('\0');
            if (::mkdtemp(pattern.data()) == nullptr) {
                failed.append(QJsonObject{{"path", displayPathText(source)},
                                          {"message", QStringLiteral("Could not stage the replacement")}});
                continue;
            }
            stagingPath = QByteArray(pattern.constData());
            output = joinRawPath(stagingPath, QByteArrayLiteral("entry"));
            const Directory staged = Directory::open(stagingPath, nullptr);
            stagedOutput = _stagedOutputs->observe(
                destination, staged.fd(), displayNameText(nameRawPath(target)),
                QByteArrayLiteral("entry"), request.value(QStringLiteral("id")));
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
                failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(source)},
                                          {QStringLiteral("message"), error}});
                continue;
            }
        }
        if (!renamedSource && !copyTree(source, output, state, &error)) {
            // A staging directory belongs to this attempt; leaving it behind
            // would show up as a stray .vb-replace-* in the destination.
            if (!stagingPath.isEmpty()) {
                QString ignored;
                removeTree(stagingPath, &ignored);
            }
            if (cancel.cancelled())
                break;
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(source)},
                {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(source))},
                {QStringLiteral("message"), error},
            });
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
                    failed.append(QJsonObject{{"path", displayPathText(source)}, {"message", error},
                                               {"recoveryPathKey", QString::fromLatin1(pathKeyOf(output))}});
                    continue;
                }
            }
            QString ignored;
            removeTree(stagingPath, &ignored);
            if (!error.isEmpty())
                failed.append(QJsonObject{{"path", displayPathText(source)}, {"message", error}});
            continue;
        }
        if (!stagingPath.isEmpty()) {
            QString stagingError;
            if (!removeTree(stagingPath, &stagingError)) {
                failed.append(QJsonObject{
                    {"path", displayPathText(target)},
                    {"message", QStringLiteral("Could not remove the replaced entry at %1")
                                    .arg(displayPathText(output))},
                });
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
                failed.append(QJsonObject{
                    {QStringLiteral("path"), displayPathText(source)},
                    {QStringLiteral("message"),
                     QStringLiteral("Copied, but could not remove the original: %1").arg(removeError)},
                });
            }
        }
        targets.append(displayPathText(target));
        targetKeys.append(QString::fromLatin1(pathKeyOf(target)));
    }
    publish({});
    const bool cancelled = cancel.cancelled();

    const qint64 elapsed = progress.elapsed();
    const auto summary = operationSummary(state.filesDone, state.foldersDone, state.done, elapsed);
    return withNotice(Reply::ok(QJsonObject{
        {QStringLiteral("targets"), targets},
        {QStringLiteral("targetKeys"), targetKeys},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("skipped"), skipped},
        {QStringLiteral("moved"), cut},
        {QStringLiteral("cancelled"), cancelled},
        {QStringLiteral("bytes"), double(state.done)},
        {QStringLiteral("summary"), summary},
    }), progress.settle());
}

Reply FsBackend::_trash(const QJsonObject &request, const CancelToken &cancel)
{
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));

    const TrashPaths trash = trashPaths();
    const QByteArray &filesDir = trash.files;
    const QByteArray &infoDir = trash.info;
    if (!makeParentDirs(joinRawPath(filesDir, QByteArrayLiteral("x")))
        || !makeParentDirs(joinRawPath(infoDir, QByteArrayLiteral("x"))))
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not create the trash folders"));

    QJsonArray trashed;
    QJsonArray failed;
    qint64 trashedFiles = 0;
    qint64 trashedFolders = 0;
    qint64 trashedBytes = 0;
    bool countsExact = true;
    const qint64 total = paths.size();
    bool cancelled = false;
    OperationProgress progress(_emitter, request, QStringLiteral("trash"));
    progress.publish({}, 0, total, 0, 0, 0, total);
    for (int index = 0; index < paths.size(); ++index) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        const QJsonValue value = paths.at(index);
        progress.publish(pathText(value), index, total, 0, 0, trashed.size(), total);
        QByteArray path;
        int resolveCode = 0;
        if (!requestPathValue(value, &path, &resolveCode)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), pathText(value)},
                {QStringLiteral("message"), QStringLiteral("The path identity is malformed")},
            });
            continue;
        }
        const QByteArray home = QDir::homePath().toUtf8();
        if (path == "/" || path == home) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(path)},
                {QStringLiteral("message"), QStringLiteral("This location cannot be moved to the trash")},
            });
            continue;
        }
        FileStat stat;
        if (!statPath(path, false, &stat, nullptr)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(path)},
                {QStringLiteral("message"), QStringLiteral("No such file or directory")},
            });
            continue;
        }
        if (!stat.isSymlink() && stat.isDir()
            && withinDirectory(canonicalRaw(filesDir), canonicalRaw(path))) {
            failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(path)},
                                      {QStringLiteral("message"), QStringLiteral("The folder contains the Trash")}});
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
            failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(path)},
                                      {QStringLiteral("message"), QStringLiteral("Could not reserve a trash record")}});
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
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(path)},
                {QStringLiteral("message"), QStringLiteral("Could not write the trash record")},
            });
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
                    failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(path)},
                                              {QStringLiteral("message"), error}});
                outcome = RenameResult::Moved;
            }
        }
        if (outcome != RenameResult::Moved) {
            ::unlink(recordPath.constData());
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(path)},
                                      {QStringLiteral("message"), error}});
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
    return withNotice(Reply::ok(QJsonObject{
        {QStringLiteral("trashed"), trashed},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("cancelled"), cancelled},
        {QStringLiteral("summary"),
         operationSummary(trashedFiles, trashedFolders, trashedBytes, elapsed, countsExact)},
    }), progress.settle());
}

Reply FsBackend::_trashList(const CancelToken &cancel)
{
    const TrashPaths paths = trashPaths();
    QByteArray rows;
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

            QByteArray row;
            row.reserve(640);
            row += '{';
            appendEntryBody(row, facts);
            row += ",\"trashPath\":";
            appendJsonString(row, displayPathText(trashFile));
            row += ",\"originalPath\":";
            appendJsonString(row, displayPathText(record.originalPath));
            row += ",\"originalPathKey\":";
            appendJsonString(row, QString::fromLatin1(pathKeyOf(record.originalPath)));
            row += ",\"deleted\":";
            row += QByteArray::number(qlonglong(record.deleted));
            row += '}';

            if (count++)
                rows += ',';
            rows += row;
        }
    }

    QByteArray result;
    result.reserve(rows.size() + 64);
    result += "{\"entries\":[";
    result += rows;
    result += "],\"count\":";
    result += QByteArray::number(qlonglong(count));
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply FsBackend::_restoreTrash(const QJsonObject &request, const CancelToken &cancel)
{
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one trash entry"));
    const TrashPaths trash = trashPaths();
    QJsonArray restored;
    QJsonArray failed;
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
    OperationProgress progress(_emitter, request, QStringLiteral("restore"));
    progress.publish({}, 0, total, 0, 0, 0, total);
    for (int index = 0; index < paths.size(); ++index) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        const QJsonValue value = paths.at(index);
        progress.publish(pathText(value), index, total, 0, 0, restored.size(), total);
        QByteArray trashFile;
        int resolveCode = 0;
        if (!requestPathValue(value, &trashFile, &resolveCode)
            || parentRawPath(trashFile) != trash.files) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), pathText(value)},
                {QStringLiteral("message"), QStringLiteral("Not a trash entry")},
            });
            continue;
        }
        const QByteArray recordPath = trashInfoFor(trashFile);
        const QByteArray original = readTrashRecord(recordPath).originalPath;
        QByteArray target;
        if (original.isEmpty() || !cleanRawPath(original, &target)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(trashFile)},
                {QStringLiteral("message"), QStringLiteral("The trash record has no usable original path")},
            });
            continue;
        }
        if (!makeParentDirs(target)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(trashFile)},
                {QStringLiteral("message"), QStringLiteral("Could not create the original folder")},
            });
            continue;
        }
        const QByteArray destination = uniqueTarget(parentRawPath(target), nameRawPath(target));
        if (destination.isEmpty()) {
            failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(trashFile)},
                                      {QStringLiteral("message"), QStringLiteral("Could not choose a target name")}});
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
            failed.append(QJsonObject{{QStringLiteral("path"), displayPathText(trashFile)},
                                      {QStringLiteral("message"), error}});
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
    return withNotice(Reply::ok(QJsonObject{
        {QStringLiteral("restored"), restored},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("cancelled"), cancelled},
        {QStringLiteral("summary"),
         operationSummary(restoredFiles, restoredFolders, restoredBytes, elapsed, countsExact)},
    }), progress.settle());
}

Reply FsBackend::_emptyTrash(const QJsonObject &request, const CancelToken &cancel)
{
    const TrashPaths paths = trashPaths();
    const QByteArray folders[] = {paths.files, paths.info};
    int removed = 0;
    qint64 total = 0;
    qint64 plannedFiles = 0;
    qint64 plannedFolders = 0;
    qint64 plannedBytes = 0;
    bool allPlanned = true;
    OperationProgress progress(_emitter, request, QStringLiteral("emptyTrash"));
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
    QJsonArray failed;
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
                failed.append(QJsonObject{{"path", displayPathText(path)},
                                          {"message", error},
                                          {"files", double(left.files)},
                                          {"folders", double(left.folders)}});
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
    return withNotice(Reply::ok(QJsonObject{
        {QStringLiteral("removed"), removed},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("failedFiles"), double(failedFiles)},
        {QStringLiteral("failedFolders"), double(failedFolders)},
        {QStringLiteral("cancelled"), cancelled},
        {QStringLiteral("summary"), counted
             ? operationSummary(plannedFiles, plannedFolders, plannedBytes, elapsed)
             : operationSummary(done, 0, 0, elapsed, false)},
    }), progress.settle());
}

Reply FsBackend::_remove(const QJsonObject &request, const CancelToken &cancel)
{
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));

    QJsonArray deleted;
    QJsonArray failed;
    qint64 total = 0;
    qint64 plannedFiles = 0;
    qint64 plannedFolders = 0;
    qint64 plannedBytes = 0;
    bool allPlanned = true;
    OperationProgress progress(_emitter, request, QStringLiteral("delete"));
    progress.publish(paths.first().toString(), 0, 0, 0, 0, 0, 0, 0, 0, true);
    for (const QJsonValue &value : paths) {
        if (cancel.cancelled())
            break;
        QByteArray counted;
        int resolveCode = 0;
        if (requestPathValue(value, &counted, &resolveCode)
            && counted != "/" && counted != QDir::homePath().toUtf8()) {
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
    for (const QJsonValue &value : paths) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        QByteArray path;
        int resolveCode = 0;
        if (!requestPathValue(value, &path, &resolveCode)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), pathText(value)},
                {QStringLiteral("message"), QStringLiteral("The path identity is malformed")},
            });
            continue;
        }
        if (path == "/" || path == QDir::homePath().toUtf8()) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(path)},
                {QStringLiteral("message"), QStringLiteral("This location is protected")},
            });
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
            failed.append(QJsonObject{
                {QStringLiteral("path"), displayPathText(path)},
                {QStringLiteral("message"), error},
            });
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
    return withNotice(Reply::ok(QJsonObject{
        {QStringLiteral("deleted"), deleted},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("cancelled"), cancelled},
        {QStringLiteral("summary"), counted
             ? operationSummary(plannedFiles, plannedFolders, plannedBytes, elapsed)
             : operationSummary(done, 0, 0, elapsed, false)},
    }), progress.settle());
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
    if (!spawnDetached({QByteArrayLiteral("xdg-open"), path}))
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not launch the default application"));
    QByteArray result = "{\"path\":";
    appendJsonString(result, displayPathText(path));
    result += ",\"pathKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(path)));
    result += '}';
    return Reply::okJson(std::move(result));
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
    QByteArray result = "{\"path\":";
    appendJsonString(result, displayPathText(folder));
    result += ",\"pathKey\":";
    appendJsonString(result, QString::fromLatin1(pathKeyOf(folder)));
    result += '}';
    return Reply::okJson(std::move(result));
}
