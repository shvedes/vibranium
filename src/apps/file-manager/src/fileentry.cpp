#include "fileentry.h"
#include "filestat.h"
#include "pathkey.h"

#include <QFile>
#include <QHash>
#include <QMimeDatabase>
#include <QSet>
#include <QVarLengthArray>

#include <cerrno>
#include <charconv>
#include <dirent.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

// --------------------------------------------------------------- identities

template<typename Lookup>
QString cachedIdentity(QHash<quint32, QString> &cache, quint32 id, Lookup lookup)
{
    const auto hit = cache.constFind(id);
    if (hit != cache.constEnd())
        return hit.value();
    QString name = QString::number(id);
    lookup(id, &name);
    // Filesystems and desktop session users repeat a handful of ids. A cap
    // keeps the cache bounded even on a hostile or generated tree.
    if (cache.size() >= 256)
        cache.clear();
    cache.insert(id, name);
    return name;
}

// ------------------------------------------------------------ credentials
//
// QFileInfo's isReadable/isWritable/isExecutable call access(2), adding three
// syscalls per listed entry (and each access can be an expensive path walk).
// The same answer follows from the permission bits and the process's real
// credentials, which are fixed for the life of the backend. POSIX ACLs are
// the one case where the bits are not the whole answer; a file manager's
// read-only/write-only badge does not need to resolve them, and the bit view
// is what the permissions column already shows.
struct Credentials {
    uid_t uid = 0;
    gid_t gid = 0;
    QVarLengthArray<gid_t, 16> groups;

    Credentials()
    {
        uid = ::getuid();
        gid = ::getgid();
        const int count = ::getgroups(0, nullptr);
        if (count > 0) {
            groups.resize(count);
            const int got = ::getgroups(count, groups.data());
            if (got < 0)
                groups.clear();
            else
                groups.resize(got);
        }
    }

    bool inGroup(gid_t group) const
    {
        if (group == gid)
            return true;
        for (const gid_t candidate : groups) {
            if (candidate == group)
                return true;
        }
        return false;
    }
};

const Credentials &credentials()
{
    thread_local const Credentials value;
    return value;
}

// --------------------------------------------------------------- mime facts
//
// QMimeDatabase matches globs (including literal names such as CMakeLists.txt)
// on every call; it does not memoize by name. The window lists the same names
// repeatedly, so a bounded name cache turns a refresh into hash lookups. The
// kind and label are cached by mime name inside typeLabelOfName/kindOfName's
// users, so a page of plain text pays the database once per name.

struct MimeFacts {
    QString name;
    QString kind;
    QString label;
};

QString kindForMimeName(const QString &mimeName, const QString &suffix)
{
    if (mimeName.startsWith(QLatin1String("image/")))
        return QStringLiteral("image");
    if (mimeName.startsWith(QLatin1String("audio/")))
        return QStringLiteral("audio");
    if (mimeName.startsWith(QLatin1String("video/")))
        return QStringLiteral("video");
    if (mimeName == QLatin1String("application/pdf"))
        return QStringLiteral("pdf");
    if (mimeName.contains(QLatin1String("font"))
        || mimeName.startsWith(QLatin1String("application/x-font")))
        return QStringLiteral("font");

    static const QSet<QString> archiveSuffixes = {
        QStringLiteral("zip"), QStringLiteral("zipx"), QStringLiteral("tar"), QStringLiteral("gz"),
        QStringLiteral("tgz"), QStringLiteral("bz2"), QStringLiteral("xz"),
        QStringLiteral("7z"), QStringLiteral("rar"), QStringLiteral("zst"),
        QStringLiteral("lz"), QStringLiteral("lzma"), QStringLiteral("cab"),
        QStringLiteral("tbz"), QStringLiteral("tbz2"), QStringLiteral("txz"),
        QStringLiteral("tzst"), QStringLiteral("tlz"), QStringLiteral("lz4"),
        QStringLiteral("lzo"), QStringLiteral("z"), QStringLiteral("cpio"),
        QStringLiteral("deb"), QStringLiteral("rpm"), QStringLiteral("ar"),
        QStringLiteral("lha"), QStringLiteral("lzh"), QStringLiteral("xar"),
        QStringLiteral("iso"), QStringLiteral("warc"), QStringLiteral("uu"),
    };
    if (archiveSuffixes.contains(suffix)
        || mimeName == QLatin1String("application/zip")
        || mimeName == QLatin1String("application/x-tar")
        || mimeName == QLatin1String("application/gzip")
        || mimeName == QLatin1String("application/x-7z-compressed")
        || mimeName == QLatin1String("application/vnd.rar"))
        return QStringLiteral("archive");

    if (mimeName.startsWith(QLatin1String("text/"))
        || mimeName == QLatin1String("application/json")
        || mimeName == QLatin1String("application/xml")
        || mimeName == QLatin1String("application/javascript")
        || mimeName == QLatin1String("application/x-shellscript")
        || mimeName == QLatin1String("application/x-desktop"))
        return QStringLiteral("text");
    return QStringLiteral("file");
}

