#include "archiveservice.h"
#include "diagnostics.h"
#include "operationsummary.h"
#include "fileentry.h"
#include "filestat.h"
#include "filetree.h"
#include "pathkey.h"

#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QMultiHash>
#include <QSet>
#include <QTemporaryDir>
#include <QTemporaryFile>
#include <QThread>
#include <QUuid>

#include <array>
#include <cerrno>
#include <fcntl.h>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

#ifdef HAVE_LIBARCHIVE
#include <archive.h>
#include <archive_entry.h>
#endif
#ifdef HAVE_ARCHIVE_LZMA
#include <lzma.h>
#endif
#ifdef HAVE_ARCHIVE_ZIP
#include <zip.h>
#endif

namespace ArchiveService {
namespace {

// Display-path join for archive replies and member names. Filesystem access
// inside the walk uses raw names; member names are UTF-8 text by definition.
QString joinPath(const QString &folder, const QString &name)
{
    if (folder.endsWith(QLatin1Char('/')))
        return folder + name;
    return folder + QLatin1Char('/') + name;
}

struct Format {
    const char *id;
    const char *label;
    const char *suffix;
    const char *container;
    const char *filter;
    int minLevel = 0;
    int maxLevel = 0;
    int defaultLevel = 0;
    const char *method = nullptr;
};

constexpr Format formats[] = {
    {"zip", "ZIP", ".zip", "zip", nullptr, 0, 9, 6},
    {"7z", "7z", ".7z", "7zip", nullptr, 0, 9, 6},
    {"tar.gz", "TAR.GZ", ".tar.gz", "paxr", "gzip", 0, 9, 6},
    {"tar.xz", "TAR.XZ", ".tar.xz", "paxr", "xz", 0, 9, 6},
    {"tar.zst", "TAR.ZST", ".tar.zst", "paxr", "zstd", 1, 22, 3},
    {"tar.bz2", "TAR.BZ2", ".tar.bz2", "paxr", "bzip2", 1, 9, 6},
    {"tar.lz4", "TAR.LZ4", ".tar.lz4", "paxr", "lz4", 1, 9, 1},
    {"tar", "TAR", ".tar", "paxr", nullptr},
    {"zipx", "ZIPX", ".zipx", "zip", nullptr, 1, 9, 6, "xz"},
    {"rar", "RAR", ".rar", nullptr, nullptr},
};

struct Capability {
    bool available = false;
    bool password = false;
    bool threads = false;
    int maxLevel = 0;
};

#ifdef HAVE_LIBARCHIVE

using Reader = std::unique_ptr<archive, decltype(&archive_read_free)>;
using Writer = std::unique_ptr<archive, decltype(&archive_write_free)>;
using Entry = std::unique_ptr<archive_entry, decltype(&archive_entry_free)>;

constexpr int bufferSize = 128 * 1024;
constexpr qint64 MiB = 1024 * 1024;

int archiveWorkerBudget()
{
    return qBound(1, QThread::idealThreadCount() - 1, 8);
}

qint64 archiveMemoryBudget()
{
    const long pages = ::sysconf(_SC_AVPHYS_PAGES);
    const long size = ::sysconf(_SC_PAGESIZE);
    return pages > 0 && size > 0 ? qMax(128 * MiB, qint64(pages) * size / 4) : 256 * MiB;
}

bool usesXz(const Format &format)
{
    return QByteArrayView(format.filter) == "xz" || QByteArrayView(format.method) == "xz";
}

int usefulWorkers(qint64 bytes, qint64 workPerWorker, int limit)
{
    return int(qMin(qint64(limit), 1 + qMax<qint64>(0, bytes - 1) / workPerWorker));
}

int compressionWorkers(const Format &format, int level, qint64 bytes)
{
    const int limit = archiveWorkerBudget();
    if (limit == 1)
        return 1;
    const qint64 memory = archiveMemoryBudget();
    if (!usesXz(format)) {
        // Zstd grows its window and its per-job workspace at higher presets.
        const qint64 chunk = level >= 17 ? 32 * MiB : level >= 10 ? 8 * MiB : 2 * MiB;
        const qint64 perWorker = level >= 17 ? 256 * MiB : 32 * MiB;
        return usefulWorkers(bytes, chunk, qBound(qint64{1}, memory / perWorker, qint64(limit)));
    }

#ifdef HAVE_ARCHIVE_LZMA
    lzma_options_lzma preset{};
    if (lzma_lzma_preset(&preset, level))
        return 1;
    // The XZ encoder's default LZMA2 blocks use three dictionary lengths.
    const qint64 block = qMax(MiB, qint64(preset.dict_size) * 3);
    lzma_mt options{};
    options.preset = level;
    options.check = LZMA_CHECK_CRC64;
    for (int workers = usefulWorkers(bytes, block, limit); workers > 1; --workers) {
        options.threads = workers;
        if (lzma_stream_encoder_mt_memusage(&options) <= uint64_t(memory))
            return workers;
    }
    return 1;
#else
    const qint64 block = level >= 7 ? 192 * MiB : 24 * MiB;
    const qint64 perWorker = level >= 7 ? 768 * MiB : 160 * MiB;
    return usefulWorkers(bytes, block, qBound(qint64{1}, memory / perWorker, qint64(limit)));
#endif
}

class Descriptor {
public:
    Descriptor() = default;
    explicit Descriptor(int fd) : _fd(fd) {}
    ~Descriptor() { if (_fd >= 0) ::close(_fd); }
    Descriptor(Descriptor &&other) noexcept : _fd(std::exchange(other._fd, -1)) {}
    Descriptor &operator=(Descriptor &&other) noexcept
    {
        std::swap(_fd, other._fd);
        return *this;
    }
    int get() const { return _fd; }
    explicit operator bool() const { return _fd >= 0; }

private:
    int _fd = -1;
};

bool configureWriter(archive *writer, const Format &format, int level, const QByteArray &password,
                     int threads = 0)
{
    if (!writer || archive_write_set_format_by_name(writer, format.container) != ARCHIVE_OK)
        return false;
    if (format.filter && archive_write_add_filter_by_name(writer, format.filter) != ARCHIVE_OK)
        return false;
    if (format.method && archive_write_set_format_option(writer, nullptr, "compression", format.method) != ARCHIVE_OK)
        return false;
    if (level >= 0 && format.maxLevel > 0) {
        const auto option = QByteArray::number(level);
        const int result = format.filter
            ? archive_write_set_filter_option(writer, nullptr, "compression-level", option.constData())
            : archive_write_set_format_option(writer, nullptr, "compression-level", option.constData());
        if (result != ARCHIVE_OK)
            return false;
    }
    if (threads > 0) {
        const auto value = QByteArray::number(threads);
        const int result = format.filter
            ? archive_write_set_filter_option(writer, nullptr, "threads", value.constData())
            : archive_write_set_format_option(writer, nullptr, "threads", value.constData());
        if (result != ARCHIVE_OK)
            return false;
    }
    return password.isEmpty()
        || (archive_write_set_passphrase(writer, password.constData()) == ARCHIVE_OK
            && archive_write_set_format_option(writer, "zip", "encryption", "aes256") == ARCHIVE_OK);
}

bool writerWorks(const Format &format, const QByteArray &password = {}, int threads = 0)
{
    Writer writer(archive_write_new(), archive_write_free);
    QByteArray bytes(64 * 1024, Qt::Uninitialized);
    size_t written = 0;
    Entry entry(archive_entry_new(), archive_entry_free);
    if (!entry || !configureWriter(writer.get(), format, -1, password, threads)
        || archive_write_open_memory(writer.get(), bytes.data(), bytes.size(), &written) != ARCHIVE_OK)
        return false;
    archive_entry_set_pathname(entry.get(), "probe");
    archive_entry_set_mode(entry.get(), AE_IFREG | 0600);
    archive_entry_set_size(entry.get(), 1);
    return archive_write_header(writer.get(), entry.get()) == ARCHIVE_OK
        && archive_write_data(writer.get(), "x", 1) == 1
        && archive_write_close(writer.get()) == ARCHIVE_OK && written > 0;
}

// A filter can register an external-command fallback while returning ARCHIVE_WARN.
// Only install filters that libarchive can run in-process.
using Filter = int (*)(archive *);
const auto &nativeFilters()
{
    static const auto filters = [] {
        QList<Filter> supported;
        for (const Filter filter : {
                 archive_read_support_filter_bzip2, archive_read_support_filter_compress,
                 archive_read_support_filter_gzip, archive_read_support_filter_lzip,
                 archive_read_support_filter_lzma, archive_read_support_filter_lzop,
                 archive_read_support_filter_lz4, archive_read_support_filter_rpm,
                 archive_read_support_filter_uu, archive_read_support_filter_xz,
                 archive_read_support_filter_zstd}) {
            Reader probe(archive_read_new(), archive_read_free);
            if (probe && filter(probe.get()) == ARCHIVE_OK)
                supported.append(filter);
        }
        return supported;
    }();
    return filters;
}

bool readerWorks()
{
    Reader reader(archive_read_new(), archive_read_free);
    return reader && archive_read_support_format_zip(reader.get()) == ARCHIVE_OK
        && archive_read_support_format_tar(reader.get()) == ARCHIVE_OK;
}

#endif

const auto &capabilityTable()
{
    static const auto table = [] {
        std::array<Capability, std::size(formats)> result{};
#ifdef HAVE_LIBARCHIVE
        for (size_t i = 0; i < result.size(); ++i) {
            const Format &format = formats[i];
            if (!format.container || !writerWorks(format))
                continue;
            auto &capability = result[i];
            capability.available = true;
            capability.password = QByteArrayView(format.container) == "zip" && writerWorks(format, "probe");
            if (usesXz(format) || QByteArrayView(format.filter) == "zstd")
                capability.threads = writerWorks(format, {}, 2);
            // Discover the contiguous range exposed by this build.
            if (format.maxLevel > 0) {
                Writer writer(archive_write_new(), archive_write_free);
                if (!configureWriter(writer.get(), format, -1, {}))
                    continue;
                for (int level = format.minLevel; level <= format.maxLevel; ++level) {
                    const QByteArray value = QByteArray::number(level);
                    const int status = format.filter
                        ? archive_write_set_filter_option(writer.get(), nullptr,
                                                         "compression-level", value.constData())
                        : archive_write_set_format_option(writer.get(), nullptr,
                                                         "compression-level", value.constData());
                    if (status != ARCHIVE_OK)
                        break;
                    capability.maxLevel = level;
                }
            }
        }
#endif
        return result;
    }();
    return table;
}

#ifdef HAVE_LIBARCHIVE

Reply stopped()
{
    return Reply::fail(QStringLiteral("cancelled"), QStringLiteral("The archive operation was cancelled."));
}

Reply failure(const char *code, const QString &message)
{
    return Reply::fail(QString::fromLatin1(code), message);
}

Reply ioError(int code, const QString &name, bool writing)
{
    const QString item = name.isEmpty() ? QStringLiteral("the selected folder")
                                        : QStringLiteral("“%1”").arg(name);
    switch (code) {
    case ENOENT:
        return failure("not-found", QStringLiteral("%1 no longer exists or is not accessible.").arg(item));
    case ENOTDIR:
        return failure("not-directory", QStringLiteral("%1 is not a folder or one of its parent folders is unavailable.").arg(item));
    case EACCES:
    case EPERM:
        return failure("permission", writing
            ? QStringLiteral("You don’t have permission to write to %1.").arg(item)
            : QStringLiteral("You don’t have permission to read %1.").arg(item));
    case ENOSPC:
    case EDQUOT:
        return failure("no-space", QStringLiteral("There isn’t enough space in the destination folder."));
    case EROFS:
        return failure("read-only", QStringLiteral("The destination is on a read-only filesystem."));
    case EEXIST:
        return failure("archive-conflict", QStringLiteral("An item named %1 already exists. Choose a different name or folder.").arg(item));
    case ENAMETOOLONG:
        return failure("name-too-long", QStringLiteral("The name or path of %1 is too long.").arg(item));
    case ELOOP:
        return failure("archive-link", QStringLiteral("Could not follow the symbolic link %1.").arg(item));
    case EFBIG:
        return failure("file-too-large", QStringLiteral("The destination filesystem cannot store a file this large."));
    case ENOMEM:
        return failure("out-of-memory", QStringLiteral("There isn’t enough memory to process the archive."));
    default:
        return failure("archive-io", writing ? QStringLiteral("Could not write %1.").arg(item)
                                             : QStringLiteral("Could not read %1.").arg(item));
    }
}

Reply codecError(archive *handle, const QString &name, bool writing, bool suppliedPassword,
                 const CancelToken &cancel)
{
    if (cancel.cancelled())
        return stopped();
    const int code = archive_errno(handle);
    if (code > 0 && code != EINVAL && code != EIO)
        return ioError(code, name, writing);

    const QByteArray detail = QByteArray(archive_error_string(handle)).toLower();
    const bool unsupported = detail.contains("unsupported") || detail.contains("not supported");
    const bool encryption = detail.contains("encrypt") || detail.contains("crypto");
    if (unsupported && encryption)
        return failure("archive-encryption", QStringLiteral("This archive uses an encryption method libarchive cannot read."));
    if (!writing && (detail.contains("passphrase") || detail.contains("password")
                     || detail.contains("authentication") || detail.contains("hmac")))
        return suppliedPassword
            ? failure("wrong-password", QStringLiteral("The password is incorrect or the encrypted data is damaged."))
            : failure("password-required", QStringLiteral("This archive requires a password."));
    if (unsupported)
        return failure("archive-codec", QStringLiteral("This archive uses an unsupported format or compression method."));
    if (!writing && detail.contains("unrecognized archive"))
        return failure("archive-format", QStringLiteral("The file is not a supported archive or its header is damaged."));
    return writing
        ? failure("archive-write", QStringLiteral("Could not finish writing the archive."))
        : failure("archive-data", QStringLiteral("The archive is damaged or incomplete."));
}

QString localPath(const QJsonValue &value)
{
    const QString path = value.toString();
    if (!path.startsWith(QLatin1Char('/')) || path.contains(QChar::Null))
        return {};
    return QDir::cleanPath(path);
}

bool validName(const QString &name)
{
    return !name.isEmpty() && name != QLatin1String(".") && name != QLatin1String("..")
        && !name.contains(QLatin1Char('/')) && !name.contains(QChar::Null);
}

QString fdPath(int fd)
{
    return QStringLiteral("/proc/self/fd/%1").arg(fd);
}

Descriptor destinationFd(const QString &path, int *error)
{
    Descriptor fd(::open(QFile::encodeName(path).constData(), O_PATH | O_DIRECTORY | O_CLOEXEC));
    if (!fd || ::faccessat(fd.get(), ".", W_OK | X_OK, AT_EACCESS) < 0) {
        *error = errno;
        return {};
    }
    return fd;
}

bool absoluteMember(const QString &path)
{
    return path.startsWith(QLatin1Char('/')) || path.startsWith(QLatin1Char('\\'))
        || (path.size() >= 2 && path[0].isLetter() && path[1] == QLatin1Char(':'));
}

QStringList memberParts(const char *encoded, bool *valid)
{
    const QString path = QString::fromUtf8(encoded);
    // Keep staging paths addressable for cleanup by pathname as well as by fd.
    *valid = encoded && QByteArrayView(encoded).size() < 4000
        && path.toUtf8() == encoded && !absoluteMember(path);
    QStringList parts;
    if (!*valid)
        return parts;
    for (const QString &part : path.split(QLatin1Char('/'), Qt::SkipEmptyParts)) {
        if (part == QLatin1String("..")) {
            *valid = false;
            return {};
        }
        if (part != QLatin1String("."))
            parts.append(part);
    }
    if (parts.size() > 256)
        *valid = false;
    return parts;
}

// Normalize a relative link within the archive root. The stored target has
// all upward steps first so earlier symlinks cannot change their meaning.
QString safeLink(QStringList parent, const QString &target)
{
    if (target.isEmpty() || absoluteMember(target))
        return {};
    QStringList resolved = parent;
    for (const QString &part : target.split(QLatin1Char('/'), Qt::SkipEmptyParts)) {
        if (part == QLatin1String(".")) {
            continue;
        } else if (part == QLatin1String("..")) {
            if (resolved.isEmpty())
                return {};
            resolved.removeLast();
        } else {
            resolved.append(part);
        }
    }
    qsizetype common = 0;
    while (common < parent.size() && common < resolved.size() && parent[common] == resolved[common])
        ++common;
    QStringList normalized;
    for (qsizetype i = common; i < parent.size(); ++i)
        normalized.append(QStringLiteral(".."));
    normalized.append(resolved.sliced(common));
    return normalized.isEmpty() ? QStringLiteral(".") : normalized.join(QLatin1Char('/'));
}

Reply unsafeMember()
{
    return failure("unsafe-archive", QStringLiteral("The archive contains a path or link outside its extraction folder."));
}

Reply unsupportedEntry(const QString &name)
{
    return failure("archive-special-file",
                   QStringLiteral("“%1” is a device, socket, pipe or other unsupported file type.").arg(name));
}

Reply memberError(int code, const QString &name)
{
    if (code == EEXIST)
        return failure("archive-duplicate", QStringLiteral("The archive contains conflicting entries named “%1”.").arg(name));
    return ioError(code, name, true);
}

struct Output {
    int fd;
    const CancelToken &cancel;
};

la_ssize_t writeOutput(archive *writer, void *client, const void *data, size_t size)
{
    const auto &output = *static_cast<const Output *>(client);
    for (size_t written = 0; written < size;) {
        if (output.cancel.cancelled()) {
            archive_set_error(writer, ECANCELED, "Cancelled");
            return -1;
        }
        const ssize_t count = ::write(output.fd, static_cast<const char *>(data) + written, size - written);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0) {
            archive_set_error(writer, count < 0 ? errno : EIO, "Write failed");
            return -1;
        }
        written += count;
    }
    return size;
}

class Operation {
public:
    Operation(const CancelToken &token, const Progress &sink) : cancel(token), report(sink)
    {
        clock.start();
    }