const MimeFacts &mimeFactsFor(const QByteArray &rawName)
{
    struct Cache {
        QHash<QByteArray, MimeFacts> facts;
    };
    thread_local Cache cache;

    // Keyed by the whole raw name because literal globs (CMakeLists.txt,
    // Makefile,...) take precedence over the suffix in QMimeDatabase, and
    // because two display strings can describe different byte names.
    const auto hit = cache.facts.constFind(rawName);
    if (hit != cache.facts.constEnd())
        return hit.value();

    const QString fileName = displayNameText(rawName);
    const int dot = fileName.lastIndexOf(QLatin1Char('.'));
    const QString suffix = dot > 0 ? fileName.mid(dot + 1).toLower() : QString();
    const QMimeType mime = mimeDatabase().mimeTypeForFile(
        fileName, QMimeDatabase::MatchExtension);
    MimeFacts facts;
    facts.name = mime.name();
    facts.kind = kindForMimeName(facts.name, suffix);
    facts.label = typeLabelOfName(false, fileName, mime);

    if (cache.facts.size() >= 32768)
        cache.facts.clear();
    const auto inserted = cache.facts.insert(rawName, std::move(facts));
    return inserted.value();
}
} // namespace

QMimeDatabase &mimeDatabase()
{
    thread_local QMimeDatabase database;
    return database;
}

QString userName(quint32 id)
{
    thread_local QHash<quint32, QString> cache;
    return cachedIdentity(cache, id, [](quint32 uid, QString *name) {
        struct passwd entry;
        struct passwd *result = nullptr;
        char buffer[4096];
        if (::getpwuid_r(uid, &entry, buffer, sizeof(buffer), &result) == 0
            && result != nullptr)
            *name = QString::fromLocal8Bit(result->pw_name);
    });
}

QString groupName(quint32 id)
{
    thread_local QHash<quint32, QString> cache;
    return cachedIdentity(cache, id, [](quint32 gid, QString *name) {
        struct group entry;
        struct group *result = nullptr;
        char buffer[4096];
        if (::getgrgid_r(gid, &entry, buffer, sizeof(buffer), &result) == 0
            && result != nullptr)
            *name = QString::fromLocal8Bit(result->gr_name);
    });
}

QString kindOfName(bool isDir, const QString &fileName, const QMimeType &mime)
{
    if (isDir)
        return QStringLiteral("folder");
    const int dot = fileName.lastIndexOf(QLatin1Char('.'));
    const QString suffix = dot > 0 ? fileName.mid(dot + 1).toLower() : QString();
    return kindForMimeName(mime.name(), suffix);
}

QString typeLabelOfName(bool isDir, const QString &fileName, const QMimeType &mime)
{
    if (isDir)
        return QStringLiteral("Folder");
    thread_local QHash<QString, QString> labels;
    const QString key = mime.name();
    const auto hit = labels.constFind(key);
    if (hit != labels.constEnd())
        return hit.value();

    QString label = mime.comment().trimmed();
    if (label.isEmpty()) {
        const int dot = fileName.lastIndexOf(QLatin1Char('.'));
        const QString suffix = dot > 0 ? fileName.mid(dot + 1).toUpper() : QString();
        label = suffix.isEmpty() ? QStringLiteral("File")
                                 : suffix + QStringLiteral(" file");
    }
    if (labels.size() >= 1024)
        labels.clear();
    labels.insert(key, label);
    return label;
}

// A shebang is the reliable signal for a source script: extensions are
// optional, and mime guesses a script as plain text. Only known interpreters
// count, so a random executable with "#!" stays a regular entry.
bool shebangUsesScriptInterpreter(const unsigned char *data, ssize_t count)
{
    if (count <= 2)
        return false;
    QByteArray line(reinterpret_cast<const char *>(data), int(count));
    const int newline = line.indexOf('\n');
    if (newline >= 0)
        line.truncate(newline);
    line.replace("\r", "");
    if (!line.startsWith("#!"))
        return false;
    const QList<QByteArray> tokens = line.mid(2).simplified().split(' ');
    if (tokens.isEmpty())
        return false;
    QByteArray token = tokens.first();
    if (token.endsWith("/env")) {
        int next = 1;
        while (next < tokens.size() && tokens.at(next).startsWith('-'))
            ++next;
        if (next >= tokens.size())
            return false;
        token = tokens.at(next);
    }
    QString name = QString::fromLocal8Bit(token);
    name = name.mid(name.lastIndexOf(QLatin1Char('/')) + 1).toLower();
    static const QSet<QString> exact = {
        QStringLiteral("sh"), QStringLiteral("bash"), QStringLiteral("zsh"),
        QStringLiteral("fish"), QStringLiteral("dash"), QStringLiteral("ksh"),
        QStringLiteral("ksh93"), QStringLiteral("mksh"), QStringLiteral("csh"),
        QStringLiteral("tcsh"), QStringLiteral("python"), QStringLiteral("python2"),
        QStringLiteral("python3"), QStringLiteral("lua"), QStringLiteral("luajit"),
        QStringLiteral("perl"), QStringLiteral("ruby"), QStringLiteral("node"),
        QStringLiteral("nodejs"), QStringLiteral("deno"), QStringLiteral("bun"),
        QStringLiteral("php"), QStringLiteral("awk"), QStringLiteral("gawk"),
        QStringLiteral("mawk"), QStringLiteral("nawk"), QStringLiteral("tclsh"),
        QStringLiteral("wish"), QStringLiteral("expect"), QStringLiteral("pwsh")
    };
    if (exact.contains(name))
        return true;
    static const char *prefixes[] = {
        "python", "lua", "perl", "ruby", "php", "node", "bash", "zsh", "fish"
    };
    for (const char *prefix : prefixes) {
        if (name.startsWith(QLatin1String(prefix)))
            return true;
    }
    return false;
}

QString permissionsFromMode(quint32 mode, bool isDir, bool isSymlink)
{
    QString out;
    out.reserve(10);
    out += isSymlink ? QLatin1Char('l') : isDir ? QLatin1Char('d') : QLatin1Char('-');
    const std::pair<quint32, char> bits[] = {
        {0400, 'r'}, {0200, 'w'}, {0100, 'x'},
        {0040, 'r'}, {0020, 'w'}, {0010, 'x'},
        {0004, 'r'}, {0002, 'w'}, {0001, 'x'},
    };
    for (const auto &[bit, glyph] : bits)
        out += (mode & bit) != 0 ? QLatin1Char(glyph) : QLatin1Char('-');
    return out;
}

bool hiddenPath(const QString &relative)
{
    const QStringList parts = relative.split(QLatin1Char('/'), Qt::SkipEmptyParts);
    for (const QString &part : parts) {
        if (part.startsWith(QLatin1Char('.')))
            return true;
    }
    return false;
}