    void publish(const QString &path, qint64 done, qint64 total,
                 Phase phase = Phase::Running) const
    {
        if (report)
            report(phase, path, done, total, completed, totals);
    }

    QJsonObject summary() const
    {
        return operationSummary(completed.files, completed.folders, completed.bytes, clock.elapsed());
    }

    Reply success(const QJsonArray &targets) const
    {
        return Reply::ok({{QStringLiteral("targets"), targets}, {QStringLiteral("summary"), summary()}});
    }

    const CancelToken &cancel;
    Counts completed;
    Counts totals;
    struct stat stagedFile{};
    QByteArray copyBuffer;
    qint64 largestSource = 0;

private:
    Progress report;
    QElapsedTimer clock;
};

void reportCompression(const QString &path, const Operation &op, bool complete = false)
{
    // A folder header can precede the first payload sent to the codec.
    if (!complete && op.totals.bytes > 0 && op.completed.bytes == 0)
        return;
    const qint64 total = op.totals.bytes + op.totals.files + op.totals.folders;
    const qint64 done = op.completed.bytes + op.completed.files + op.completed.folders;
    op.publish(path, complete ? total : qMin(done, total - 1), total);
}

Reply visitSource(int parent, const QByteArray &rawName, const QString &member,
                  archive *writer, Operation &op, int depth)
{
    if (op.cancel.cancelled())
        return stopped();
    if (depth > 256)
        return failure("name-too-long", QStringLiteral("The selection contains too many levels of nested folders."));
    // One walk serves both phases: with no writer it only totals the
    // selection, with a writer it streams each entry into the archive.
    // Symlinks are stored, never followed, so a quoted target must stay
    // inside the archive (safeLink below).
    const QByteArray &leaf = rawName;
    const QString name = displayNameText(rawName);
    const QByteArray archiveName = member.toUtf8();
    struct stat status;
    if (::fstatat(parent, leaf.constData(), &status, AT_SYMLINK_NOFOLLOW) < 0)
        return ioError(errno, name, false);
    const bool folder = S_ISDIR(status.st_mode);
    const bool regular = S_ISREG(status.st_mode);
    if (!folder && !regular && !S_ISLNK(status.st_mode))
        return unsupportedEntry(name);

    if (writer) {
        Entry entry(archive_entry_new(), archive_entry_free);
        if (!entry)
            return failure("out-of-memory", QStringLiteral("There isn’t enough memory to create the archive."));
        Descriptor file;
        if (regular) {
            file = Descriptor(::openat(parent, leaf.constData(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK));
            if (!file || ::fstat(file.get(), &status) < 0)
                return ioError(errno, name, false);
            if (!S_ISREG(status.st_mode))
                return unsupportedEntry(name);
            if (status.st_dev == op.stagedFile.st_dev && status.st_ino == op.stagedFile.st_ino)
                return failure("archive-source", QStringLiteral("Choose a destination outside the folders being compressed."));
        }
        archive_entry_set_pathname_utf8(entry.get(), archiveName.constData());
        archive_entry_set_mode(entry.get(), status.st_mode & (S_IFMT | 0777));
        archive_entry_set_size(entry.get(), regular ? status.st_size : 0);
        archive_entry_set_mtime(entry.get(), status.st_mtim.tv_sec, status.st_mtim.tv_nsec);
        if (S_ISLNK(status.st_mode)) {
            int error = 0;
            const QString target = readLinkAt(parent, leaf.constData(), &error);
            if (target.isEmpty())
                return ioError(error, name, false);
            auto parts = member.split(QLatin1Char('/'));
            parts.removeLast();
            const QString safe = safeLink(parts, target);
            if (safe.isEmpty())
                return failure("archive-link", QStringLiteral("“%1” links outside the archive. Select its target to archive that file.").arg(name));
            archive_entry_set_symlink_utf8(entry.get(), safe.toUtf8().constData());
        }
        if (archive_write_header(writer, entry.get()) != ARCHIVE_OK)
            return codecError(writer, name, true, false, op.cancel);
        if (file && status.st_size > 0) {
            if (op.copyBuffer.isEmpty())
                op.copyBuffer.resize(bufferSize);
            auto &buffer = op.copyBuffer;
            for (qint64 left = status.st_size; left > 0;) {
                if (op.cancel.cancelled())
                    return stopped();
                const ssize_t count = ::read(file.get(), buffer.data(), qMin<qint64>(left, buffer.size()));
                if (count < 0 && errno == EINTR)
                    continue;
                if (count < 0)
                    return ioError(errno, name, false);
                if (count == 0)
                    return failure("source-changed", QStringLiteral("“%1” changed while it was being compressed. Try again.").arg(name));
                if (archive_write_data(writer, buffer.constData(), count) != count)
                    return codecError(writer, name, true, false, op.cancel);
                left -= count;
                op.completed.bytes += count;
                reportCompression(member, op);
            }
            // Re-stat after copying: a source resized or retimed
            // mid-write must fail rather than ship truncated bytes.
            struct stat after;
            if (::fstat(file.get(), &after) < 0)
                return ioError(errno, name, false);
            if (after.st_size != status.st_size || after.st_mtim.tv_sec != status.st_mtim.tv_sec
                || after.st_mtim.tv_nsec != status.st_mtim.tv_nsec)
                return failure("source-changed", QStringLiteral("“%1” changed while it was being compressed. Try again.").arg(name));
        }
        if (archive_write_finish_entry(writer) != ARCHIVE_OK)
            return codecError(writer, name, true, false, op.cancel);
    }

    Counts &counts = writer ? op.completed : op.totals;
    if (folder)
        ++counts.folders;
    else
        ++counts.files;
    if (!writer && regular) {
        counts.bytes += status.st_size;
        op.largestSource = qMax(op.largestSource, qint64(status.st_size));
    }
    if (writer)
        reportCompression(member, op);
    if (!folder)
        return {};

    int error = 0;
    auto directory = Directory::openAt(parent, rawName, &error, false);
    if (!directory.isOpen())
        return ioError(error, name, false);
    QByteArray child;
    while (directory.next(&child, nullptr)) {
        const Reply result = visitSource(directory.fd(), child,
                                         member + QLatin1Char('/') + displayNameText(child),
                                         writer, op, depth + 1);
        if (!result.isEmpty())
            return result;
    }
    return directory.error() ? ioError(directory.error(), name, false) : Reply{};
}

QString rawOutputName(const QString &archiveName)
{
    for (const QLatin1String suffix : {
             QLatin1String(".gz"), QLatin1String(".bz2"), QLatin1String(".xz"),
             QLatin1String(".lz"), QLatin1String(".lz4"), QLatin1String(".lzma"),
             QLatin1String(".lzo"), QLatin1String(".zst"), QLatin1String(".z"),
             QLatin1String(".uu")}) {
        if (archiveName.endsWith(suffix, Qt::CaseInsensitive)) {
            const QString name = archiveName.chopped(suffix.size());
            return validName(name) ? name : QStringLiteral("decompressed");
        }
    }
    return {};
}

struct Input {
    Input(int descriptor, const CancelToken &token) : fd(descriptor), cancel(token) {}

    int fd;
    const CancelToken &cancel;
    qint64 bytesRead = 0;
    QByteArray buffer = QByteArray(bufferSize, Qt::Uninitialized);
#ifdef HAVE_ARCHIVE_LZMA
    lzma_stream stream = LZMA_STREAM_INIT;
    QByteArray compressed;
    bool xzFinished = false;
    bool eof = false;
    ~Input() { lzma_end(&stream); }
#endif
};

ssize_t readBytes(archive *reader, Input &input, QByteArray &buffer)
{
    if (input.cancel.cancelled()) {
        archive_set_error(reader, ECANCELED, "Cancelled");
        return -1;
    }
    ssize_t count;
    do {
        count = ::read(input.fd, buffer.data(), buffer.size());
    } while (count < 0 && errno == EINTR);
    if (count < 0)
        archive_set_error(reader, errno, "Read failed");
    else
        input.bytesRead += count;
    return count;
}

#ifdef HAVE_ARCHIVE_LZMA
bool startXz(lzma_stream &stream, int threads, qint64 memory)
{
    lzma_mt options{};
    options.flags = LZMA_CONCATENATED;
    options.threads = threads;
    options.timeout = 100;
    options.memlimit_threading = memory;
    options.memlimit_stop = qMax(memory, 256 * MiB);
    return lzma_stream_decoder_mt(&stream, &options) == LZMA_OK;
}

bool xzAvailable()
{
    static const bool available = [] {
        lzma_stream stream = LZMA_STREAM_INIT;
        const bool ok = startXz(stream, 2, 128 * MiB);
        lzma_end(&stream);
        return ok;
    }();
    return available;
}

ssize_t readXz(archive *reader, Input &input)
{
    if (input.xzFinished)
        return 0;
    auto &stream = input.stream;
    stream.next_out = reinterpret_cast<uint8_t *>(input.buffer.data());
    stream.avail_out = input.buffer.size();
    while (stream.avail_out == size_t(input.buffer.size())) {
        if (input.cancel.cancelled()) {
            archive_set_error(reader, ECANCELED, "Cancelled");
            return -1;
        }
        if (stream.avail_in == 0 && !input.eof) {
            const ssize_t count = readBytes(reader, input, input.compressed);
            if (count < 0)
                return -1;
            stream.next_in = reinterpret_cast<const uint8_t *>(input.compressed.constData());
            stream.avail_in = count;
            input.eof = count == 0;
        }
        const lzma_ret result = lzma_code(&stream, input.eof ? LZMA_FINISH : LZMA_RUN);
        if (result == LZMA_STREAM_END) {
            input.xzFinished = true;
            break;
        }
        if (result != LZMA_OK) {
            archive_set_error(reader, result == LZMA_MEM_ERROR || result == LZMA_MEMLIMIT_ERROR
                ? ENOMEM : EINVAL, "Invalid or incomplete XZ data");
            return -1;
        }
    }
    return input.buffer.size() - qint64(stream.avail_out);
}
#endif

la_ssize_t readInput(archive *reader, void *client, const void **buffer)
{
    auto &input = *static_cast<Input *>(client);
    *buffer = input.buffer.constData();
#ifdef HAVE_ARCHIVE_LZMA
    if (!input.compressed.isEmpty())
        return readXz(reader, input);
#endif
    return readBytes(reader, input, input.buffer);
}

la_int64_t seekInput(archive *reader, void *client, la_int64_t offset, int whence)
{
    auto &input = *static_cast<Input *>(client);
    const off_t position = ::lseek(input.fd, offset, whence);
    if (position < 0) {
        archive_set_error(reader, errno, "Seek failed");
        return ARCHIVE_FATAL;
    }
    return position;
}

// Directory components are opened without following links, including archive
// links created by earlier entries. Only the private staging tree is mutated.
Descriptor memberParent(int root, const QStringList &parts, qint64 *createdFolders)
{
    Descriptor current(::openat(root, ".", O_PATH | O_DIRECTORY | O_CLOEXEC));
    for (qsizetype i = 0; current && i + 1 < parts.size(); ++i) {
        const QByteArray component = parts[i].toUtf8();
        if (createdFolders) {
            if (::mkdirat(current.get(), component.constData(), 0755) == 0)
                ++*createdFolders;
            else if (errno != EEXIST)
                return {};
        }
        Descriptor next(::openat(current.get(), component.constData(),
                                 O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        if (!next)
            return {};
        current = std::move(next);
    }
    return current;
}

Reply makeMemberFolder(int parent, const QString &name, const QByteArray &leaf, qint64 &createdFolders)
{
    if (::mkdirat(parent, leaf.constData(), 0755) == 0) {
        ++createdFolders;
        return {};
    }
    const int error = errno;
    struct stat status;
    if (error == EEXIST && ::fstatat(parent, leaf.constData(), &status, AT_SYMLINK_NOFOLLOW) == 0
        && S_ISDIR(status.st_mode))
        return {};
    return memberError(error, name);
}

struct FolderMetadata {
    QStringList path;
    mode_t mode;
    timespec modified;
};

Reply finishFolders(int stageFd, const QList<FolderMetadata> &folders, const CancelToken &cancel)
{
    for (const FolderMetadata &folder : folders) {
        if (cancel.cancelled())
            return stopped();
        const auto parent = memberParent(stageFd, folder.path, nullptr);
        const QString &name = folder.path.last();
        if (!parent)
            return ioError(errno, name, true);
        const Descriptor directory(::openat(parent.get(), name.toUtf8().constData(),
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        struct stat status;
        if (!directory || ::fstat(directory.get(), &status) < 0)
            return ioError(errno, name, true);
        // Keep the staging owner able to clean up on failure and respect
        // permission bits removed by the process umask.
        if (::fchmod(directory.get(), (status.st_mode & folder.mode & 0777) | 0700) < 0)
            return ioError(errno, name, true);
        const timespec times[] = {{0, UTIME_OMIT}, folder.modified};
        if (::futimens(directory.get(), times) < 0)
            return ioError(errno, name, true);
    }
    return {};
}

struct DeferredLink {
    QStringList path;
    QStringList target;
};

Reply writeMember(archive *reader, archive_entry *entry, int stageFd, const QStringList &parts,
                  QList<DeferredLink> &links, QList<FolderMetadata> &folders,
                  QSet<QString> &regularFiles, const Input &input,
                  qint64 archiveSize, bool suppliedPassword, Operation &op)
{
    const QByteArray leaf = parts.last().toUtf8();
    const QString &name = parts.last();
    const int type = archive_entry_filetype(entry);
    const char *hardlink = archive_entry_hardlink_utf8(entry);
    // libarchive can return null from its UTF-8 conversion while the original
    // value still exists. Do not treat a damaged link as a regular file.
    if (!hardlink && archive_entry_hardlink(entry))
        return unsafeMember();
    if (hardlink) {
        bool valid;
        const QStringList target = memberParts(hardlink, &valid);
        if (!valid || target.isEmpty())
            return unsafeMember();
        links.append({parts, target});
        return {};
    }

    const Descriptor parent = memberParent(stageFd, parts, &op.completed.folders);
    if (!parent)
        return errno == ENOTDIR || errno == ELOOP ? unsafeMember() : ioError(errno, name, true);
    if (type == AE_IFDIR) {
        const Reply result = makeMemberFolder(parent.get(), name, leaf, op.completed.folders);
        if (!result.isEmpty())
            return result;
        folders.append({parts, archive_entry_perm(entry),
            {archive_entry_mtime(entry),
             archive_entry_mtime_is_set(entry) ? archive_entry_mtime_nsec(entry) : UTIME_OMIT}});
    } else if (type == AE_IFLNK) {
        const auto parents = parts.first(parts.size() - 1);
        const QString target = safeLink(parents, QString::fromUtf8(archive_entry_symlink_utf8(entry)));
        if (target.isEmpty())
            return unsafeMember();
        if (::symlinkat(target.toUtf8().constData(), parent.get(), leaf.constData()) < 0)
            return memberError(errno, name);
        ++op.completed.files;
    } else if (type == AE_IFREG) {
        const Descriptor output(::openat(parent.get(), leaf.constData(),
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
            (archive_entry_perm(entry) & 0777) | 0600));
        if (!output)
            return memberError(errno, name);
        for (;;) {
            if (op.cancel.cancelled())
                return stopped();
            const void *data;
            size_t size;
            la_int64_t offset;
            const int status = archive_read_data_block(reader, &data, &size, &offset);
            if (status == ARCHIVE_EOF)
                break;
            if (status != ARCHIVE_OK)
                return codecError(reader, name, false, suppliedPassword, op.cancel);
            size_t written = 0;
            while (written < size) {
                const ssize_t count = ::pwrite(output.get(), static_cast<const char *>(data) + written,
                                               size - written, offset + written);
                if (count < 0 && errno == EINTR)
                    continue;
                if (count <= 0)
                    return ioError(count < 0 ? errno : EIO, name, true);
                written += count;
            }
            op.completed.bytes += size;
            op.publish(name, qMin(input.bytesRead, qMax<qint64>(0, archiveSize - archiveSize / 100 - 1)),
                       archiveSize);
        }
        if (archive_entry_size_is_set(entry) && ::ftruncate(output.get(), archive_entry_size(entry)) < 0)
            return ioError(errno, name, true);
        if (archive_entry_mtime_is_set(entry)) {
            const timespec times[] = {{0, UTIME_OMIT},
                {archive_entry_mtime(entry), archive_entry_mtime_nsec(entry)}};
            if (::futimens(output.get(), times) < 0)
                return ioError(errno, name, true);
        }
        regularFiles.insert(parts.join(QLatin1Char('/')));
        ++op.completed.files;
    } else {
        return unsupportedEntry(name);
    }
    return {};
}

Reply finishLinks(int stageFd, const QList<DeferredLink> &links, QSet<QString> &regularFiles,
                  Operation &op)
{
    QMultiHash<QString, qsizetype> waiting;
    QList<QString> ready;
    for (qsizetype i = 0; i < links.size(); ++i) {
        const QString key = links[i].target.join(QLatin1Char('/'));
        if (regularFiles.contains(key) && !waiting.contains(key))
            ready.append(key);
        waiting.insert(key, i);
    }
    while (!ready.isEmpty()) {
        const auto matches = waiting.values(ready.takeLast());
        if (matches.isEmpty())
            continue;
        waiting.remove(links[matches[0]].target.join(QLatin1Char('/')));
        for (const qsizetype index : matches) {
            if (op.cancel.cancelled())
                return stopped();
            const auto &link = links[index];
            const Descriptor parent = memberParent(stageFd, link.path, &op.completed.folders);
            if (!parent)
                return errno == ENOTDIR || errno == ELOOP ? unsafeMember()
                    : ioError(errno, link.path.last(), true);
            const Descriptor target = memberParent(stageFd, link.target, nullptr);
            if (!target || ::linkat(target.get(), link.target.last().toUtf8().constData(),
                        parent.get(), link.path.last().toUtf8().constData(), 0) < 0)
                return memberError(errno, link.path.last());
            const QString key = link.path.join(QLatin1Char('/'));
            if (waiting.contains(key))
                ready.append(key);
            ++op.completed.files;
        }
    }
    return waiting.isEmpty() ? Reply{} :
        failure("archive-link", QStringLiteral("A hard link in the archive points to a missing file."));
}

bool sameObject(const struct stat &left, const struct stat &right)
{
    return left.st_dev == right.st_dev && left.st_ino == right.st_ino;
}

QString objectVersion(const struct stat &status)
{
    return QStringLiteral("%1:%2:%3:%4").arg(qulonglong(status.st_dev))
        .arg(qulonglong(status.st_ino)).arg(status.st_ctim.tv_sec).arg(status.st_ctim.tv_nsec);
}

QJsonObject conflictEntry(const QString &name, const struct stat &status,
                          bool canReplace, const QString &suffix = {})
{
    return {
        {QStringLiteral("name"), name},
        {QStringLiteral("isDir"), bool(S_ISDIR(status.st_mode))},
        {QStringLiteral("overwriteAllowed"), canReplace},
        {QStringLiteral("version"), objectVersion(status)},
        {QStringLiteral("suffix"), suffix},
    };
}

Reply conflictReply(const QString &destination, const QJsonArray &entries, const QString &token = {})
{
    return Reply::ok({{QStringLiteral("conflict"), QJsonObject{
        {QStringLiteral("destination"), destination},
        {QStringLiteral("entries"), entries},
        {QStringLiteral("token"), token},
    }}});
}

QString availableName(int destFd, const QString &name, const QString &suffix,
                      const QSet<QString> &reserved, int *error)
{
    const QString base = name.chopped(suffix.size());
    QString candidate = name;
    for (int i = 2; i < 10001; ++i) {
        if (!reserved.contains(candidate)) {
            struct stat status;
            if (::fstatat(destFd, candidate.toUtf8().constData(), &status, AT_SYMLINK_NOFOLLOW) < 0) {
                if (errno == ENOENT)
                    return candidate;
                *error = errno;
                return {};
            }
        }
        candidate = base + QStringLiteral(" (%1)").arg(i) + suffix;
    }
    *error = EEXIST;
    return {};
}

// Exchange keeps the original available until the entire publication commits.
// Check the displaced object too, because another process can change its name
// between the last stat and the exchange.
int installMember(int stageFd, const QByteArray &member, int destFd, const QByteArray &name,
                  const struct stat *expected)
{
    if (!expected) {
        return ::renameat2(stageFd, member.constData(), destFd, name.constData(), RENAME_NOREPLACE) == 0
            ? 0 : errno;
    }
    struct stat status;
    if (::fstatat(destFd, name.constData(), &status, AT_SYMLINK_NOFOLLOW) < 0)
        return errno;
    if (objectVersion(status) != objectVersion(*expected))
        return EEXIST;
    if (::renameat2(stageFd, member.constData(), destFd, name.constData(), RENAME_EXCHANGE) < 0)
        return errno;
    if (::fstatat(stageFd, member.constData(), &status, AT_SYMLINK_NOFOLLOW) == 0
        && sameObject(status, *expected) && status.st_mode == expected->st_mode
        && status.st_size == expected->st_size
        && status.st_mtim.tv_sec == expected->st_mtim.tv_sec
        && status.st_mtim.tv_nsec == expected->st_mtim.tv_nsec)
        return 0;
    return ::renameat2(stageFd, member.constData(), destFd, name.constData(), RENAME_EXCHANGE) == 0
        ? EEXIST : ESTALE;
}

#ifdef HAVE_ARCHIVE_ZIP
using Zip = std::unique_ptr<zip_t, decltype(&zip_discard)>;
using ZipFile = std::unique_ptr<zip_file_t, decltype(&zip_fclose)>;

bool zipAvailable()
{
    return zip_compression_method_supported(ZIP_CM_DEFLATE, 0) != 0;
}

Reply zipError(int code, bool suppliedPassword)
{
    if (code == ZIP_ER_NOPASSWD)
        return failure("password-required", QStringLiteral("This archive requires a password."));
    if (code == ZIP_ER_WRONGPASSWD)
        return suppliedPassword
            ? failure("wrong-password", QStringLiteral("The password is incorrect or the encrypted data is damaged."))
            : failure("password-required", QStringLiteral("This archive requires a password."));
    if (code == ZIP_ER_ENCRNOTSUPP)
        return failure("archive-encryption", QStringLiteral("This archive uses an unsupported encryption method."));
    if (code == ZIP_ER_MEMORY)
        return ioError(ENOMEM, {}, false);
    if (code == ZIP_ER_READ || code == ZIP_ER_SEEK)
        return failure("archive-io", QStringLiteral("Could not read the archive."));
    return failure("archive-data", QStringLiteral("The ZIP archive is damaged or incomplete."));
}

struct ZipMember {
    zip_uint64_t index;
    QStringList parts;
    mode_t mode;
    qint64 size;
    time_t modified;
};

Reply extractZipMember(zip_t *archive, int stageFd, const ZipMember &member,
                       const QByteArray &password, QByteArray &buffer,
                       const std::atomic_bool &failed, Operation &op,
                       const std::function<void(const QString &, const Counts &)> &update)
{
    const auto &name = member.parts.last();
    qint64 folders = 0;
    const Descriptor parent = memberParent(stageFd, member.parts, &folders);
    if (!parent)
        return errno == ENOTDIR || errno == ELOOP ? unsafeMember() : ioError(errno, name, true);
    const QByteArray leaf = name.toUtf8();
    if (S_ISDIR(member.mode)) {
        const Reply result = makeMemberFolder(parent.get(), name, leaf, folders);
        if (!result.isEmpty())
            return result;
    }
    if (folders > 0)
        update(name, {.folders = folders});
    if (S_ISDIR(member.mode))
        return {};

    ZipFile memberFile(zip_fopen_index_encrypted(archive, member.index, 0,
        password.isEmpty() ? nullptr : password.constData()), zip_fclose);
    if (!memberFile)
        return zipError(zip_error_code_zip(zip_get_error(archive)), !password.isEmpty());
    const Descriptor output(::openat(parent.get(), leaf.constData(),
        O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, (member.mode & 0777) | 0600));
    if (!output)
        return memberError(errno, name);

    qint64 done = 0;
    while (!failed.load(std::memory_order_relaxed)) {
        if (op.cancel.cancelled())
            return stopped();
        const zip_int64_t count = zip_fread(memberFile.get(), buffer.data(), buffer.size());
        if (count < 0)
            return zipError(zip_error_code_zip(zip_file_get_error(memberFile.get())), !password.isEmpty());
        if (count == 0) {
            if (done == member.size)
                break;
            return zipError(ZIP_ER_EOF, !password.isEmpty());
        }
        if (count > member.size - done)
            return zipError(ZIP_ER_INCONS, !password.isEmpty());
        for (qint64 written = 0; written < count;) {
            const ssize_t size = ::write(output.get(), buffer.constData() + written, count - written);
            if (size < 0 && errno == EINTR)
                continue;
            if (size <= 0)
                return ioError(size < 0 ? errno : EIO, name, true);
            written += size;
        }
        done += count;
        update(name, {.bytes = count});
    }
    if (failed.load(std::memory_order_relaxed))
        return {};
    if (member.modified != 0) {
        const timespec times[] = {{0, UTIME_OMIT}, {member.modified, 0}};
        if (::futimens(output.get(), times) < 0)
            return ioError(errno, name, true);
    }
    update(name, {.files = 1});
    return {};
}

// Each worker has its own ZIP handle and independent seek offset. Formats
// whose members need sequential decoding or additional metadata use libarchive.
std::optional<Reply> parallelZip(int sourceFd, int stageFd, const QByteArray &password,
                                 Operation &op, QSet<QString> &names, qint64 &progressTotal)
{
    const int budget = archiveWorkerBudget();
    if (!zipAvailable() || budget < 2)
        return std::nullopt;
    const QByteArray source = fdPath(sourceFd).toUtf8();
    Zip archive(zip_open(source.constData(), ZIP_RDONLY, nullptr), zip_discard);
    if (!archive)
        return std::nullopt;
    const zip_int64_t count = zip_get_num_entries(archive.get(), 0);
    if (count < 2 || count > 100000)
        return std::nullopt;
    // Returns nullopt for anything the sequential libarchive path
    // must handle itself: unsupported compression or encryption, a
    // member without the stat fields needed to plan, or too little
    // independent work for extra readers to pay for opening their
    // own central directories. Folder entries are extracted first
    // on the main thread, so workers only create regular files
    // under directories that already exist in staging.
    QList<ZipMember> members;
    QList<ZipMember> folders;
    QSet<QString> topNames;
    QSet<QString> folderPaths;
    Counts totals;
    qint64 largest = 0;
    for (zip_uint64_t i = 0; i < zip_uint64_t(count); ++i) {
        if (op.cancel.cancelled())
            return stopped();
        zip_stat_t stat;
        zip_uint8_t system = 0;
        zip_uint32_t attributes = 0;
        if (zip_stat_index(archive.get(), i, 0, &stat) != 0
            || (stat.valid & (ZIP_STAT_NAME | ZIP_STAT_SIZE | ZIP_STAT_COMP_METHOD | ZIP_STAT_ENCRYPTION_METHOD))
                != (ZIP_STAT_NAME | ZIP_STAT_SIZE | ZIP_STAT_COMP_METHOD | ZIP_STAT_ENCRYPTION_METHOD)
            || zip_file_get_external_attributes(archive.get(), i, 0, &system, &attributes) != 0)
            return std::nullopt;
        mode_t mode = system == ZIP_OPSYS_UNIX || system == ZIP_OPSYS_OS_X ? attributes >> 16 : 0;
        const bool folder = S_ISDIR(mode) || QByteArrayView(stat.name).endsWith('/');
        if (mode == 0)
            mode = folder ? 0755 : 0644;
        if ((mode & S_IFMT) == 0)
            mode |= folder ? S_IFDIR : S_IFREG;
        if ((!S_ISDIR(mode) && !S_ISREG(mode)) || folder != bool(S_ISDIR(mode))
            || !zip_compression_method_supported(stat.comp_method, 0)
            || !zip_encryption_method_supported(stat.encryption_method, 0)
            || stat.size > zip_uint64_t(std::numeric_limits<qint64>::max() - totals.bytes))
            return std::nullopt;
        bool valid;
        QStringList parts = memberParts(stat.name, &valid);
        if (!valid)
            return unsafeMember();
        if (parts.isEmpty())
            return std::nullopt;
        topNames.insert(parts.first());
        QString prefix;
        const qsizetype folderCount = folder ? parts.size() : parts.size() - 1;
        for (qsizetype j = 0; j < folderCount; ++j) {
            prefix += QLatin1Char('/') + parts[j];
            folderPaths.insert(prefix);
        }
        ZipMember member{i, std::move(parts), mode, qint64(stat.size),
                         stat.valid & ZIP_STAT_MTIME ? stat.mtime : 0};
        if (folder) {
            folders.append(std::move(member));
        } else {
            members.append(std::move(member));
            totals.bytes += qint64(stat.size);
            largest = qMax(largest, qint64(stat.size));
            ++totals.files;
        }
    }
    totals.folders = folderPaths.size();
    const qint64 independentBytes = totals.bytes - largest;
    if (totals.bytes < 8 * MiB || independentBytes < 4 * MiB)
        return std::nullopt;
    // Each reader opens its own central directory. Keep that overhead within
    // the archive memory budget and start large members first.
    const qint64 readerMemory = count * 512 + bufferSize;
    const int readerLimit = int(qMin(qint64(budget), archiveMemoryBudget() / readerMemory));
    const int workers = qMin(qMin(readerLimit, int(members.size())),
                             1 + usefulWorkers(independentBytes, 8 * MiB, budget));
    if (workers < 2)
        return std::nullopt;
    std::sort(members.begin(), members.end(), [](const ZipMember &first, const ZipMember &second) {
        return first.size != second.size ? first.size > second.size : first.index < second.index;
    });

    op.totals = totals;
    const auto total = totals.bytes > 0 ? totals.bytes : totals.files;
    std::mutex progressMutex;
    std::atomic_bool failed = false;
    std::atomic<qsizetype> next = 0;
    Reply error;
    const auto update = [&](const QString &name, const Counts &counts) {
        const std::lock_guard lock(progressMutex);
        op.completed.bytes += counts.bytes;
        op.completed.files += counts.files;
        op.completed.folders += counts.folders;
        const auto done = totals.bytes > 0 ? op.completed.bytes : op.completed.files;
        op.publish(name, qMin(done, total - 1), total);
    };
    op.publish({}, 0, total);
    QList<FolderMetadata> metadata;
    QByteArray mainBuffer(bufferSize, Qt::Uninitialized);
    for (const ZipMember &folder : folders) {
        if (op.cancel.cancelled())
            return stopped();
        const Reply result = extractZipMember(archive.get(), stageFd, folder, password,
                                              mainBuffer, failed, op, update);
        if (!result.isEmpty())
            return result;
        metadata.append({folder.parts, folder.mode, {folder.modified, folder.modified ? 0 : UTIME_OMIT}});
    }
    const auto work = [&](zip_t *handle, QByteArray &buffer) {
        for (;;) {
            if (failed.load(std::memory_order_relaxed) || op.cancel.cancelled())
                return;
            const auto index = next.fetch_add(1, std::memory_order_relaxed);
            if (index >= members.size())
                return;
            const Reply result = extractZipMember(handle, stageFd, members.at(index), password,
                                                  buffer, failed, op, update);
            if (!result.isEmpty()) {
                const std::lock_guard lock(progressMutex);
                if (!failed.exchange(true, std::memory_order_relaxed))
                    error = result;
                return;
            }
        }
    };
    // Workers claim members from the shared atomic index; the
    // first failure recorded under progressMutex wins and stops
    // the remaining workers.
    {
        std::vector<std::jthread> pool;
        for (int i = 1; i < workers; ++i) {
            Zip handle(zip_open(source.constData(), ZIP_RDONLY, nullptr), zip_discard);
            if (!handle)
                break;
            try {
                pool.emplace_back([&, handle = std::move(handle)] {
                    QByteArray buffer(bufferSize, Qt::Uninitialized);
                    work(handle.get(), buffer);
                });
            } catch (const std::system_error &) {
                break;
            }
        }
        work(archive.get(), mainBuffer);
    }
    if (!error.isEmpty())
        return error;
    if (op.cancel.cancelled())
        return stopped();
    const Reply finished = finishFolders(stageFd, metadata, op.cancel);
    if (!finished.isEmpty())
        return finished;
    names = std::move(topNames);
    progressTotal = total;
    return Reply{};
}
#endif
#else
Reply missing()
{
    return Reply::fail(QStringLiteral("archive-unavailable"),
                       QStringLiteral("Install libarchive and rebuild the File Manager to use archives."));
}
#endif
} // namespace

struct ExtractionSession::Staged {
#ifdef HAVE_LIBARCHIVE
    Staged(Descriptor fd, QString path, const struct stat &archive, bool interactive)
        : destinationFd(std::move(fd)), directory(joinPath(fdPath(destinationFd.get()),
              QStringLiteral(".vb-extract-XXXXXX"))), destination(std::move(path)), source(archive),
          token(interactive ? QUuid::createUuid().toString(QUuid::WithoutBraces) : QString())
    {}

    Reply publish(bool overwrite, bool keepBoth, const QString &name,
                  const CancelToken &cancel, bool recheck = true);

    Descriptor destinationFd;
    QTemporaryDir directory;
    Descriptor stageFd;
    QString destination;
    struct stat source;
    QString token;
    QSet<QString> names;
    QHash<QString, QString> shown;
    QString firstConflict;
    QByteArray sourceRaw;
    QJsonObject summary;
    bool awaitingDecision = false;
    bool trashSource = false;
#endif
};

ExtractionSession::ExtractionSession() = default;
ExtractionSession::~ExtractionSession() = default;

#ifdef HAVE_LIBARCHIVE
Reply ExtractionSession::Staged::publish(bool overwrite, bool keepBoth, const QString &name,
                                         const CancelToken &cancel, bool recheck)
{
    awaitingDecision = false;
    if (cancel.cancelled())
        return stopped();
    struct stat anchored;
    struct stat currentDestination;
    if (::fstat(destinationFd.get(), &anchored) < 0
        || ::stat(QFile::encodeName(destination).constData(), &currentDestination) < 0
        || !sameObject(anchored, currentDestination))
        return failure("archive-destination", QStringLiteral("The destination folder changed. Choose it again."));

    // Publication is all-or-nothing from the caller's point of
    // view: the destination is revalidated against the anchored
    // fd, and a failure midway rolls installed members back to
    // staging (exchange for overwritten files, norplace for new
    // ones) instead of leaving a half-extracted tree behind.
    struct Change {
        QByteArray member;
        QByteArray target;
        std::optional<struct stat> replace;
    };
    QList<Change> changes;
    QJsonArray conflicts;
    QHash<QString, QString> current;
    QSet<QString> reserved = names;
    bool approved = true;
    QStringList ordered = names.values();
    ordered.sort();
    for (const QString &leaf : ordered) {
        const QByteArray encoded = leaf.toUtf8();
        Change change{encoded, encoded, std::nullopt};
        struct stat existing;
        const bool collides = ::fstatat(destinationFd.get(), encoded.constData(), &existing, AT_SYMLINK_NOFOLLOW) == 0;
        if (!collides && errno != ENOENT)
            return ioError(errno, leaf, true);
        const bool rename = keepBoth && (collides || leaf == firstConflict);
        if (collides || rename) {
            struct stat incoming;
            if (::fstatat(stageFd.get(), encoded.constData(), &incoming, AT_SYMLINK_NOFOLLOW) < 0)
                return ioError(errno, leaf, true);
            if (collides) {
                const bool compatible = (S_ISDIR(existing.st_mode) && S_ISDIR(incoming.st_mode))
                    || (S_ISREG(existing.st_mode) && S_ISREG(incoming.st_mode) && !sameObject(existing, source));
                const QString version = objectVersion(existing);
                conflicts.append(conflictEntry(leaf, existing, compatible));
                current.insert(leaf, version);
                approved = approved && compatible && shown.value(leaf) == version;
                if (overwrite && compatible) change.replace = existing;
            }
            if (rename) {
                const QString requested = leaf == firstConflict ? name : leaf;
                const QString fileSuffix = QFileInfo(requested).suffix();
                const QString suffix = S_ISDIR(incoming.st_mode) || fileSuffix.isEmpty()
                    ? QString() : QLatin1Char('.') + fileSuffix;
                int error = 0;
                const QString alternate = availableName(destinationFd.get(), requested, suffix, reserved, &error);
                if (alternate.isEmpty())
                    return ioError(error, requested, true);
                reserved.insert(alternate);
                change.target = alternate.toUtf8();
            }
        }
        changes.append(std::move(change));
    }

    if (!conflicts.isEmpty() && !keepBoth && (!overwrite || !approved)) {
        const QString leaf = conflicts.first().toObject().value(QStringLiteral("name")).toString();
        if (token.isEmpty())
            return ioError(EEXIST, leaf, true);
        shown = std::move(current);
        firstConflict = leaf;
        awaitingDecision = true;
        return conflictReply(destination, conflicts, token);
    }
    if (cancel.cancelled())
        return stopped();

    // Install in sorted name order; rollback below unwinds in the
    // exact reverse order, so each exchange pairs with its member.
    QJsonArray targets;
    for (qsizetype i = 0; i < changes.size(); ++i) {
        const auto &change = changes[i];
        const int error = installMember(stageFd.get(), change.member, destinationFd.get(), change.target,
                                        change.replace ? &*change.replace : nullptr);
        if (error == 0) {
            targets.append(joinPath(destination, QString::fromUtf8(change.target)));
            continue;
        }
        bool rolledBack = error != ESTALE;
        for (qsizetype rollback = i; rollback > 0; --rollback) {
            const auto &old = changes[rollback - 1];
            const unsigned flags = old.replace ? RENAME_EXCHANGE : RENAME_NOREPLACE;
            if (::renameat2(destinationFd.get(), old.target.constData(),
                            stageFd.get(), old.member.constData(), flags) < 0)
                rolledBack = false;
        }
        if (!rolledBack) {
            directory.setAutoRemove(false);
            return failure("archive-partial", QStringLiteral("The extraction could not finish. Some items remain in the destination or its temporary extraction folder."));
        }
        if (recheck && !token.isEmpty() && (error == EEXIST || error == ENOENT))
            return publish(false, false, {}, cancel, false);
        if (error == ENOSYS || error == EINVAL || error == EOPNOTSUPP)
            return failure("archive-destination", QStringLiteral("This filesystem cannot safely publish the extracted files. Choose a different folder."));
        return ioError(error, QString::fromUtf8(change.target), true);
    }
    return Reply::ok({{QStringLiteral("targets"), targets}, {QStringLiteral("summary"), summary}});
}
#endif

Reply ExtractionSession::resolve(const QJsonObject &request, const CancelToken &cancel)
{
#ifdef HAVE_LIBARCHIVE
    _trashSource.clear();
    const QString token = request.value(QStringLiteral("token")).toString();
    if (!pending || token != pending->token)
        return failure("archive-expired", QStringLiteral("Start the extraction again to apply this choice."));
    const bool overwrite = request.value(QStringLiteral("overwrite")).toBool();
    const QString name = request.value(QStringLiteral("name")).toString().trimmed();
    if (!overwrite && !validName(name))
        return failure("archive-name", QStringLiteral("Enter a new name without a slash."));
    auto stage = std::move(pending);
    const Reply result = stage->publish(overwrite, !overwrite, name, cancel);
    if (stage->awaitingDecision)
        pending = std::move(stage);
    else if (result.isOk() && stage->trashSource)
        _trashSource = stage->sourceRaw;
    return result;
#else
    Q_UNUSED(request)
    Q_UNUSED(cancel)
    return missing();
#endif
}

Reply ExtractionSession::discard(const QJsonObject &request)
{
#ifdef HAVE_LIBARCHIVE
    if (pending && request.value(QStringLiteral("token")).toString() == pending->token) {
        pending.reset();
        _trashSource.clear();
    }
#else
    Q_UNUSED(request)
#endif
    return Reply::ok();
}

QByteArray ExtractionSession::takeTrashSource()
{
    return std::exchange(_trashSource, QByteArray());
}

Reply capabilities()
{
    QJsonArray rows;
    const auto &table = capabilityTable();
    for (size_t i = 0; i < table.size(); ++i) {
        const auto &format = formats[i];
        const auto &capability = table[i];
        QString reason;
        if (!format.container)
            reason = QStringLiteral("RAR archives can be extracted, but libarchive cannot create them.");
        else if (!capability.available) {
#ifdef HAVE_LIBARCHIVE
            reason = QStringLiteral("This build of libarchive could not write this format.");
#else
            reason = QStringLiteral("Install libarchive and rebuild the File Manager to create archives.");
#endif
        }
        rows.append(QJsonObject{
            {QStringLiteral("id"), QString::fromLatin1(format.id)},
            {QStringLiteral("label"), QString::fromLatin1(format.label)},
            {QStringLiteral("suffix"), QString::fromLatin1(format.suffix)},
            {QStringLiteral("enabled"), capability.available},
            {QStringLiteral("reason"), reason},
            {QStringLiteral("password"), capability.password},
            {QStringLiteral("minLevel"), format.minLevel},
            {QStringLiteral("maxLevel"), capability.maxLevel},
            {QStringLiteral("defaultLevel"), qMin(format.defaultLevel, capability.maxLevel)},
        });
    }
#ifdef HAVE_LIBARCHIVE
    const bool extraction = readerWorks();
#else
    const bool extraction = false;
#endif
    return Reply::ok({{QStringLiteral("extract"), extraction}, {QStringLiteral("formats"), rows}});
}

namespace {

QString archiveVersion()
{
#ifdef HAVE_LIBARCHIVE
    QString version = QString::fromLatin1(archive_version_string());
    version.remove(QStringLiteral("libarchive "));
    return version;
#else
    return {};
#endif
}

} // namespace

QJsonObject diagnostic()
{
    Diagnostics::Check check;
    check.id = QStringLiteral("libarchive");
    check.category = QStringLiteral("archives");
    check.description = QStringLiteral("Archive extraction and compression");
    check.optional = true;
#ifdef HAVE_LIBARCHIVE
    check.version = archiveVersion();
    const bool readable = readerWorks();
    const auto &capabilities = capabilityTable();
    QStringList unavailable;
    for (size_t i = 0; i < capabilities.size(); ++i) {
        if (formats[i].container && !capabilities[i].available)
            unavailable.append(QString::fromLatin1(formats[i].label));
    }
    if (!capabilities[0].password)
        unavailable.append(QStringLiteral("ZIP AES encryption"));

    if (readable && unavailable.isEmpty()) {
        check.state = QStringLiteral("healthy");
        check.message = QStringLiteral("Archive extraction and compression available.");
        check.details = {QStringLiteral("libarchive %1").arg(check.version),
                         QStringLiteral("Reading and writing the advertised formats is available.")};
    } else {
        check.state = QStringLiteral("degraded");
        check.cause = readable ? QStringLiteral("partial") : QStringLiteral("init-failure");
        check.message = readable ? QStringLiteral("Some archive formats are unavailable.")
                                 : QStringLiteral("The archive reader could not be initialized.");
        if (!readable)
            check.details.append(QStringLiteral(
                "libarchive is loaded but its reader rejected the initialization probe."));
        if (!unavailable.isEmpty())
            check.details.append(
                QStringLiteral("Unavailable: %1.").arg(unavailable.join(QStringLiteral(", "))));
        check.impact = QStringLiteral("Affected archives cannot be created or encrypted.");
        check.resolution = QStringLiteral(
            "Install a libarchive build that provides these format writers.");
    }
#else
    check.state = QStringLiteral("missing");
    check.cause = QStringLiteral("missing-dependency");
    check.message = QStringLiteral("Archive support is unavailable.");
    check.details = {QStringLiteral("The File Manager was built without libarchive.")};
    check.impact = QStringLiteral("Archives cannot be browsed, extracted or created.");
    check.resolution = QStringLiteral("Install libarchive and rebuild the File Manager.");
#endif
    return check.json();
}

QJsonObject xzDiagnostic()
{
    Diagnostics::Check check;
    check.id = QStringLiteral("liblzma");
    check.category = QStringLiteral("archives");
    check.description = QStringLiteral("Parallel XZ extraction");
    check.optional = true;
#ifdef HAVE_ARCHIVE_LZMA
    check.version = QString::fromLatin1(lzma_version_string());
    if (xzAvailable()) {
        check.state = QStringLiteral("healthy");
        check.message = QStringLiteral("Parallel XZ extraction available.");
        check.details = {QStringLiteral("Independent blocks extract on multiple workers.")};
    } else {
        check.state = QStringLiteral("degraded");
        check.cause = QStringLiteral("init-failure");
        check.message = QStringLiteral("The parallel XZ decoder could not be initialized.");
        check.details = {QStringLiteral(
            "liblzma %1 is loaded but its decoder rejected the initialization probe.")
                             .arg(check.version)};
        check.impact = QStringLiteral("XZ archives extract on a single worker.");
        check.resolution = QStringLiteral(
            "Install a current xz package and rebuild the File Manager.");
    }
#else
    check.state = QStringLiteral("missing");
    check.cause = QStringLiteral("missing-dependency");
    check.message = QStringLiteral("Parallel XZ extraction requires liblzma 5.4 or newer.");
    check.details = {QStringLiteral("This build was compiled without liblzma 5.4 support.")};
    check.impact = QStringLiteral("XZ archives extract on a single worker.");
    check.resolution = QStringLiteral("Install xz 5.4 or newer and rebuild the File Manager.");
#endif
    return check.json();
}

QJsonObject zipDiagnostic()
{
    Diagnostics::Check check;
    check.id = QStringLiteral("libzip");
    check.category = QStringLiteral("archives");
    check.description = QStringLiteral("Parallel ZIP extraction");
    check.optional = true;
#ifdef HAVE_ARCHIVE_ZIP
    check.version = QString::fromLatin1(zip_libzip_version());
    if (zipAvailable()) {
        check.state = QStringLiteral("healthy");
        check.message = QStringLiteral("Parallel ZIP extraction available.");
        check.details = {QStringLiteral("Independent entries extract on multiple workers.")};
    } else {
        check.state = QStringLiteral("degraded");
        check.cause = QStringLiteral("init-failure");
        check.message = QStringLiteral("The parallel ZIP decoder could not be initialized.");
        check.details = {QStringLiteral(
            "libzip %1 is loaded but could not initialize DEFLATE.")
                             .arg(check.version)};
        check.impact = QStringLiteral("ZIP archives extract on a single worker.");
        check.resolution = QStringLiteral(
            "Install a current libzip package and rebuild the File Manager.");
    }
#else
    check.state = QStringLiteral("missing");
    check.cause = QStringLiteral("missing-dependency");
    check.message = QStringLiteral("Parallel ZIP extraction requires libzip 1.7 or newer.");
    check.details = {QStringLiteral("This build was compiled without libzip 1.7 support.")};
    check.impact = QStringLiteral("ZIP archives extract on a single worker.");
    check.resolution = QStringLiteral(
        "Install libzip and rebuild for parallel ZIP extraction.");
#endif
    return check.json();
}

Reply access(const QJsonObject &request)
{
#ifdef HAVE_LIBARCHIVE
    const QString path = localPath(request.value(QStringLiteral("destination")));
    if (path.isEmpty())
        return failure("archive-path", QStringLiteral("Choose an existing local folder."));
    int error = 0;
    if (!destinationFd(path, &error))
        return ioError(error, path, true);
    return Reply::ok();
#else
    Q_UNUSED(request)
    return missing();
#endif
}

Reply compress(const QJsonObject &request, const CancelToken &cancel, const Progress &progress,
               const ObserveStagedOutput &observe)
{
#ifdef HAVE_LIBARCHIVE
    Operation op(cancel, progress);
    op.publish({}, 0, 0, Phase::Preparing);
    // The archive is built in a temp file inside the destination
    // folder and published only once complete (installMember), so
    // a cancelled or failed compression never leaves a partial
    // archive at the chosen name. Overwrite is version-checked
    // against the stat captured before the potentially long write.
    const QString formatId = request.value(QStringLiteral("format")).toString();
    const auto &capabilities = capabilityTable();
    size_t index = 0;
    while (index < capabilities.size() && QString::fromLatin1(formats[index].id) != formatId)
        ++index;
    if (index == capabilities.size() || !capabilities[index].available)
        return failure("archive-format", QStringLiteral("This format is unavailable for compression."));
    const auto &format = formats[index];
    const auto &capability = capabilities[index];
    const QString password = request.value(QStringLiteral("password")).toString();
    if (password.contains(QChar::Null) || (!password.isEmpty() && !capability.password))
        return failure("archive-encryption", QStringLiteral("Password protection is unavailable for this format or password."));
    const int level = request.value(QStringLiteral("level")).toInt(format.defaultLevel);
    if (capability.maxLevel > 0 && (level < format.minLevel || level > capability.maxLevel))
        return failure("archive-level", QStringLiteral("Choose a compression level supported by this format."));
    QString name = request.value(QStringLiteral("name")).toString().trimmed();
    if (!validName(name))
        return failure("archive-name", QStringLiteral("Enter an archive name without a slash."));
    const QString suffix = QString::fromLatin1(format.suffix);
    if (!name.endsWith(suffix, Qt::CaseInsensitive))
        name += suffix;
    const QString destination = localPath(request.value(QStringLiteral("destination")));
    if (destination.isEmpty())
        return failure("archive-path", QStringLiteral("Choose an existing local folder."));
    int error = 0;
    const auto destFd = destinationFd(destination, &error);
    if (!destFd)
        return ioError(error, destination, true);
    const auto selection = request.value(QStringLiteral("sources")).toArray();
    const bool interactive = request.value(QStringLiteral("resolveConflicts")).toBool();
    const auto canReplace = [&](const struct stat &existing) {
        if (!S_ISREG(existing.st_mode))
            return false;
        for (const QJsonValue &value : selection) {
            struct stat item;
            const auto path = localPath(value);
            if (!path.isEmpty() && ::lstat(QFile::encodeName(path).constData(), &item) == 0
                && sameObject(item, existing))
                return false;
        }
        return true;
    };
    const auto conflict = [&](const struct stat &existing) {
        return interactive
            ? conflictReply(destination, {conflictEntry(name, existing, canReplace(existing), suffix)})
            : ioError(EEXIST, name, true);
    };
    std::optional<struct stat> replace;
    if (request.value(QStringLiteral("keepBoth")).toBool()) {
        const QString alternate = availableName(destFd.get(), name, suffix, {}, &error);
        if (alternate.isEmpty())
            return ioError(error, name, true);
        name = alternate;
    } else {
        struct stat existing;
        if (::fstatat(destFd.get(), name.toUtf8().constData(), &existing, AT_SYMLINK_NOFOLLOW) == 0) {
            if (!canReplace(existing)
                || request.value(QStringLiteral("overwriteVersion")).toString() != objectVersion(existing))
                return conflict(existing);
            replace = existing;
        } else if (errno != ENOENT) {
            return ioError(errno, name, true);
        }
    }

    QStringList sources;
    QSet<QString> sourcePaths;
    QSet<QString> sourceNames;
    const QString canonicalDestination = QFileInfo(fdPath(destFd.get())).canonicalFilePath();
    if (canonicalDestination.isEmpty())
        return failure("archive-path", QStringLiteral("The destination folder moved or is no longer accessible."));
    for (const QJsonValue &value : selection) {
        const QString source = localPath(value);
        const QString leaf = QFileInfo(source).fileName();
        if (source.isEmpty() || !validName(leaf) || absoluteMember(leaf))
            return failure("archive-source", QStringLiteral("Select local files or folders with archive-compatible names."));
        if (sourcePaths.contains(source))
            continue;
        if (sourceNames.contains(leaf))
            return failure("archive-source", QStringLiteral("Two selected items are named “%1”. Rename one or compress them separately.").arg(leaf));
        FileStat stat;
        if (!statPath(source.toUtf8(), false, &stat, &error))
            return ioError(error, leaf, false);
        if (stat.isDir()
            && withinDirectory(canonicalDestination.toUtf8(),
                               QFileInfo(source).canonicalFilePath().toUtf8()))
            return failure("archive-source", QStringLiteral("Choose a destination outside the folders being compressed."));
        sources.append(source);
        sourcePaths.insert(source);
        sourceNames.insert(leaf);
        const Reply result = visitSource(AT_FDCWD, source.toUtf8(), leaf, nullptr, op, 0);
        if (!result.isEmpty())
            return result;
    }
    if (sources.isEmpty())
        return failure("archive-source", QStringLiteral("Select at least one file or folder to compress."));

    // ZIPX compresses each member independently, while tar filters see one
    // stream containing all members and their headers.
    const qint64 streamSize = format.method ? op.largestSource
        : op.totals.bytes + (op.totals.files + op.totals.folders) * 512;
    const int threads = capability.threads ? compressionWorkers(format, level, streamSize) : 0;
    QTemporaryFile output(joinPath(fdPath(destFd.get()), QStringLiteral(".vb-compress-XXXXXX")));
    if (!output.open())
        return ioError(errno, destination, true);
    if (::fstat(output.handle(), &op.stagedFile) < 0)
        return ioError(errno, destination, true);
    auto subscription = observe(destination.toUtf8(), output.handle(), name, {});
    Output writerOutput{output.handle(), cancel};
    Writer writer(archive_write_new(), archive_write_free);
    if (!configureWriter(writer.get(), format, capability.maxLevel > 0 ? level : -1,
                         password.toUtf8(), threads))
        return failure("archive-format", QStringLiteral("The selected archive settings are unavailable."));
    archive_write_set_bytes_in_last_block(writer.get(), 1);
    if (archive_write_open(writer.get(), &writerOutput, nullptr, writeOutput, nullptr) != ARCHIVE_OK)
        return codecError(writer.get(), name, true, false, cancel);
    for (const QString &source : sources) {
        const Reply result = visitSource(AT_FDCWD, source.toUtf8(), QFileInfo(source).fileName(),
                                         writer.get(), op, 0);
        if (!result.isEmpty()) {
            archive_write_fail(writer.get());
            return result;
        }
    }
    if (archive_write_close(writer.get()) != ARCHIVE_OK)
        return codecError(writer.get(), name, true, false, cancel);
    if (cancel.cancelled())
        return stopped();
    subscription.reset();
    // O_TMPFILE keeps the staged archive out of listings until publication.
    const QByteArray staged = QFileInfo(output.fileName()).fileName().toUtf8();
    const QByteArray filename = name.toUtf8();
    int code = installMember(destFd.get(), staged, destFd.get(), filename, replace ? &*replace : nullptr);
    if (code == ENOENT && replace) {
        replace.reset();
        code = installMember(destFd.get(), staged, destFd.get(), filename, nullptr);
    }
    if (code != 0) {
        if (code == ESTALE) {
            output.setAutoRemove(false);
            return failure("archive-partial", QStringLiteral("The destination changed during replacement. The displaced file remains in the temporary archive."));
        }
        struct stat existing;
        if (code == EEXIST && ::fstatat(destFd.get(), filename.constData(), &existing, AT_SYMLINK_NOFOLLOW) == 0)
            return conflict(existing);
        if (code == ENOSYS || code == EINVAL || code == EOPNOTSUPP)
            return failure("archive-destination", QStringLiteral("This filesystem cannot safely publish the archive. Choose a different folder."));
        return ioError(code, name, true);
    }
    if (!replace)
        output.setAutoRemove(false);
    reportCompression({}, op, true);
    return op.success({joinPath(destination, name)});
#else
    Q_UNUSED(request)
    Q_UNUSED(cancel)
    Q_UNUSED(progress)
    Q_UNUSED(observe)
    return missing();
#endif
}

Reply ExtractionSession::extract(const QJsonObject &request, const CancelToken &cancel,
                                 const Progress &progress, const ObserveStagedOutput &observe)
{
#ifdef HAVE_LIBARCHIVE
    pending.reset();
    _trashSource.clear();
    // Extraction stages every member under a private temp
    // directory first; Staged::publish then installs them
    // all-or-nothing and negotiates conflicts from that staged
    // copy. ZIP archives with enough independent members take
    // the parallel path and fall back to the sequential reader
    // below for everything else.
    const QString source = localPath(request.value(QStringLiteral("path")));
    const QString destination = localPath(request.value(QStringLiteral("destination")));
    if (source.isEmpty() || destination.isEmpty())
        return failure("archive-path", QStringLiteral("Choose a local archive and an existing local folder."));
    const QString name = QFileInfo(source).fileName();
    const QByteArray password = request.value(QStringLiteral("password")).toString().toUtf8();
    if (password.contains('\0'))
        return failure("wrong-password", QStringLiteral("The password contains an unsupported character."));
    int error = 0;
    auto destFd = destinationFd(destination, &error);
    if (!destFd)
        return ioError(error, destination, true);
    const Descriptor file(::open(QFile::encodeName(source).constData(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK));
    struct stat status;
    if (!file || ::fstat(file.get(), &status) < 0)
        return ioError(errno, name, false);
    if (!S_ISREG(status.st_mode))
        return unsupportedEntry(name);
    if (status.st_size == 0)
        return failure("archive-data", QStringLiteral("The archive is empty or incomplete."));

    Operation op(cancel, progress);
    auto stage = std::make_unique<Staged>(std::move(destFd), destination, status,
                                         request.value(QStringLiteral("resolveConflicts")).toBool());
    stage->sourceRaw = QFile::encodeName(source);
    stage->trashSource = request.value(QStringLiteral("trashSource")).toBool();
    if (!stage->directory.isValid())
        return ioError(errno, destination, true);
    stage->stageFd = Descriptor(::open(QFile::encodeName(stage->directory.path()).constData(),
                                       O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (!stage->stageFd)
        return ioError(errno, destination, true);
    const int stageFd = stage->stageFd.get();
    auto subscription = observe(destination.toUtf8(), stageFd, {}, {});
    const auto finish = [&](qint64 total) {
        subscription.reset();
        stage->summary = op.summary();
        const Reply result = stage->publish(false, false, {}, cancel);
        if (stage->awaitingDecision)
            pending = std::move(stage);
        else if (result.isOk() && stage->trashSource)
            _trashSource = stage->sourceRaw;
        op.publish({}, total, total);
        return result;
    };

#if defined(HAVE_ARCHIVE_ZIP) || defined(HAVE_ARCHIVE_LZMA)
    char magic[6];
    const ssize_t magicSize = ::pread(file.get(), magic, sizeof(magic), 0);
#endif
#ifdef HAVE_ARCHIVE_ZIP
    const bool isZip = (magicSize >= 4 && QByteArrayView(magic, 4) == "PK\x03\x04")
        || name.endsWith(QLatin1String(".zip"), Qt::CaseInsensitive)
        || name.endsWith(QLatin1String(".zipx"), Qt::CaseInsensitive);
    if (isZip) {
        qint64 total = 0;
        const auto parallel = parallelZip(file.get(), stageFd, password, op, stage->names, total);
        if (parallel)
            return parallel->isEmpty() ? finish(total) : *parallel;
    }
#endif
    Input input(file.get(), cancel);
    Reader reader(archive_read_new(), archive_read_free);
    if (!reader)
        return failure("out-of-memory", QStringLiteral("There isn’t enough memory to open the archive."));
    QString rawName = rawOutputName(name);
    if (rawName.endsWith(QLatin1String(".tar"), Qt::CaseInsensitive))
        rawName.clear();
    bool decodedXz = false;
#ifdef HAVE_ARCHIVE_LZMA
    if (xzAvailable() && magicSize == sizeof(magic)
        && QByteArrayView(magic, sizeof(magic)) == QByteArrayView("\xfd" "7zXZ\0", 6)) {
        if (!startXz(input.stream, archiveWorkerBudget(), archiveMemoryBudget()))
            return failure("out-of-memory", QStringLiteral("Could not allocate memory for XZ extraction."));
        input.compressed.resize(bufferSize);
        decodedXz = true;
    }
#endif
    archive_read_support_format_all(reader.get());
    if (!rawName.isEmpty())
        archive_read_support_format_raw(reader.get());
    for (const Filter filter : nativeFilters())
        filter(reader.get());
    if (!password.isEmpty())
        archive_read_add_passphrase(reader.get(), password.constData());
    if (!decodedXz)
        archive_read_set_seek_callback(reader.get(), seekInput);
    op.publish({}, 0, status.st_size);
    if (archive_read_open(reader.get(), &input, nullptr, readInput, nullptr) != ARCHIVE_OK)
        return codecError(reader.get(), name, false, !password.isEmpty(), cancel);

    auto &topNames = stage->names;
    QSet<QString> regularFiles;
    QList<DeferredLink> links;
    QList<FolderMetadata> folders;
    for (;;) {
        if (cancel.cancelled())
            return stopped();
        archive_entry *entry = nullptr;
        const int result = archive_read_next_header(reader.get(), &entry);
        if (result == ARCHIVE_EOF)
            break;
        if (result != ARCHIVE_OK)
            return codecError(reader.get(), name, false, !password.isEmpty(), cancel);
        QStringList parts;
        if (archive_format(reader.get()) == ARCHIVE_FORMAT_RAW) {
            if (rawName.isEmpty() || (!decodedXz && archive_filter_code(reader.get(), 0) == ARCHIVE_FILTER_NONE))
                return failure("archive-format", QStringLiteral("The file is not a supported compressed stream."));
            parts.append(rawName);
        } else {
            bool valid;
            parts = memberParts(archive_entry_pathname_utf8(entry), &valid);
            if (!valid)
                return unsafeMember();
            if (parts.isEmpty()) {
                if (archive_entry_filetype(entry) == AE_IFDIR)
                    continue;
                return unsafeMember();
            }
        }
        topNames.insert(parts.first());
        const Reply written = writeMember(reader.get(), entry, stageFd, parts, links, folders,
                                          regularFiles, input, status.st_size, !password.isEmpty(), op);
        if (!written.isEmpty())
            return written;
        op.publish(parts.last(), qMin(input.bytesRead, status.st_size - status.st_size / 100 - 1),
                   status.st_size);
    }
    if (topNames.isEmpty() && !rawName.isEmpty() && archive_format(reader.get()) == ARCHIVE_FORMAT_EMPTY
        && (decodedXz || archive_filter_code(reader.get(), 0) != ARCHIVE_FILTER_NONE)) {
        const Descriptor empty(::openat(stageFd, rawName.toUtf8().constData(),
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0600));
        if (!empty)
            return memberError(errno, rawName);
        topNames.insert(rawName);
        ++op.completed.files;
    }
#ifdef HAVE_ARCHIVE_LZMA
    // A tar reader can stop at its end marker before the XZ index and
    // checksum reach the decoder.
    while (decodedXz && !input.xzFinished) {
        if (readXz(reader.get(), input) < 0)
            return codecError(reader.get(), name, false, !password.isEmpty(), cancel);
    }
#endif
    if (archive_read_close(reader.get()) != ARCHIVE_OK)
        return codecError(reader.get(), name, false, !password.isEmpty(), cancel);
    const Reply linked = finishLinks(stageFd, links, regularFiles, op);
    if (!linked.isEmpty())
        return linked;
    const Reply finished = finishFolders(stageFd, folders, cancel);
    if (!finished.isEmpty())
        return finished;
    return finish(status.st_size);
#else
    Q_UNUSED(request)
    Q_UNUSED(cancel)
    Q_UNUSED(progress)
    Q_UNUSED(observe)
    return missing();
#endif
}
} // namespace ArchiveService