namespace {

// One level deep: a folder is a repository only when its own direct child is
// a `.git` folder. A parent repository never marks a plain child folder.
bool directGitFolderAt(int parentFd, const QByteArray &rawName)
{
    if (rawName.isEmpty() || rawName == "." || rawName == "..")
        return false;
    QByteArray dotgit = rawName;
    dotgit += QByteArrayLiteral("/.git");
    FileStat gitStat;
    return statAt(parentFd, dotgit.constData(), true, &gitStat, nullptr)
        && gitStat.isDir();
}

bool directGitFolderPath(const QByteArray &path)
{
    if (path.isEmpty())
        return false;
    FileStat gitStat;
    return statPath(joinRawPath(path, QByteArrayLiteral(".git")), true, &gitStat, nullptr)
        && gitStat.isDir();
}

bool directoryEmptyFd(int fd)
{
    DIR *dir = ::fdopendir(fd);
    if (dir == nullptr) {
        ::close(fd);
        return false;
    }
    bool empty = true;
    while (dirent *entry = ::readdir(dir)) {
        const char *name = entry->d_name;
        if (name[0] == '.' && (name[1] == '\0'
            || (name[1] == '.' && name[2] == '\0')))
            continue;
        empty = false;
        break;
    }
    ::closedir(dir);
    return empty;
}

bool directoryEmptyAt(int parentFd, const QByteArray &name)
{
    const int fd = ::openat(parentFd, name.constData(),
                            O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0)
        return false;
    return directoryEmptyFd(fd);
}

bool directoryEmptyPath(const QByteArray &path)
{
    const int fd = ::open(path.constData(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0)
        return false;
    return directoryEmptyFd(fd);
}

void populate(EntryFacts *facts, const QByteArray &path, const QByteArray &rawName,
              const FileStat &stat, bool isSymlink, bool broken,
              const QString &target, bool inspectExecutable)
{
    const auto &who = credentials();
    const QString name = displayNameText(rawName);
    facts->name = name;
    facts->path = displayPathText(path);
    facts->pathBytes = path;
    facts->size = stat.isDir() ? 0 : stat.size;
    facts->modified = stat.modifiedMs;
    facts->created = stat.createdMs;
    facts->accessed = stat.accessedMs;
    facts->inode = stat.inode;
    facts->links = stat.links;
    facts->uid = stat.uid;
    facts->gid = stat.gid;
    facts->mode = stat.mode & 07777u;
    facts->isDir = stat.isDir();
    facts->isRegular = stat.isRegular();
    facts->isGitRepo = false;
    facts->gitStatus = 0;
    facts->gitStaged = 0;
    facts->gitUnstaged = 0;
    facts->gitCounts.clear();
    facts->gitStagedCounts.clear();
    facts->gitUnstagedCounts.clear();
    facts->isEmpty = false;
    facts->isSymlink = isSymlink;
    facts->broken = broken;
    facts->hidden = rawName.startsWith('.');
    facts->permissions = permissionsFromMode(stat.mode, stat.isDir(), isSymlink);
    facts->octal = QString::number(stat.mode & 07777u, 8).rightJustified(4, QLatin1Char('0'));
    facts->owner = userName(stat.uid);
    facts->group = groupName(stat.gid);
    facts->target = target;

    // Choose owner, group or other permission bits by the real credentials,
    // mirroring access(2). Root bypasses the read/write bits.
    int shift = 0;
    if (who.uid != 0) {
        if (who.uid == stat.uid)
            shift = 6;
        else if (who.inGroup(stat.gid))
            shift = 3;
    }
    facts->executableEditable = stat.isRegular() && (who.uid == 0 || who.uid == stat.uid);
    const quint32 bits = (stat.mode >> shift) & 7u;
    if (who.uid == 0) {
        facts->readable = true;
        facts->writable = true;
        facts->executable = stat.isDir() || (stat.mode & 0111u) != 0;
    } else {
        facts->readable = (bits & 4u) != 0;
        facts->writable = (bits & 2u) != 0;
        facts->executable = (bits & 1u) != 0;
    }

    if (stat.isDir()) {
        facts->mime = QStringLiteral("inode/directory");
        facts->kind = QStringLiteral("folder");
        facts->typeLabel = QStringLiteral("Folder");
    } else {
        const MimeFacts &mime = mimeFactsFor(rawName);
        facts->mime = mime.name;
        facts->kind = mime.kind;
        facts->typeLabel = mime.label;
        // A device node is not a regular file even though it has no useful
        // mime type; the QML side paints it with the device colour.
        if (stat.isCharDevice() || stat.isBlockDevice()) {
            facts->kind = QStringLiteral("device");
            facts->typeLabel = QStringLiteral("Device");
        } else if (inspectExecutable && facts->executable && stat.isRegular()) {
            // A replacement FIFO must not stall Browse. Verify the opened
            // object before attributing an ELF header or shebang to this row.
            unsigned char head[256] = {};
            const int fd = ::open(path.constData(), O_RDONLY | O_CLOEXEC | O_NONBLOCK);
            ssize_t readBytes = -1;
            if (fd >= 0) {
                FileStat opened;
                if (statFd(fd, &opened, nullptr) && opened.isRegular()
                    && opened.device == stat.device && opened.inode == stat.inode)
                    readBytes = ::read(fd, head, sizeof(head));
                ::close(fd);
            }
            if (readBytes >= 4 && head[0] == 0x7f && head[1] == 'E'
                && head[2] == 'L' && head[3] == 'F') {
                facts->kind = QStringLiteral("binary");
                facts->typeLabel = QStringLiteral("Executable");
            } else if (readBytes > 2 && shebangUsesScriptInterpreter(head, readBytes)) {
                facts->kind = QStringLiteral("script");
                facts->typeLabel = QStringLiteral("Script");
            }
        }
    }
}

} // namespace

void describeStaged(int fd, const QByteArray &source, const QString &name,
                    const QString &path, const FileStat &stat, EntryFacts *facts)
{
    const QString target = stat.isSymlink() && !source.isEmpty()
        ? readLinkAt(fd, source.constData(), nullptr) : QString();
    populate(facts, path.toUtf8(), name.toUtf8(), stat, stat.isSymlink(), false, target, false);
    if (!stat.isRegular() || stat.size == 0)
        return;

    // Sample a prefix without moving the writer's file offset or sending
    // file contents to the window. Never follow a staged link or read a FIFO.
    const int input = source.isEmpty() ? fd
        : ::openat(fd, source.constData(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (input < 0)
        return;
    char head[4096];
    ssize_t count;
    do {
        count = ::pread(input, head, sizeof(head), 0);
    } while (count < 0 && errno == EINTR);
    if (!source.isEmpty())
        ::close(input);
    if (count <= 0)
        return;

    const auto mime = mimeDatabase().mimeTypeForData(QByteArray::fromRawData(head, count));
    if (mime.isDefault() || (mime.name() == QLatin1String("text/plain")
                             && facts->mime != QLatin1String("application/octet-stream")))
        return;
    facts->mime = mime.name();
    facts->kind = kindOfName(false, name, mime);
    facts->typeLabel = typeLabelOfName(false, name, mime);
}

bool describeAt(int parentFd, const QByteArray &parentPath, const QByteArray &name,
                EntryFacts *facts, int *error, bool inspectExecutable)
{
    FileStat link;
    if (!statAt(parentFd, name.constData(), false, &link, error))
        return false;

    const QByteArray path = joinRawPath(parentPath, name);
    bool broken = false;
    FileStat effective = link;
    QString target;
    if (link.isSymlink()) {
        int targetError = 0;
        target = readLinkAt(parentFd, name.constData(), &targetError);
        int followError = 0;
        FileStat followed;
        if (statAt(parentFd, name.constData(), true, &followed, &followError))
            effective = followed;
        else
            broken = true;
    }
    populate(facts, path, name, effective, link.isSymlink(), broken, target,
             inspectExecutable);
    facts->isGitRepo = effective.isDir() && directGitFolderAt(parentFd, name);
    facts->isEmpty = effective.isDir() && directoryEmptyAt(parentFd, name);
    return true;
}

bool describePath(const QByteArray &path, EntryFacts *facts, int *error)
{
    FileStat link;
    if (!statAt(AT_FDCWD, path.constData(), false, &link, error))
        return false;

    bool broken = false;
    FileStat effective = link;
    QString target;
    if (link.isSymlink()) {
        int targetError = 0;
        target = readLinkAt(AT_FDCWD, path.constData(), &targetError);
        int followError = 0;
        FileStat followed;
        if (statAt(AT_FDCWD, path.constData(), true, &followed, &followError))
            effective = followed;
        else
            broken = true;
    }
    populate(facts, path, nameRawPath(path), effective, link.isSymlink(), broken, target, true);
    facts->isGitRepo = effective.isDir() && directGitFolderPath(path);
    facts->isEmpty = effective.isDir() && directoryEmptyPath(path);
    return true;
}

// ------------------------------------------------------------------ encoding

void appendJsonString(QByteArray &out, const QString &text)
{
    const QByteArray utf8 = text.toUtf8();
    static const char hex[] = "0123456789abcdef";
    out += '"';
    const char *run = utf8.constData();
    const char *end = run + utf8.size();
    for (const char *at = run; at != end; ++at) {
        const auto byte = static_cast<unsigned char>(*at);
        if (byte >= 0x20 && byte != '"' && byte != '\\')
            continue;
        out.append(run, at - run);
        run = at + 1;
        switch (byte) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            const char escaped[] = {'\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 0xF]};
            out.append(escaped, sizeof(escaped));
        }
    }
    out.append(run, end - run);
    out += '"';
}

namespace {

template<typename Number>
void appendNumber(QByteArray &out, Number value)
{
    char buffer[32];
    const auto result = std::to_chars(buffer, buffer + sizeof(buffer), value);
    out.append(buffer, result.ptr - buffer);
}

} // namespace

void appendEntryBody(QByteArray &out, const EntryFacts &facts)
{
    out += "\"name\":";
    appendJsonString(out, facts.name);
    out += ",\"path\":";
    appendJsonString(out, facts.path);
    // Remote entries have no local raw path bytes and therefore no local
    // path key; the display URI is their identity.
    if (!facts.pathBytes.isEmpty()) {
        out += ",\"pathKey\":";
        appendJsonString(out, QString::fromLatin1(pathKeyOf(facts.pathBytes)));
    }
    out += ",\"isDir\":";
    out += facts.isDir ? "true" : "false";
    out += ",\"isSymlink\":";
    out += facts.isSymlink ? "true" : "false";
    out += ",\"isRegular\":";
    out += facts.isRegular ? "true" : "false";
    out += ",\"broken\":";
    out += facts.broken ? "true" : "false";
    out += ",\"size\":";
    appendNumber(out, facts.size);
    out += ",\"modified\":";
    appendNumber(out, facts.modified);
    out += ",\"hidden\":";
    out += facts.hidden ? "true" : "false";
    out += ",\"mime\":";
    appendJsonString(out, facts.mime);
    out += ",\"kind\":";
    appendJsonString(out, facts.kind);
    out += ",\"typeLabel\":";
    appendJsonString(out, facts.typeLabel);
    out += ",\"permissions\":";
    appendJsonString(out, facts.permissions);
    out += ",\"octal\":";
    appendJsonString(out, facts.octal);
    out += ",\"owner\":";
    appendJsonString(out, facts.owner);
    out += ",\"group\":";
    appendJsonString(out, facts.group);
    out += ",\"uid\":";
    appendNumber(out, facts.uid);
    out += ",\"gid\":";
    appendNumber(out, facts.gid);
    out += ",\"created\":";
    appendNumber(out, facts.created);
    out += ",\"mode\":";
    appendNumber(out, facts.mode);
    out += ",\"readable\":";
    out += facts.readable ? "true" : "false";
    out += ",\"writable\":";
    out += facts.writable ? "true" : "false";
    out += ",\"executable\":";
    out += facts.executable ? "true" : "false";
    out += ",\"executableEditable\":";
    out += facts.executableEditable ? "true" : "false";
    out += ",\"target\":";
    appendJsonString(out, facts.target);
    out += ",\"isGitRepo\":";
    out += facts.isGitRepo ? "true" : "false";
    out += ",\"gitStatus\":";
    appendNumber(out, facts.gitStatus);
    out += ",\"gitStaged\":";
    appendNumber(out, facts.gitStaged);
    out += ",\"gitUnstaged\":";
    appendNumber(out, facts.gitUnstaged);
    if (!facts.gitCounts.isEmpty()) {
        out += ",\"gitCounts\":";
        appendJsonString(out, facts.gitCounts);
    }
    if (!facts.gitStagedCounts.isEmpty()) {
        out += ",\"gitStagedCounts\":";
        appendJsonString(out, facts.gitStagedCounts);
    }
    if (!facts.gitUnstagedCounts.isEmpty()) {
        out += ",\"gitUnstagedCounts\":";
        appendJsonString(out, facts.gitUnstagedCounts);
    }
    out += ",\"isEmpty\":";
    out += facts.isEmpty ? "true" : "false";
}

void appendEntry(QByteArray &out, const EntryFacts &facts)
{
    out += '{';
    appendEntryBody(out, facts);
    out += '}';
}
