#include "service.h"
#include "linediff.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMetaObject>
#include <QRunnable>
#include <QSaveFile>
#include <QThreadPool>

#include <sys/stat.h>

#if defined(__GLIBC__)
#include <malloc.h>
// Return freed heap top pages to the OS after a large transient (a diff
// over tens of megabytes, a dropped large document). Called only on
// those bounded paths, never per edit: glibc keeps freed arenas by
// default, which otherwise shows up as permanent RSS growth.
void releaseRetiredHeap()
{
    malloc_trim(0);
}
#else
void releaseRetiredHeap() {}
#endif

#include <cerrno>
#include <chrono>
#include <climits>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <unistd.h>

namespace {

constexpr qint64 BlobLimit = qint64(1) << 30;
constexpr qint64 FileReadLimit = qint64(1) << 30;
constexpr int MaxRangeUnits = 1024 * 1024;
constexpr int TypingMergeMs = 600;

bool cleanPath(const QString &raw, QString *out)
{
    if (raw.isEmpty() || raw.contains(QChar::Null) || !raw.startsWith(QLatin1Char('/')))
        return false;
    const QString path = QDir::cleanPath(raw);
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')))
        return false;
    *out = path;
    return true;
}

// Durable replace for the journal: private temp from creation, fsync,
// rename inside one directory, then fsync the directory.
bool writeJournal(const QString &path, const QByteArray &data, QString *error)
{
    const QString directory = QFileInfo(path).absolutePath();
    if (!QDir(directory).exists()) {
        *error = QStringLiteral("The history directory does not exist.");
        return false;
    }
    QByteArray name = QFile::encodeName(path) + ".tmp.XXXXXX";
    const int fd = ::mkstemp(name.data());
    if (fd < 0) {
        *error = QStringLiteral("Could not create the history file: %1")
                     .arg(QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    bool ok = true;
    qint64 written = 0;
    while (written < data.size()) {
        const ssize_t count = ::write(fd, data.constData() + written, size_t(data.size() - written));
        if (count < 0) {
            if (errno == EINTR)
                continue;
            ok = false;
            break;
        }
        written += count;
    }
    if (ok && ::fsync(fd) != 0)
        ok = false;
    if (::close(fd) != 0)
        ok = false;
    if (ok && ::rename(name.constData(), QFile::encodeName(path).constData()) != 0)
        ok = false;
    if (!ok) {
        *error = QStringLiteral("Could not write the history file: %1")
                     .arg(QString::fromLocal8Bit(std::strerror(errno)));
        ::unlink(name.constData());
        return false;
    }
    const int parent = ::open(QFile::encodeName(directory).constData(), O_RDONLY | O_CLOEXEC);
    if (parent >= 0) {
        ::fsync(parent);
        ::close(parent);
    }
    return true;
}

qint64 nowMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

QString md5HexOfBlocks(const QVector<QString> &blocks)
{
    // Streaming digest: feed the hash block by block (holding a trailing
    // high surrogate back for its pair) instead of materializing the
    // whole UTF-8 document first.
    QCryptographicHash hash(QCryptographicHash::Md5);
    QString pending;
    for (const QString &block : blocks) {
        QString part = pending + block;
        pending.clear();
        if (!part.isEmpty() && QChar::isHighSurrogate(part.back().unicode())) {
            pending = part.back();
            part.chop(1);
        }
        hash.addData(part.toUtf8());
    }
    if (!pending.isEmpty())
        hash.addData(pending.toUtf8());
    return QString::fromLatin1(hash.result().toHex());
}


struct ReadOutcome {
    bool ok = false;
    QString error;
    QVector<QString> blocks;
    qint64 bytes = 0;
    QString md5;
    Service::FileIdentity identity;
    Service::FileFormat format;
};

bool validUtf8Bytes(const QByteArray &bytes, qsizetype start)
{
    qsizetype i = start;
    while (i < bytes.size()) {
        const quint8 c = quint8(bytes.at(i));
        if (c < 0x80) {
            ++i;
            continue;
        }
        int extra = 0;
        quint32 cp = 0;
        quint32 minCp = 0;
        if ((c & 0xE0) == 0xC0) {
            extra = 1;
            cp = c & 0x1F;
            minCp = 0x80;
        } else if ((c & 0xF0) == 0xE0) {
            extra = 2;
            cp = c & 0x0F;
            minCp = 0x800;
        } else if ((c & 0xF8) == 0xF0) {
            extra = 3;
            cp = c & 0x07;
            minCp = 0x10000;
        } else {
            return false;
        }
        if (i + extra >= bytes.size())
            return false;
        for (int k = 1; k <= extra; ++k) {
            const quint8 cont = quint8(bytes.at(i + k));
            if ((cont & 0xC0) != 0x80)
                return false;
            cp = (cp << 6) | (cont & 0x3F);
        }
        if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
            return false;
        i += extra + 1;
    }
    return true;
}



void normalizeLoadedText(QString *text)
{
    // Fast path (the overwhelmingly common LF file): nothing to do
    // beyond a possible BOM strip, which shares the buffer.
    if (!text->contains(QLatin1Char('\r'))) {
        if (text->startsWith(QChar(0xFEFF)))
            *text = text->sliced(1);
        return;
    }
    if (text->startsWith(QChar(0xFEFF)))
        *text = text->sliced(1);
    text->replace(QStringLiteral("\r\n"), QStringLiteral("\n"));
    text->replace(QLatin1Char('\r'), QLatin1Char('\n'));
}

void analyzeEndings(const QString &text, Service::FileFormat *format)
{
    // Uniform files need no per-line record: the save writer falls back
    // to the dominant style. Only mixed files record every separator.
    format->endings.clear();
    const int start = (!text.isEmpty() && text.at(0) == QChar(0xFEFF)) ? 1 : 0;
    const qsizetype crCount = text.count(QLatin1Char('\r'));
    const qsizetype lfTotal = text.count(QLatin1Char('\n'));
    if (crCount == 0) {
        format->dominantNewline = QStringLiteral("\n");
        format->mixedNewlines = false;
        format->tracked = true;
        return;
    }
    qsizetype crlf = 0;
    qsizetype loneCr = 0;
    QString firstStyle;
    for (qsizetype at = text.indexOf(QLatin1Char('\r'), start); at >= 0;
         at = text.indexOf(QLatin1Char('\r'), at + 1)) {
        if (at + 1 < text.size() && text.at(at + 1) == QLatin1Char('\n')) {
            ++crlf;
            if (firstStyle.isEmpty())
                firstStyle = QStringLiteral("\r\n");
        } else {
            ++loneCr;
            if (firstStyle.isEmpty())
                firstStyle = QStringLiteral("\r");
        }
    }
    const qsizetype loneLf = lfTotal - crlf;
    const int styles = (loneLf > 0) + (crlf > 0) + (loneCr > 0);
    format->mixedNewlines = styles > 1;
    qsizetype best = loneLf;
    QString dominant = QStringLiteral("\n");
    if (crlf > best) {
        best = crlf;
        dominant = QStringLiteral("\r\n");
    }
    if (loneCr > best) {
        best = loneCr;
        dominant = QStringLiteral("\r");
    }
    if (styles > 1 && !firstStyle.isEmpty()) {
        const qsizetype firstCount = firstStyle == QLatin1String("\n") ? loneLf
            : firstStyle == QLatin1String("\r\n") ? crlf : loneCr;
        if (firstCount == best)
            dominant = firstStyle;
    }
    format->dominantNewline = dominant;
    format->tracked = true;
    if (!format->mixedNewlines)
        return;
    // Mixed: record every separator in order (the slow path, taken only
    // for genuinely mixed files).
    for (int i = start, step = 1; i < text.size(); i += step) {
        step = 1;
        const QChar ch = text.at(i);
        if (ch == QLatin1Char('\r') && i + 1 < text.size()
            && text.at(i + 1) == QLatin1Char('\n')) {
            format->endings.append(QStringLiteral("\r\n"));
            step = 2;
        } else if (ch == QLatin1Char('\r')) {
            format->endings.append(QStringLiteral("\r"));
        } else if (ch == QLatin1Char('\n')) {
            format->endings.append(QStringLiteral("\n"));
        }
    }
}

ReadOutcome readWholeFile(const QString &path)
{
    ReadOutcome outcome;
    outcome.identity = Service::statIdentity(path);
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        outcome.error = file.errorString();
        return outcome;
    }
    if (file.size() > FileReadLimit) {
        outcome.error = QStringLiteral("The file is too large to open.");
        return outcome;
    }
    const QByteArray bytes = file.readAll();
    if (file.error() != QFileDevice::NoError) {
        outcome.error = file.errorString();
        return outcome;
    }
    Service::FileFormat format;
    QString decoded;
    const auto startsWithBytes = [&bytes](qsizetype at, const char *prefix, qsizetype n) {
        return bytes.size() >= at + n && std::memcmp(bytes.constData() + at, prefix, size_t(n)) == 0;
    };
    if (startsWithBytes(0, "\xFF\xFE\x00\x00", 4)) {
        format.encoding = QStringLiteral("utf-32le");
        format.bom = true;
        format.valid = false;
        decoded = QString::fromUtf8(bytes);
    } else if (startsWithBytes(0, "\xFF\xFE", 2) || startsWithBytes(0, "\xFE\xFF", 2)) {
        const bool le = startsWithBytes(0, "\xFF\xFE", 2);
        format.encoding = le ? QStringLiteral("utf-16le") : QStringLiteral("utf-16be");
        format.bom = true;
        QVector<char16_t> units;
        units.reserve(size_t((bytes.size() - 2) / 2));
        for (qsizetype at = 2; at + 1 < bytes.size(); at += 2) {
            const quint8 a = quint8(bytes.at(at));
            const quint8 b = quint8(bytes.at(at + 1));
            units.append(char16_t(le ? (a | (b << 8)) : ((a << 8) | b)));
        }
        format.valid = (bytes.size() - 2) % 2 == 0;
        for (qsizetype i = 0, step = 1; format.valid && i < units.size(); i += step) {
            step = 1;
            const char16_t u = units.at(i);
            if (QChar::isHighSurrogate(u)) {
                if (i + 1 >= units.size() || !QChar::isLowSurrogate(units.at(i + 1)))
                    format.valid = false;
                else
                    step = 2;
            } else if (QChar::isLowSurrogate(u)) {
                format.valid = false;
            }
        }
        decoded = QString::fromUtf16(units.constData(), qsizetype(units.size()));
    } else if (startsWithBytes(0, "\xEF\xBB\xBF", 3)) {
        format.bom = true;
        format.valid = validUtf8Bytes(bytes, 3);
        decoded = QString::fromUtf8(bytes.sliced(3));
    } else {
        format.valid = validUtf8Bytes(bytes, 0);
        decoded = QString::fromUtf8(bytes);
    }
    analyzeEndings(decoded, &format);
    normalizeLoadedText(&decoded);
    Document doc;
    doc.beginBulk();
    for (qsizetype at = 0; at < decoded.size(); at += 131072)
        doc.appendChunk(decoded.sliced(at, std::min<qsizetype>(131072, decoded.size() - at)));
    doc.endBulk();
    outcome.format = format;
    outcome.blocks = doc.blockTexts();
    outcome.bytes = doc.utf8Bytes();
    outcome.md5 = doc.digest();
    outcome.ok = true;
    return outcome;
}

struct SaveOutcome {
    bool ok = false;
    bool external = false;
    QString error;
    qint64 bytes = 0;
    QString md5;
    Service::FileIdentity identity;
    Service::FileIdentity observed;
};

// Write the snapshot atomically in the document's own on-disk format:
// BOM and encoding as opened, each line terminated by its recorded
// newline spelling (the dominant style for lines without one). When
// `verifyBaseline` is valid, the target is re-statted immediately
// before the rename commits: an external change landing in that sliver
// still wins or loses by rename order, but the window is the time it
// takes to issue one rename syscall.
SaveOutcome writeSnapshotFile(const QString &path, const QVector<QString> &blocks,
                              const Service::FileIdentity &verifyBaseline, bool verify,
                              const Service::FileFormat &format)
{
    SaveOutcome outcome;
    QSaveFile file(path);
    file.setDirectWriteFallback(false);
    if (!file.open(QIODevice::WriteOnly)) {
        outcome.error = file.errorString();
        return outcome;
    }
    const bool utf16 = format.encoding.startsWith(QStringLiteral("utf-16"));
    const bool be = format.encoding == QLatin1String("utf-16be");
    qint64 total = 0;
    QString pending;
    // UTF-8 encoding carries a trailing high surrogate into the
    // next chunk (`pending`) instead of splitting a pair across
    // a chunk boundary into replacement characters.
    const auto encode = [&](const QString &text, QByteArray *out) {
        if (utf16) {
            out->reserve(text.size() * 2);
            for (const QChar ch : text) {
                const quint16 u = ch.unicode();
                if (be) {
                    out->append(char(u >> 8));
                    out->append(char(u & 0xFF));
                } else {
                    out->append(char(u & 0xFF));
                    out->append(char(u >> 8));
                }
            }
            return;
        }
        QString part = pending + text;
        pending.clear();
        if (!part.isEmpty() && QChar::isHighSurrogate(part.back().unicode())) {
            pending = part.back();
            part.chop(1);
        }
        *out += part.toUtf8();
    };
    const auto writeEncoded = [&](const QString &text) -> bool {
        QByteArray bytes;
        encode(text, &bytes);
        total += bytes.size();
        return file.write(bytes) == bytes.size();
    };
    if (format.bom) {
        QByteArray bom;
        if (utf16) {
            bom.append(char(be ? 0xFE : 0xFF));
            bom.append(char(be ? 0xFF : 0xFE));
        } else {
            bom = QByteArray("\xEF\xBB\xBF", 3);
        }
        total += bom.size();
        if (file.write(bom) != bom.size()) {
            outcome.error = file.errorString();
            file.cancelWriting();
            return outcome;
        }
    }
    // Endings replay per line index from the format recorded at
    // open, falling back to the dominant spelling for lines the
    // recording never reached.
    QString line;
    int lineIndex = 0;
    const auto flushLine = [&](const QString &ending) {
        return writeEncoded(line + ending);
    };
    bool ok = true;
    for (const QString &block : blocks) {
        int from = 0;
        while (true) {
            const int at = block.indexOf(QLatin1Char('\n'), from);
            if (at < 0)
                break;
            line += block.sliced(from, at - from);
            const QString ending = lineIndex < int(format.endings.size())
                ? format.endings.at(lineIndex)
                : format.dominantNewline;
            if (!flushLine(ending)) {
                ok = false;
                break;
            }
            line.clear();
            ++lineIndex;
            from = at + 1;
        }
        if (!ok)
            break;
        line += block.sliced(from);
    }
    if (ok)
        ok = writeEncoded(line);
    if (ok && !pending.isEmpty()) {
        const QByteArray bytes = pending.toUtf8();
        total += bytes.size();
        ok = file.write(bytes) == bytes.size();
    }
    if (!ok) {
        outcome.error = file.errorString();
        file.cancelWriting();
        return outcome;
    }
    if (verify) {
        const Service::FileIdentity now = Service::statIdentity(path);
        outcome.observed = now;
        if (now != verifyBaseline) {
            outcome.external = true;
            outcome.error = QStringLiteral("The file changed on disk.");
            file.cancelWriting();
            return outcome;
        }
    }
    if (!file.commit()) {
        outcome.error = file.errorString();
        return outcome;
    }
    outcome.bytes = total;
    outcome.identity = Service::statIdentity(path);
    outcome.ok = true;
    return outcome;
}

} // namespace

// --------------------------------------------------------------------- Blob

QString Service::Blob::hexDigest() const
{
    return md5HexOfBlocks(doc.blockTexts());
}

// ------------------------------------------------------------------ Service

Service::Service()
{
    _analysis.setMaxThreadCount(2);
    _writes.setMaxThreadCount(1);
    _autoTimer = new QTimer(QCoreApplication::instance());
    _autoTimer->setInterval(_autoSaveMs);
    QObject::connect(_autoTimer, &QTimer::timeout, QCoreApplication::instance(),
                     [this] { autoSaveTick(); });
    _watcher = new QFileSystemWatcher(QCoreApplication::instance());
    const auto onPathEvent = [this](const QString &) {
        const QStringList ids = _docs.keys();
        for (const QString &id : ids)
            checkExternal(id, false);
    };
    QObject::connect(_watcher, &QFileSystemWatcher::fileChanged, QCoreApplication::instance(),
                     onPathEvent);
    QObject::connect(_watcher, &QFileSystemWatcher::directoryChanged, QCoreApplication::instance(),
                     onPathEvent);
}

Service::~Service()
{
    if (_autoTimer)
        _autoTimer->stop();
    _writes.waitForDone();
    _analysis.waitForDone();
}

bool Service::busy()
{
    if (_writesPending > 0)
        return true;
    for (const DocState &doc : _docs) {
        if (isDirty(doc))
            return true;
    }
    return false;
}

Service::FileIdentity Service::statIdentity(const QString &path)
{
    FileIdentity identity;
    struct stat st;
    if (::stat(path.toUtf8().constData(), &st) != 0)
        return identity;
    identity.valid = true;
    identity.device = quint64(st.st_dev);
    identity.inode = quint64(st.st_ino);
    identity.mtimeSec = qint64(st.st_mtime);
    identity.mtimeNsec = qint64(st.st_mtim.tv_nsec);
    identity.size = qint64(st.st_size);
    return identity;
}

vb::ipc::Reply Service::_defer(QThreadPool &pool, const QJsonValue &id,
                                 std::function<DeferredResult()> work,
                                 std::function<std::optional<vb::ipc::Reply>(bool, const vb::ipc::Reply &)> after)
{
    const bool isWrite = &pool == &_writes;
    if (isWrite)
        ++_writesPending;
    pool.start(QRunnable::create(
        [this, id, isWrite, work = std::move(work), after = std::move(after)]() mutable {
            DeferredResult result = work();
            QMetaObject::invokeMethod(
                QCoreApplication::instance(),
                [this, id, isWrite, result = std::move(result), after = std::move(after)]() mutable {
                    std::optional<vb::ipc::Reply> replaced;
                    if (after)
                        replaced = after(result.ok, result.reply);
                    if (isWrite)
                        --_writesPending;
                    _finishDeferred(id, replaced ? *replaced : result.reply);
                },
                Qt::QueuedConnection);
        }));
    return {};
}

void Service::_finishDeferred(const QJsonValue &id, const vb::ipc::Reply &reply)
{
    if (_shutdownPending && _writesPending == 0) {
        _shutdown = true;
        if (_respond)
            _respond(_shutdownId, vb::ipc::Reply::ok({}));
        if (_eofPending && _drained)
            _drained();
        return;
    }
    if (_eofPending && _writesPending == 0) {
        if (_drained)
            _drained();
        return;
    }
    if (id.isDouble() || id.isString()) {
        if (_respond && !_shutdown)
            _respond(id, reply);
    }
}

void Service::requestEof()
{
    _eofPending = true;
    if (_writesPending == 0 && _drained)
        _drained();
}

QString Service::docId(const QJsonObject &request, bool *ok)
{
    const QString id = request.value(QStringLiteral("doc")).toString();
    *ok = !id.isEmpty() && id.size() <= 128;
    return id;
}

bool Service::intField(const QJsonObject &request, const char *key, int *out)
{
    const QJsonValue value = request.value(QLatin1String(key));
    if (!value.isDouble())
        return false;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > double(INT_MAX)
        || std::floor(number) < number)
        return false;
    *out = int(number);
    return true;
}

bool Service::qintField(const QJsonObject &request, const char *key, qint64 *out)
{
    const QJsonValue value = request.value(QLatin1String(key));
    if (!value.isDouble())
        return false;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > 9007199254740991.0
        || std::floor(number) < number)
        return false;
    *out = qint64(number);
    return true;
}

QJsonObject Service::statsObject(const DocumentStats &stats)
{
    return {
        {QStringLiteral("lines"), double(stats.lines)},
        {QStringLiteral("words"), double(stats.words)},
        {QStringLiteral("bytes"), double(stats.bytes)},
        {QStringLiteral("longestLine"), stats.longestLine},
        {QStringLiteral("columns"), stats.columns},
        {QStringLiteral("tabs"), stats.tabs},
    };
}

QJsonObject Service::stateMeta(const DocState &doc)
{
    return {
        {QStringLiteral("seq"), double(doc.seq)},
        {QStringLiteral("dirty"), doc.stateId != doc.savedStateId},
        {QStringLiteral("canUndo"), !doc.undo.isEmpty()},
        {QStringLiteral("canRedo"), !doc.redo.isEmpty()},
        {QStringLiteral("undoDepth"), doc.undo.size()},
        {QStringLiteral("redoDepth"), doc.redo.size()},
        {QStringLiteral("length"), doc.doc.length()},
        {QStringLiteral("lines"), doc.doc.lineCount()},
        {QStringLiteral("bytes"), double(doc.doc.utf8Bytes())},
        {QStringLiteral("conflict"), doc.conflict},
        {QStringLiteral("externalDiverged"), doc.externalDiverged},
        {QStringLiteral("encoding"), doc.format.encoding},
        {QStringLiteral("bom"), doc.format.bom},
        {QStringLiteral("newline"), doc.format.dominantNewline},
        {QStringLiteral("formatValid"), doc.format.valid},
        {QStringLiteral("mixedNewlines"), doc.format.mixedNewlines},
    };
}

QJsonArray Service::changesJson(const QVector<history::Edit> &edits)
{
    QJsonArray out;
    for (const history::Edit &edit : edits)
        out.append(QJsonArray{edit.offset, int(edit.removed.size()), edit.inserted});
    return out;
}

QJsonObject Service::vimProjection(const VimState &vim)
{
    return {
        {QStringLiteral("mode"), VimEngine::modeName(vim.mode)},
        {QStringLiteral("cursor"), vim.cursor},
        {QStringLiteral("anchor"), vim.anchor},
        {QStringLiteral("count"), vim.count},
        {QStringLiteral("operator"), vim.op},
        {QStringLiteral("opCount"), vim.opCount},
        {QStringLiteral("pending"), vim.pending},
        {QStringLiteral("pendingArg"), vim.pendingArg},
        {QStringLiteral("desiredColumn"), vim.desiredColumn},
        {QStringLiteral("registerName"), vim.registerName},
        {QStringLiteral("register"), vim.registerText},
        {QStringLiteral("registerLinewise"), vim.registerLinewise},
        {QStringLiteral("command"), vim.command},
        {QStringLiteral("commandCursor"), vim.commandCursor},
        {QStringLiteral("commandPrefix"), vim.commandPrefix},
        {QStringLiteral("lastSearch"), vim.lastSearch},
        {QStringLiteral("lastSearchDirection"), vim.lastSearchDirection},
        {QStringLiteral("highlightSearch"), vim.highlightSearch},
        {QStringLiteral("replace"), vim.replace},
        {QStringLiteral("yankSerial"), vim.yankSerial},
        {QStringLiteral("message"), vim.message},
    };
}

Service::DocState *Service::findDoc(const QString &id)
{
    auto it = _docs.find(id);
    return it == _docs.end() ? nullptr : &it.value();
}

Service::Snapshot Service::snapshotOf(const DocState &doc) const
{
    Snapshot snapshot;
    snapshot.blocks = doc.doc.blockTexts();
    snapshot.bytes = doc.doc.utf8Bytes();
    snapshot.seq = doc.seq;
    snapshot.textVersion = doc.textVersion;
    snapshot.stateId = doc.stateId;
    return snapshot;
}

void Service::breakGroup(DocState *doc)
{
    doc->groupOpen = false;
    doc->lastEditMs = 0;
}

void Service::reconcileEndings(DocState *doc, int firstLine, int linesBefore, int linesAfter)
{
    if (!doc->format.tracked || doc->format.endings.isEmpty())
        return;
    auto &endings = doc->format.endings;
    const int delta = linesAfter - linesBefore;
    const int at = std::clamp(firstLine, 0, std::max(0, linesAfter - 1));
    if (delta > 0) {
        const QString aff = at < int(endings.size()) ? endings.at(at)
                                                     : doc->format.dominantNewline;
        for (int i = 0; i < delta; ++i)
            endings.insert(at, aff);
    } else if (delta < 0) {
        const int from = std::min(at, int(endings.size()));
        const int to = std::min(int(endings.size()), from - delta);
        endings.erase(endings.begin() + from, endings.begin() + to);
    }
    const int wanted = std::max(0, linesAfter - 1);
    while (int(endings.size()) > wanted)
        endings.removeLast();
    while (int(endings.size()) < wanted)
        endings.append(doc->format.dominantNewline);
}

void Service::spliceTracked(DocState *doc, int start, int end, const QString &text)
{
    const int linesBefore = doc->doc.lineCount();
    const int firstLine = doc->doc.lineForOffset(start) - 1;
    doc->doc.splice(start, end, text);
    reconcileEndings(doc, firstLine, linesBefore, doc->doc.lineCount());
}

bool Service::applyTransaction(DocState *doc, const QVector<history::Edit> &editsIn,
                               int cursorBefore, int cursorAfter, bool standalone,
                               bool vimSession)
{
    QVector<history::Edit> edits;
    for (const history::Edit &edit : editsIn) {
        if (edit.removed != edit.inserted)
            edits.append(edit);
    }
    if (edits.isEmpty())
        return false;

    const qint64 beforeState = doc->stateId;
    const qint64 afterState = doc->nextStateId++;
    doc->stateId = afterState;

    const qint64 now = nowMs();
    bool merged = false;
    bool cancelled = false;
    if (!standalone && !doc->undo.isEmpty()) {
        history::Transaction last = doc->undo.last();
        bool typing = false;
        if (last.cursorAfter == cursorBefore && doc->lastEditMs > 0
            && now - doc->lastEditMs < TypingMergeMs && edits.size() == 1
            && !last.edits.isEmpty()) {
            const history::Edit &prior = last.edits.last();
            const history::Edit &edit = edits.first();
            typing = (prior.removed.isEmpty() && edit.removed.isEmpty()
                          && edit.offset == prior.offset + int(prior.inserted.size())
                          && prior.inserted.size() == 1 && prior.inserted != QLatin1String("\n")
                          && edit.inserted.size() == 1 && edit.inserted != QLatin1String("\n"))
                || (prior.inserted.isEmpty() && edit.inserted.isEmpty()
                    && edit.removed.size() == 1
                    && (edit.offset == prior.offset || edit.offset + 1 == prior.offset));
        }
        if (typing || doc->groupOpen) {
            history::appendMerge(&last, edits.first(), cursorAfter);
            if (edits.size() > 1) {
                for (int i = 1; i < edits.size(); ++i)
                    history::appendMerge(&last, edits.at(i), cursorAfter);
            }
            cancelled = last.edits.isEmpty();
            last.afterState = afterState;
            if (cancelled)
                doc->undo.removeLast();
            else
                doc->undo.last() = last;
            merged = true;
        }
    }
    if (!merged) {
        history::Transaction tx;
        tx.cursorBefore = cursorBefore;
        tx.cursorAfter = cursorAfter;
        tx.edits = edits;
        tx.beforeState = beforeState;
        tx.afterState = afterState;
        doc->undo.append(tx);
    }
    doc->undo = history::trim(doc->undo, _undoLimit, history::MemoryBudget);
    doc->redo.clear();
    doc->lastEditMs = (standalone || cancelled || doc->undo.isEmpty()) ? 0 : now;
    doc->groupOpen = !standalone && !cancelled && !doc->undo.isEmpty() && vimSession;
    doc->historyChanged = true;
    doc->historyVersion += 1;
    doc->textVersion += 1;
    return true;
}

void Service::afterMutation(DocState *doc)
{
    if (!isDirty(*doc) && doc->historyChanged) {
        const QString fingerprint = savedFingerprint(*doc);
        if (const auto entry = history::checkpoint(doc->path, fingerprint, doc->undo, doc->redo)) {
            upsertJournal(*entry);
            doc->historyChanged = false;
            scheduleJournalPersist();
        } else if (!doc->path.isEmpty()) {
            removeJournalPath(doc->path);
            doc->historyChanged = false;
        }
    }
}

QString Service::savedFingerprint(const DocState &doc)
{
    return md5HexOfBlocks(doc.savedBlocks);
}

void Service::loadJournalOnce()
{
    if (_journalLoaded)
        return;
    _journalLoaded = true;
    _journal.clear();
    if (_journalPath.isEmpty())
        return;
    QFile file(_journalPath);
    if (!file.open(QIODevice::ReadOnly) || file.size() > history::DiskLimit)
        return;
    const history::ParsedJournal parsed = history::parse(QString::fromUtf8(file.readAll()));
    _journal = parsed.entries;
    _positions = parsed.positions;
}

void Service::removeJournalPath(const QString &path)
{
    if (path.isEmpty())
        return;
    const int before = int(_journal.size());
    _journal.erase(std::remove_if(_journal.begin(), _journal.end(),
                                    [&path](const history::JournalEntry &e) { return e.path == path; }),
                   _journal.end());
    if (int(_journal.size()) != before) {
        _journalChanged = true;
        scheduleJournalPersist();
    }
}

void Service::upsertJournal(const history::JournalEntry &entry)
{
    loadJournalOnce();
    _journal.erase(std::remove_if(_journal.begin(), _journal.end(),
                                    [&entry](const history::JournalEntry &e) { return e.path == entry.path; }),
                   _journal.end());
    _journal.prepend(entry);
    _journalChanged = true;
}

void Service::emitJournalPending()
{
    if (_events)
        _events({{QStringLiteral("event"), QStringLiteral("journal")},
                 {QStringLiteral("pending"), _journalWriting}});
}

void Service::startJournalJob(const QJsonValue &id)
{
    loadJournalOnce();
    const QString payload = history::serialize(_journal, _positions);
    _journalChanged = false;
    _journalWriting = true;
    emitJournalPending();
    const QString path = _journalPath;
    const QByteArray data = payload.toUtf8();
    _defer(_writes, id,
           [path, data]() -> DeferredResult {
               QString error;
               if (!writeJournal(path, data, &error))
                   return {false, vb::ipc::Reply::fail(QStringLiteral("write-failed"), error)};
               return {true, vb::ipc::Reply::ok({{QStringLiteral("bytes"), data.size()}})};
           },
           [this](bool, const vb::ipc::Reply &) {
               _journalWriting = false;
               emitJournalPending();
               if (_journalQueued && _journalChanged) {
                   _journalQueued = false;
                   startJournalJob(QJsonValue());
               }
               return std::nullopt;
           });
}

void Service::scheduleJournalPersist()
{
    if (_journalPath.isEmpty())
        return;
    loadJournalOnce();
    if (!_journalChanged)
        return;
    if (_journalWriting) {
        _journalQueued = true;
        return;
    }
    startJournalJob(QJsonValue());
}

vb::ipc::Reply Service::_persistJournalNow(const QJsonValue &id)
{
    if (_journalPath.isEmpty())
        return vb::ipc::Reply::ok({});
    loadJournalOnce();
    if (!_journalChanged && !_journalWriting)
        return vb::ipc::Reply::ok({});
    const QString payload = history::serialize(_journal, _positions);
    _journalChanged = false;
    _journalWriting = true;
    emitJournalPending();
    const QString path = _journalPath;
    const QByteArray data = payload.toUtf8();
    return _defer(_writes, id,
                  [path, data]() -> DeferredResult {
                      QString error;
                      if (!writeJournal(path, data, &error))
                          return {false, vb::ipc::Reply::fail(QStringLiteral("write-failed"), error)};
                      return {true, vb::ipc::Reply::ok({{QStringLiteral("bytes"), data.size()}})};
                  },
                  [this](bool, const vb::ipc::Reply &) {
                      _journalWriting = false;
                      emitJournalPending();
                      if (_journalQueued && _journalChanged) {
                          _journalQueued = false;
                          startJournalJob(QJsonValue());
                      }
                      return std::nullopt;
                  });
}

void Service::restoreJournal(DocState *doc, const QString &fingerprint)
{
    loadJournalOnce();
    if (doc->path.isEmpty())
        return;
    const auto it = std::find_if(_journal.begin(), _journal.end(),
                                 [doc](const history::JournalEntry &e) { return e.path == doc->path; });
    if (it == _journal.end())
        return;
    if (it->fingerprint != fingerprint) {
        removeJournalPath(doc->path);
        return;
    }
    const auto sliceFromEnd = [](const QVector<history::Transaction> &stack, int limit) {
        return stack.size() > limit ? stack.sliced(stack.size() - limit) : stack;
    };
    doc->undo = sliceFromEnd(it->undo, _undoLimit);
    doc->redo = sliceFromEnd(it->redo, _undoLimit);
    qint64 current = doc->stateId;
    for (int i = int(doc->undo.size()) - 1; i >= 0; --i) {
        doc->undo[i].afterState = current;
        doc->undo[i].beforeState = doc->nextStateId++;
        current = doc->undo[i].beforeState;
    }
    current = doc->stateId;
    for (int i = int(doc->redo.size()) - 1; i >= 0; --i) {
        doc->redo[i].beforeState = current;
        doc->redo[i].afterState = doc->nextStateId++;
        current = doc->redo[i].afterState;
    }
    if (it != _journal.begin()) {
        history::JournalEntry entry = *it;
        _journal.erase(it);
        _journal.prepend(entry);
        _journalChanged = true;
    }
    doc->historyChanged = false;
}

void Service::refreshWatches()
{
    if (!_watcher)
        return;
    _watcher->removePaths(_watcher->files());
    _watcher->removePaths(_watcher->directories());
    for (const DocState &doc : _docs) {
        if (doc.path.isEmpty())
            continue;
        _watcher->addPath(doc.path);
        _watcher->addPath(QFileInfo(doc.path).absolutePath());
    }
}

void Service::enterConflict(DocState *doc, const QString &id, const FileIdentity &identity)
{
    if (doc->conflict && doc->conflictIdentity == identity)
        return;
    doc->conflict = true;
    doc->conflictIdentity = identity;
    if (_events)
        _events({{QStringLiteral("event"), QStringLiteral("conflict")},
                 {QStringLiteral("doc"), id},
                 {QStringLiteral("path"), doc->path},
                 {QStringLiteral("dirty"), isDirty(*doc)}});
}

void Service::checkExternal(const QString &docId, bool /*fromSave*/)
{
    DocState *doc = findDoc(docId);
    if (!doc || doc->path.isEmpty() || !doc->identity.valid)
        return;
    if (doc->saveInFlight) {
        doc->watchDeferred = true;
        return;
    }
    const FileIdentity now = statIdentity(doc->path);
    if (now == doc->identity) {
        doc->watchDeferred = false;
        return;
    }
    doc->watchDeferred = false;
    enterConflict(doc, docId, now);
}

void Service::autoSaveTick()
{
    if (!_autoSave)
        return;
    const QStringList ids = _docs.keys();
    for (const QString &id : ids) {
        DocState *doc = findDoc(id);
        if (!doc || doc->path.isEmpty() || doc->saveInFlight || doc->conflict
            || doc->externalDiverged || !doc->format.valid)
            continue;
        if (!isDirty(*doc))
            continue;
        beginSaveInternal(id, doc->path, false, QJsonValue(), true);
    }
}

void Service::finishSaveSuccess(const QString &id, const QString &path, const Snapshot &snapshot,
                                const QVector<history::Transaction> &undo,
                                const QVector<history::Transaction> &redo,
                                const QString &fingerprint, qint64 historyVersion,
                                const FileIdentity &identity, const FileFormat &format)
{
    DocState *doc = findDoc(id);
    if (!doc)
        return;
    doc->savedBlocks = snapshot.blocks;
    doc->savedBytes = snapshot.bytes;
    doc->savedStateId = snapshot.stateId;
    doc->path = path;
    doc->identity = identity;
    doc->format.encoding = format.encoding;
    doc->format.bom = format.bom;
    doc->format.valid = format.valid;
    doc->conflict = false;
    doc->externalDiverged = false;
    doc->conflictIdentity = FileIdentity{};
    refreshWatches();
    if (!path.isEmpty()) {
        if (const auto entry = history::checkpoint(path, fingerprint, undo, redo)) {
            upsertJournal(*entry);
            scheduleJournalPersist();
        } else {
            removeJournalPath(path);
        }
    }
    doc->historyChanged = doc->historyVersion != historyVersion;
    if (!isDirty(*doc) && doc->historyChanged)
        afterMutation(doc);
    if (doc->watchDeferred) {
        doc->watchDeferred = false;
        checkExternal(id, true);
    }
}

vb::ipc::Reply Service::beginSaveInternal(const QString &docId, const QString &target, bool force,
                                          const QJsonValue &id, bool automatic)
{
    DocState *doc = findDoc(docId);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"), QStringLiteral("Unknown document."));
    QString path;
    if (!cleanPath(target, &path))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The save path must be absolute."));
    if (automatic && (doc->externalDiverged || !doc->format.valid))
        return vb::ipc::Reply::ok({{QStringLiteral("skipped"), true}});
    if (!doc->format.valid && !force && path == doc->path)
        return vb::ipc::Reply::fail(QStringLiteral("unsupported-encoding"),
                                     QStringLiteral("This file is not stored as valid UTF-8 text; "
                                                    "saving it here would change its encoding."));
    FileFormat effectiveFormat = doc->format;
    if (!doc->format.valid) {
        // A forced save (Save As / explicit overwrite) writes a UTF-8
        // copy with the document's own newline spellings preserved.
        effectiveFormat.encoding = QStringLiteral("utf-8");
        effectiveFormat.bom = false;
        effectiveFormat.valid = true;
    }
    if (!automatic && doc->conflict && !force) {
        enterConflict(doc, docId, doc->conflictIdentity);
        return vb::ipc::Reply::fail(QStringLiteral("external-modification"),
                                     QStringLiteral("The file changed on disk."));
    }
    const Snapshot snapshot = snapshotOf(*doc);
    const FileFormat saveFormat = effectiveFormat;
    const FileIdentity baseline = doc->identity;
    const QString baselinePath = doc->path;
    const bool verify = !force && baseline.valid && path == baselinePath;
    const QVector<history::Transaction> undo = doc->undo;
    const QVector<history::Transaction> redo = doc->redo;
    const qint64 capturedHistoryVersion = doc->historyVersion;
    doc->saveInFlight = true;
    auto outcome = std::make_shared<SaveOutcome>();
    return _defer(_writes, id,
                  [path, blocks = snapshot.blocks, baseline, verify, outcome, saveFormat]() -> DeferredResult {
                      *outcome = writeSnapshotFile(path, blocks, baseline, verify, saveFormat);
                      if (outcome->ok) {
                          Document temp;
                          temp.beginBulk();
                          temp.setBlocks(blocks);
                          temp.endBulk();
                          outcome->md5 = temp.digest();
                      }
                      if (outcome->external) {
                          return {false, vb::ipc::Reply::fail(
                                              QStringLiteral("external-modification"),
                                              QStringLiteral("The file changed on disk."))};
                      }
                      if (!outcome->ok) {
                          return {false, vb::ipc::Reply::fail(QStringLiteral("write-failed"),
                                                              outcome->error)};
                      }
                      return {true, vb::ipc::Reply::ok({{QStringLiteral("path"), path},
                                                        {QStringLiteral("bytes"), double(outcome->bytes)}})};
                  },
                  [this, docId, path, snapshot, undo, redo, capturedHistoryVersion, outcome,
                   automatic, saveFormat](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      DocState *doc = findDoc(docId);
                      if (!doc)
                          return std::nullopt;
                      doc->saveInFlight = false;
                      if (ok) {
                          finishSaveSuccess(docId, path, snapshot, undo, redo, outcome->md5,
                                            capturedHistoryVersion, outcome->identity, saveFormat);
                          QJsonObject out = stateMeta(*doc);
                          out.insert(QStringLiteral("path"), path);
                          out.insert(QStringLiteral("bytes"), double(outcome->bytes));
                          return vb::ipc::Reply::ok(out);
                      } else if (outcome->external) {
                          enterConflict(doc, docId, outcome->observed.valid ? outcome->observed
                                                                             : statIdentity(path));
                      } else if (automatic && _events) {
                          _events({{QStringLiteral("event"), QStringLiteral("saveError")},
                                   {QStringLiteral("doc"), docId},
                                   {QStringLiteral("message"), outcome->error}});
                      }
                      if (doc->watchDeferred && ok) {
                          doc->watchDeferred = false;
                          checkExternal(docId, true);
                      }
                      return std::nullopt;
                  });
}

Service::HistorySteps Service::doHistorySteps(DocState *doc, int count, bool towardsRedo)
{
    HistorySteps steps;
    breakGroup(doc);
    const int wanted = std::max(1, count);
    for (int i = 0; i < wanted; ++i) {
        QVector<history::Transaction> &from = towardsRedo ? doc->redo : doc->undo;
        QVector<history::Transaction> &to = towardsRedo ? doc->undo : doc->redo;
        if (from.isEmpty())
            break;
        const history::Transaction tx = from.last();
        const auto plan = history::replay(
            tx, towardsRedo, doc->doc.length(),
            [doc](int a, int b) { return doc->doc.slice(a, b); });
        if (!plan) {
            steps.invalid = true;
            break;
        }
        const QString removed = doc->doc.slice(plan->start, plan->end);
        spliceTracked(doc, plan->start, plan->end, plan->inserted);
        steps.changes.append({plan->start, removed, plan->inserted});
        from.removeLast();
        to.append(tx);
        doc->stateId = towardsRedo ? tx.afterState : tx.beforeState;
        steps.cursor = towardsRedo ? tx.cursorAfter : tx.cursorBefore;
        doc->textVersion += 1;
        steps.applied += 1;
    }
    if (steps.invalid) {
        doc->undo.clear();
        doc->redo.clear();
        doc->historyChanged = true;
        doc->historyVersion += 1;
        removeJournalPath(doc->path);
    } else if (steps.applied > 0) {
        doc->historyChanged = true;
        doc->historyVersion += 1;
    }
    return steps;
}

QPair<int, std::shared_ptr<std::atomic<bool>>> Service::beginJob(const QString &docId, const char *kind)
{
    JobSlot &slot = _jobSlots[docId + QLatin1Char('|') + QLatin1String(kind)];
    slot.cancel->store(true, std::memory_order_relaxed);
    slot.cancel = std::make_shared<std::atomic<bool>>(false);
    const int gen = slot.generation->fetch_add(1, std::memory_order_relaxed) + 1;
    return {gen, slot.cancel};
}

vb::ipc::Reply Service::handle(const QJsonObject &request)
{
    const QString command = request.value(QStringLiteral("cmd")).toString();
    if (command == QLatin1String("ping"))
        return _ping(request);
    if (command == QLatin1String("shutdown")) {
        if (_writesPending > 0) {
            _shutdownPending = true;
            _shutdownId = request.value(QStringLiteral("id"));
            return {};
        }
        _shutdown = true;
        return vb::ipc::Reply::ok({});
    }
    if (command == QLatin1String("setHistoryPath"))
        return _setHistoryPath(request);
    if (command == QLatin1String("setUndoLimit"))
        return _setUndoLimit(request);
    if (command == QLatin1String("setAutoSave"))
        return _setAutoSave(request);
    if (command == QLatin1String("createDoc"))
        return _createDoc(request);
    if (command == QLatin1String("open"))
        return _open(request);
    if (command == QLatin1String("blobBegin"))
        return _blobBegin(request);
    if (command == QLatin1String("blobChunk"))
        return _blobChunk(request);
    if (command == QLatin1String("blobEnd"))
        return _blobEnd(request);
    if (command == QLatin1String("edit"))
        return _edit(request);
    if (command == QLatin1String("vimKey"))
        return _vimKey(request);
    if (command == QLatin1String("vimPaste"))
        return _vimPaste(request);
    if (command == QLatin1String("vimGet"))
        return _vimGet(request);
    if (command == QLatin1String("vimSetEnabled"))
        return _vimGet(request);
    if (command == QLatin1String("undo"))
        return _historyStep(request, false);
    if (command == QLatin1String("redo"))
        return _historyStep(request, true);
    if (command == QLatin1String("replaceAll"))
        return _replaceAll(request);
    if (command == QLatin1String("analyse"))
        return _analyse(request);
    if (command == QLatin1String("stats"))
        return _stats(request);
    if (command == QLatin1String("findAll"))
        return _findAll(request);
    if (command == QLatin1String("getRange"))
        return _getRange(request);
    if (command == QLatin1String("save"))
        return _save(request);
    if (command == QLatin1String("flushHistory"))
        return _flushHistory(request);
    if (command == QLatin1String("conflictResolve"))
        return _conflictResolve(request);
    if (command == QLatin1String("setPosition"))
        return _setPosition(request);
    if (command == QLatin1String("drop"))
        return _drop(request);
    return vb::ipc::Reply::fail(QStringLiteral("unknown-command"),
                                QStringLiteral("Unknown command: %1").arg(command));
}

vb::ipc::Reply Service::_ping(const QJsonObject &)
{
    return vb::ipc::Reply::ok({
        {QStringLiteral("protocol"), 2},
        {QStringLiteral("version"), QStringLiteral("2.0")},
        {QStringLiteral("busy"), busy()},
    });
}

vb::ipc::Reply Service::_setHistoryPath(const QJsonObject &request)
{
    QString path;
    if (!cleanPath(request.value(QStringLiteral("path")).toString(), &path))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The history path must be absolute."));
    if (path != _journalPath) {
        _journalPath = path;
        _journal.clear();
        _journalLoaded = false;
        _journalChanged = false;
    }
    return vb::ipc::Reply::ok({});
}

vb::ipc::Reply Service::_setUndoLimit(const QJsonObject &request)
{
    int limit = 0;
    if (!intField(request, "limit", &limit))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Invalid undo limit."));
    _undoLimit = std::clamp(limit, 1, 500);
    for (DocState &doc : _docs) {
        doc.undo = history::trim(doc.undo, _undoLimit, history::MemoryBudget);
        doc.redo = history::trim(doc.redo, _undoLimit, history::MemoryBudget);
    }
    QJsonObject result{{QStringLiteral("limit"), _undoLimit}};
    bool ok = false;
    const QString id = docId(request, &ok);
    if (ok) {
        if (DocState *doc = findDoc(id))
            result = stateMeta(*doc);
    }
    return vb::ipc::Reply::ok(result);
}

vb::ipc::Reply Service::_setAutoSave(const QJsonObject &request)
{
    const QJsonValue enabled = request.value(QStringLiteral("enabled"));
    if (!enabled.isBool())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("enabled must be a boolean."));
    _autoSave = enabled.toBool();
    int interval = 0;
    if (intField(request, "intervalMs", &interval) && interval >= 250 && interval <= 60000) {
        _autoSaveMs = interval;
        _autoTimer->setInterval(_autoSaveMs);
    }
    if (_autoSave)
        _autoTimer->start();
    else
        _autoTimer->stop();
    return vb::ipc::Reply::ok({{QStringLiteral("enabled"), _autoSave},
                               {QStringLiteral("intervalMs"), _autoSaveMs}});
}

vb::ipc::Reply Service::_createDoc(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    if (DocState *existing = findDoc(id))
        return vb::ipc::Reply::ok(stateMeta(*existing));
    DocState fresh;
    fresh.savedStateId = 0;
    fresh.vim = VimEngine::initialState(0);
    QString path;
    if (cleanPath(request.value(QStringLiteral("path")).toString(), &path))
        fresh.path = path;
    _docs.insert(id, std::move(fresh));
    refreshWatches();
    DocState &doc = _docs[id];
    return vb::ipc::Reply::ok(stateMeta(doc));
}

vb::ipc::Reply Service::_open(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    QString path;
    if (!cleanPath(request.value(QStringLiteral("path")).toString(), &path))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The file path must be absolute."));
    auto outcome = std::make_shared<ReadOutcome>();
    return _defer(_analysis, request.value(QStringLiteral("id")),
                  [path, outcome]() -> DeferredResult {
                      *outcome = readWholeFile(path);
                      if (!outcome->ok)
                          return {false, vb::ipc::Reply::fail(QStringLiteral("read-failed"),
                                                              outcome->error)};
                      return {true, vb::ipc::Reply::ok({})};
                  },
                  [this, id, path, outcome](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      if (!ok)
                          return std::nullopt;
                      DocState fresh;
                      fresh.doc.setBlocks(outcome->blocks);
                      fresh.savedBlocks = outcome->blocks;
                      fresh.savedBytes = outcome->bytes;
                      fresh.stateId = 0;
                      fresh.savedStateId = 0;
                      fresh.nextStateId = 1;
                      fresh.path = path;
                      fresh.identity = outcome->identity;
                      fresh.format = outcome->format;
                      fresh.vim = VimEngine::initialState(0);
                      DocState *doc = &_docs.insert(id, std::move(fresh)).value();
                      restoreJournal(doc, outcome->md5);
                      const int restoredCursor = applyRestoredPosition(doc, outcome->md5);
                      if (outcome->bytes > 8 * 1024 * 1024)
                          releaseRetiredHeap();
                      refreshWatches();
                      QJsonObject out = stateMeta(*doc);
                      out.insert(QStringLiteral("cursor"), restoredCursor);
                      return vb::ipc::Reply::ok(out);
                  });
}

vb::ipc::Reply Service::_blobBegin(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    const QString kind = request.value(QStringLiteral("kind")).toString();
    if (kind != QLatin1String("text") && kind != QLatin1String("saved"))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Unknown blob kind."));
    int length = 0;
    if (!intField(request, "length", &length) || qint64(length) > BlobLimit)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Invalid document length."));
    DocState &state = _docs[id];
    Blob &blob = kind == QLatin1String("text") ? state.loadText : state.loadSaved;
    blob.doc.clear();
    blob.doc.beginBulk();
    blob.expected = length;
    blob.active = true;
    blob.path = request.value(QStringLiteral("path")).toString();
    blob.fmtEncoding = request.value(QStringLiteral("encoding")).toString();
    blob.fmtNewline = request.value(QStringLiteral("newline")).toString();
    blob.fmtBom = request.value(QStringLiteral("bom")).toBool(false);
    return vb::ipc::Reply::ok({{QStringLiteral("length"), length}});
}

vb::ipc::Reply Service::_blobChunk(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    const QString kind = request.value(QStringLiteral("kind")).toString();
    const QJsonValue text = request.value(QStringLiteral("text"));
    if (!text.isString())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A blob chunk carries text."));
    auto it = _docs.find(id);
    if (it == _docs.end())
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    Blob &blob = kind == QLatin1String("saved") ? it->loadSaved : it->loadText;
    if (!blob.active)
        return vb::ipc::Reply::fail(QStringLiteral("no-blob"),
                                     QStringLiteral("No blob is open."));
    const QString chunk = text.toString();
    if (blob.expected >= 0 && qint64(blob.doc.length()) + chunk.size() > blob.expected)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The document is longer than declared."));
    blob.doc.appendChunk(chunk);
    return vb::ipc::Reply::ok({{QStringLiteral("length"), blob.doc.length()}});
}

vb::ipc::Reply Service::_blobEnd(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    const QString kind = request.value(QStringLiteral("kind")).toString();
    auto it = _docs.find(id);
    if (it == _docs.end())
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    Blob &blob = kind == QLatin1String("saved") ? it->loadSaved : it->loadText;
    if (!blob.active)
        return vb::ipc::Reply::fail(QStringLiteral("no-blob"),
                                     QStringLiteral("No blob is open."));
    blob.active = false;
    blob.doc.endBulk();
    if (blob.expected >= 0 && blob.doc.length() != blob.expected)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The document is shorter than declared."));
    const QString hash = blob.hexDigest();
    DocState &doc = it.value();
    QJsonObject result;
    if (kind == QLatin1String("saved")) {
        doc.savedBlocks = blob.doc.blockTexts();
        doc.savedBytes = blob.doc.utf8Bytes();
        int restoredCursor = 0;
        if (doc.pendingJournalRestore) {
            doc.pendingJournalRestore = false;
            doc.savedStateId = hash == doc.doc.digest() ? doc.stateId : -1;
            restoreJournal(&doc, hash);
            restoredCursor = applyRestoredPosition(&doc, hash);
        } else {
            doc.savedStateId = doc.savedBytes == doc.doc.utf8Bytes()
                    && md5HexOfBlocks(doc.savedBlocks) == doc.doc.digest()
                ? doc.stateId : -1;
        }
        result = stateMeta(doc);
        result.insert(QStringLiteral("cursor"), restoredCursor);
        result.insert(QStringLiteral("savedHash"), hash);
        return vb::ipc::Reply::ok(result);
    }
    // Text blob: replace the whole document (load / reseed).
    const bool clean = request.value(QStringLiteral("clean")).toBool(false);
    DocState fresh;
    fresh.doc = std::move(blob.doc);
    fresh.path = blob.path;
    fresh.identity = statIdentity(blob.path);
    if (!blob.fmtEncoding.isEmpty())
        fresh.format.encoding = blob.fmtEncoding;
    if (!blob.fmtNewline.isEmpty())
        fresh.format.dominantNewline = blob.fmtNewline;
    fresh.format.bom = blob.fmtBom;
    fresh.vim = VimEngine::initialState(0);
    fresh.stateId = 0;
    fresh.nextStateId = 1;
    if (clean) {
        fresh.savedBlocks = fresh.doc.blockTexts();
        fresh.savedBytes = fresh.doc.utf8Bytes();
        fresh.savedStateId = 0;
    } else {
        fresh.savedStateId = -1;
        fresh.pendingJournalRestore = true;
    }
    DocState *installed = &_docs.insert(id, std::move(fresh)).value();
    int restoredCursor = 0;
    if (clean) {
        restoreJournal(installed, hash);
        restoredCursor = applyRestoredPosition(installed, hash);
    }
    refreshWatches();
    result = stateMeta(*installed);
    result.insert(QStringLiteral("cursor"), restoredCursor);
    result.insert(QStringLiteral("hash"), hash);
    return vb::ipc::Reply::ok(result);
}

vb::ipc::Reply Service::_edit(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    int start = 0;
    int end = 0;
    qint64 baseSeq = -1;
    if (!intField(request, "start", &start) || !intField(request, "end", &end) || end < start
        || !qintField(request, "baseSeq", &baseSeq))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Invalid edit fields."));
    const QJsonValue insertedValue = request.value(QStringLiteral("text"));
    const QJsonValue removedValue = request.value(QStringLiteral("removed"));
    if (!insertedValue.isString() || !removedValue.isString())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("An edit carries text."));
    if (end > doc->doc.length())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The edit range is outside the document."));
    const auto splitsPair = [doc](int offset) {
        return offset > 0 && offset < doc->doc.length()
            && QChar::isLowSurrogate(doc->doc.unitAt(offset).unicode())
            && QChar::isHighSurrogate(doc->doc.unitAt(offset - 1).unicode());
    };
    if (splitsPair(start) || splitsPair(end))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The edit range splits a character."));
    const QString inserted = insertedValue.toString();
    const QString removed = removedValue.toString();
    QJsonObject result = stateMeta(*doc);
    const bool stale = baseSeq != doc->seq || doc->doc.slice(start, end) != removed;
    if (stale) {
        result.insert(QStringLiteral("stale"), true);
        return vb::ipc::Reply::ok(result);
    }
    int cursorBefore = start;
    int cursorAfter = start + int(inserted.size());
    intField(request, "cursorBefore", &cursorBefore);
    intField(request, "cursorAfter", &cursorAfter);
    const bool standalone = request.value(QStringLiteral("standalone")).toBool(false);
    spliceTracked(doc, start, end, inserted);
    const bool vimSession = doc->vimActive && doc->vim.mode == VimState::Mode::Insert;
    applyTransaction(doc, {{start, removed, inserted}}, cursorBefore, cursorAfter,
                     standalone, vimSession);
    doc->seq += 1;
    afterMutation(doc);
    result = stateMeta(*doc);
    result.insert(QStringLiteral("cursor"), std::clamp(cursorAfter, 0, doc->doc.length()));
    return vb::ipc::Reply::ok(result);
}

vb::ipc::Reply Service::_vimKey(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QString key = request.value(QStringLiteral("key")).toString();
    if (key.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A vim key is required."));
    VimEngine engine(doc->doc, doc->vim);
    int cursor = 0;
    if (intField(request, "cursor", &cursor))
        engine.syncCursor(cursor);
    int viewTop = 0;
    int viewBottom = 0;
    if (intField(request, "viewTopLine", &viewTop) && viewTop >= 1)
        doc->vim.viewTopLine = viewTop;
    if (intField(request, "viewBottomLine", &viewBottom) && viewBottom >= 1)
        doc->vim.viewBottomLine = viewBottom;

    const VimState::Mode beforeMode = doc->vim.mode;
    const int yankBefore = doc->vim.yankSerial;
    const int preCursor = doc->vim.cursor;
    const int linesBefore = doc->doc.lineCount();
    const int preCursorLine = doc->doc.lineForOffset(preCursor) - 1;
    const VimResult result = engine.press(key);
    reconcileEndings(doc, preCursorLine, linesBefore, doc->doc.lineCount());
    const VimState::Mode afterMode = doc->vim.mode;
    if (beforeMode != afterMode || beforeMode == VimState::Mode::Normal)
        breakGroup(doc);

    QVector<history::Edit> changes = result.edits;
    int cursorAfter = result.cursor;
    bool consumed = false;
    if (result.action && (result.action->type == QLatin1String("undo")
                          || result.action->type == QLatin1String("redo"))) {
        const bool towardsRedo = result.action->type == QLatin1String("redo");
        HistorySteps steps = doHistorySteps(doc, result.action->count, towardsRedo);
        changes.append(steps.changes);
        cursorAfter = steps.applied > 0 ? steps.cursor : result.cursor;
        consumed = true;
    } else if (!result.edits.isEmpty()) {
        const bool recorded = applyTransaction(doc, result.edits, preCursor, result.cursor,
                                               true, false);
        if (recorded && beforeMode != VimState::Mode::Insert
            && afterMode == VimState::Mode::Insert)
            doc->groupOpen = !doc->undo.isEmpty();
    }
    doc->seq += 1;
    afterMutation(doc);

    QJsonObject out = stateMeta(*doc);
    out.insert(QStringLiteral("changes"), changesJson(changes));
    out.insert(QStringLiteral("cursor"), std::clamp(cursorAfter, 0, doc->doc.length()));
    out.insert(QStringLiteral("selectionStart"), result.selectionStart);
    out.insert(QStringLiteral("selectionEnd"), result.selectionEnd);
    out.insert(QStringLiteral("linewise"), result.linewise);
    out.insert(QStringLiteral("edited"), result.edited);
    out.insert(QStringLiteral("vim"), vimProjection(doc->vim));
    if (doc->vim.yankSerial != yankBefore && !doc->vim.clipboard.isEmpty())
        out.insert(QStringLiteral("clipboard"), doc->vim.clipboard);
    if (result.action && !consumed) {
        QJsonObject action{{QStringLiteral("type"), result.action->type}};
        if (result.action->type == QLatin1String("saveAs")
            || result.action->type == QLatin1String("open"))
            action.insert(QStringLiteral("path"), result.action->path);
        if (result.action->type == QLatin1String("quit"))
            action.insert(QStringLiteral("force"), result.action->force);
        if (result.action->type == QLatin1String("option")) {
            action.insert(QStringLiteral("name"), result.action->name);
            action.insert(QStringLiteral("value"), QJsonValue::fromVariant(result.action->value));
        }
        out.insert(QStringLiteral("action"), action);
    }
    return vb::ipc::Reply::ok(out);
}

vb::ipc::Reply Service::_vimPaste(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QJsonValue textValue = request.value(QStringLiteral("text"));
    if (!textValue.isString())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Paste carries text."));
    VimEngine engine(doc->doc, doc->vim);
    int cursor = 0;
    if (intField(request, "cursor", &cursor))
        engine.syncCursor(cursor);
    const VimState::Mode beforeMode = doc->vim.mode;
    const int preCursor = doc->vim.cursor;
    const int linesBefore = doc->doc.lineCount();
    const int preCursorLine = doc->doc.lineForOffset(preCursor) - 1;
    const VimResult result = engine.pasteSystemText(textValue.toString());
    reconcileEndings(doc, preCursorLine, linesBefore, doc->doc.lineCount());
    if (!result.edits.isEmpty())
        applyTransaction(doc, result.edits, preCursor, result.cursor,
                         beforeMode != VimState::Mode::Insert,
                         beforeMode == VimState::Mode::Insert);
    doc->seq += 1;
    afterMutation(doc);
    QJsonObject out = stateMeta(*doc);
    out.insert(QStringLiteral("changes"), changesJson(result.edits));
    out.insert(QStringLiteral("cursor"), result.cursor);
    out.insert(QStringLiteral("selectionStart"), result.selectionStart);
    out.insert(QStringLiteral("selectionEnd"), result.selectionEnd);
    out.insert(QStringLiteral("vim"), vimProjection(doc->vim));
    return vb::ipc::Reply::ok(out);
}

vb::ipc::Reply Service::_vimGet(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QString command = request.value(QStringLiteral("cmd")).toString();
    int cursor = 0;
    const bool hasCursor = intField(request, "cursor", &cursor);
    if (command == QLatin1String("vimSetEnabled")) {
        const bool enabled = request.value(QStringLiteral("enabled")).toBool(false);
        doc->vimActive = enabled;
        doc->vim = VimEngine::initialState(hasCursor ? cursor : doc->vim.cursor);
        breakGroup(doc);
    } else if (hasCursor) {
        VimEngine engine(doc->doc, doc->vim);
        engine.syncCursor(cursor);
    }
    QJsonObject out = stateMeta(*doc);
    out.insert(QStringLiteral("vim"), vimProjection(doc->vim));
    out.insert(QStringLiteral("vimActive"), doc->vimActive);
    out.insert(QStringLiteral("cursor"), doc->vim.cursor);
    return vb::ipc::Reply::ok(out);
}

vb::ipc::Reply Service::_historyStep(const QJsonObject &request, bool towardsRedo)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    int count = 1;
    intField(request, "count", &count);
    HistorySteps steps = doHistorySteps(doc, count, towardsRedo);
    doc->seq += 1;
    afterMutation(doc);
    QJsonObject out = stateMeta(*doc);
    out.insert(QStringLiteral("changes"), changesJson(steps.changes));
    out.insert(QStringLiteral("cursor"), steps.cursor);
    out.insert(QStringLiteral("invalid"), steps.invalid);
    out.insert(QStringLiteral("applied"), steps.applied);
    if (steps.invalid)
        out.insert(QStringLiteral("message"),
                   QStringLiteral("Undo history no longer matches this file and was cleared"));
    return vb::ipc::Reply::ok(out);
}

vb::ipc::Reply Service::_replaceAll(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QString query = request.value(QStringLiteral("query")).toString();
    const QString replacement = request.value(QStringLiteral("replacement")).toString();
    const bool matchCase = request.value(QStringLiteral("matchCase")).toBool(false);
    int cursorBefore = doc->vim.cursor;
    intField(request, "cursor", &cursorBefore);
    const Snapshot snapshot = snapshotOf(*doc);
    doc->seq += 1; // reserve the mutation slot; the scan runs on the snapshot
    const auto job = beginJob(id, "replaceAll");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|replaceAll");
    struct Outcome {
        int count = 0;
        int spanStart = -1;
        int spanEnd = 0;
        QString joined;
        bool cancelled = false;
    };
    auto outcome = std::make_shared<Outcome>();
    return _defer(_analysis, request.value(QStringLiteral("id")),
                  [blocks = snapshot.blocks, query, matchCase, replacement, cancel, outcome]() -> DeferredResult {
                      // Stream the replacement for the whole matched span
                      // without materializing a match per occurrence: the
                      // worker builds the joined text (bounded by the
                      // span), the event thread applies it as one splice
                      // and one undoable edit. No match-count cap: a
                      // Replace All either completes or reports stale.
                      Document temp;
                      temp.setBlocks(blocks);
                      int cursor = 0;
                      outcome->count = temp.findEach(query, matchCase,
                          [&temp, &cursor, replacement, outcome, cancel](int start, int length) {
                              if (outcome->spanStart < 0)
                                  outcome->spanStart = start;
                              outcome->joined += temp.slice(cursor, start);
                              outcome->joined += replacement;
                              cursor = start + length;
                              outcome->spanEnd = cursor;
                              return !cancel->load(std::memory_order_relaxed);
                          }, cancel.get());
                      outcome->cancelled = cancel->load(std::memory_order_relaxed);
                      if (!outcome->cancelled && outcome->count > 0)
                          outcome->joined += temp.slice(cursor, outcome->spanEnd);
                      return {true, vb::ipc::Reply::ok({})};
                  },
                  [this, id, slotKey, gen, snapshot, replacement, cursorBefore, outcome](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      DocState *doc = findDoc(id);
                      const auto staleReply = [this, doc, cursorBefore](const QJsonObject &extra) {
                          QJsonObject out = doc ? stateMeta(*doc) : QJsonObject{};
                          out.insert(QStringLiteral("count"), 0);
                          out.insert(QStringLiteral("stale"), true);
                          out.insert(QStringLiteral("changes"), QJsonArray{});
                          out.insert(QStringLiteral("cursor"), cursorBefore);
                          for (auto it = extra.begin(); it != extra.end(); ++it)
                              out.insert(it.key(), it.value());
                          return vb::ipc::Reply::ok(out);
                      };
                      if (!doc || !ok)
                          return std::nullopt;
                      const auto slot = _jobSlots.find(slotKey);
                      if (slot == _jobSlots.end()
                          || slot.value().generation->load(std::memory_order_relaxed) != gen
                          || outcome->cancelled
                          || doc->textVersion != snapshot.textVersion)
                          return staleReply({});
                      QJsonObject out = stateMeta(*doc);
                      if (outcome->count == 0 || outcome->spanStart < 0) {
                          out.insert(QStringLiteral("count"), 0);
                          out.insert(QStringLiteral("stale"), false);
                          out.insert(QStringLiteral("changes"), QJsonArray{});
                          out.insert(QStringLiteral("cursor"), cursorBefore);
                          return vb::ipc::Reply::ok(out);
                      }
                      const QString removed = doc->doc.slice(outcome->spanStart, outcome->spanEnd);
                      const int cursorAfter = outcome->spanStart + int(outcome->joined.size());
                      spliceTracked(doc, outcome->spanStart, outcome->spanEnd, outcome->joined);
                      applyTransaction(doc, {{outcome->spanStart, removed, outcome->joined}},
                                       cursorBefore, cursorAfter, true, false);
                      afterMutation(doc);
                      out = stateMeta(*doc);
                      out.insert(QStringLiteral("count"), outcome->count);
                      out.insert(QStringLiteral("stale"), false);
                      out.insert(QStringLiteral("cursor"), cursorAfter);
                      if (outcome->joined.size() > 1024 * 1024) {
                          // Too large to inline in a reply line: the window
                          // fetches the range instead.
                          out.insert(QStringLiteral("needsFetch"), true);
                          out.insert(QStringLiteral("changes"), QJsonArray{});
                      } else {
                          out.insert(QStringLiteral("changes"), changesJson(
                              {{outcome->spanStart, removed, outcome->joined}}));
                      }
                      return vb::ipc::Reply::ok(out);
                  });
}

vb::ipc::Reply Service::_analyse(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const int revision = request.value(QStringLiteral("revision")).toInt(0);
    const bool wantStats = request.value(QStringLiteral("stats")).toBool(false);
    const bool wantCount = request.value(QStringLiteral("count")).toBool(false);
    const bool wantDiff = request.value(QStringLiteral("diff")).toBool(false);
    const QString format = request.value(QStringLiteral("format")).toString();
    const Snapshot live = snapshotOf(*doc);
    const QVector<QString> savedBlocks = doc->savedBlocks;
    const auto job = beginJob(id, "analyse");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|analyse");
    return _defer(_analysis, request.value(QStringLiteral("id")),
                  [live, savedBlocks, revision, wantStats, wantCount, wantDiff, format, cancel]() -> DeferredResult {
                      Document current;
                      current.beginBulk();
                      current.setBlocks(live.blocks);
                      current.endBulk();
                      QJsonObject result{{QStringLiteral("revision"), revision},
                                         {QStringLiteral("seq"), double(live.seq)}};
                      if (wantStats || wantCount) {
                          const DocumentStats stats = current.stats(cancel.get());
                          if (wantStats)
                              result.insert(QStringLiteral("stats"), statsObject(stats));
                          if (wantCount)
                              result.insert(QStringLiteral("words"), double(stats.words));
                      }
                      if (wantDiff && !cancel->load(std::memory_order_relaxed)) {
                          if (format == QLatin1String("lines")) {
                              const QVector<DiffMark> marks =
                                  lineMarksBlocks(savedBlocks, live.blocks, cancel.get());
                              QJsonArray lines;
                              for (const DiffMark mark : marks) {
                                  const char *name = markName(mark);
                                  lines.append(name[0] == '\0' ? QString() : QString::fromLatin1(name));
                              }
                              result.insert(QStringLiteral("marks"), lines);
                          } else {
                              const QVector<DiffRun> runs =
                                  diffRunsBlocks(savedBlocks, live.blocks, cancel.get());
                              QJsonArray json;
                              for (const DiffRun &run : runs)
                                  json.append(QJsonArray{run.start, run.end, run.kind});
                              result.insert(QStringLiteral("runs"), json);
                          }
                      }
                      return {true, vb::ipc::Reply::ok(result)};
                  },
                  [this, slotKey, gen, revision, live](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      if (live.bytes > 8 * 1024 * 1024)
                          releaseRetiredHeap();
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen)
                          return vb::ipc::Reply::ok({{QStringLiteral("revision"), revision},
                                                      {QStringLiteral("stale"), true}});
                      return std::nullopt;
                  });
}

vb::ipc::Reply Service::_stats(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const Snapshot live = snapshotOf(*doc);
    const auto job = beginJob(id, "stats");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|stats");
    return _defer(_analysis, request.value(QStringLiteral("id")),
                  [live, cancel]() -> DeferredResult {
                      Document current;
                      current.setBlocks(live.blocks);
                      return {true, vb::ipc::Reply::ok({
                                        {QStringLiteral("seq"), double(live.seq)},
                                        {QStringLiteral("stats"), statsObject(current.stats(cancel.get()))},
                                        {QStringLiteral("digest"), current.digest()},
                                    })};
                  },
                  [this, slotKey, gen](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen)
                          return vb::ipc::Reply::ok({{QStringLiteral("stale"), true}});
                      return std::nullopt;
                  });
}

vb::ipc::Reply Service::_findAll(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QString query = request.value(QStringLiteral("query")).toString();
    const bool matchCase = request.value(QStringLiteral("matchCase")).toBool(false);
    int limit = 10000;
    if (request.contains(QStringLiteral("limit")) && !intField(request, "limit", &limit))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Invalid match limit."));
    const int revision = request.value(QStringLiteral("revision")).toInt(0);
    const Snapshot live = snapshotOf(*doc);
    const auto job = beginJob(id, "findAll");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|findAll");
    return _defer(_analysis, request.value(QStringLiteral("id")),
                  [live, query, matchCase, limit, revision, cancel]() -> DeferredResult {
                      Document current;
                      current.setBlocks(live.blocks);
                      QJsonArray matches;
                      for (const Document::Match &match : current.findAll(query, matchCase, limit, cancel.get()))
                          matches.append(QJsonArray{match.start, match.length});
                      return {true, vb::ipc::Reply::ok({{QStringLiteral("revision"), revision},
                                                        {QStringLiteral("seq"), double(live.seq)},
                                                        {QStringLiteral("matches"), matches}})};
                  },
                  [this, slotKey, gen, revision](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen)
                          return vb::ipc::Reply::ok({{QStringLiteral("revision"), revision},
                                                      {QStringLiteral("stale"), true},
                                                      {QStringLiteral("matches"), QJsonArray{}}});
                      return std::nullopt;
                  });
}

vb::ipc::Reply Service::_getRange(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    int start = 0;
    int end = 0;
    if (!intField(request, "start", &start) || !intField(request, "end", &end))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Invalid range."));
    start = std::clamp(start, 0, doc->doc.length());
    end = std::clamp(end, start, doc->doc.length());
    if (end - start > MaxRangeUnits)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Range exceeds the fetch limit."));
    return vb::ipc::Reply::ok({
        {QStringLiteral("seq"), double(doc->seq)},
        {QStringLiteral("start"), start},
        {QStringLiteral("end"), end},
        {QStringLiteral("text"), doc->doc.slice(start, end)},
        {QStringLiteral("length"), doc->doc.length()},
    });
}

vb::ipc::Reply Service::_save(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    const QString path = request.value(QStringLiteral("path")).toString();
    const bool force = request.value(QStringLiteral("force")).toBool(false);
    return beginSaveInternal(id, path, force, request.value(QStringLiteral("id")), false);
}

vb::ipc::Reply Service::_flushHistory(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    if (!isDirty(*doc) && doc->historyChanged && !doc->path.isEmpty()) {
        if (const auto entry = history::checkpoint(doc->path, savedFingerprint(*doc),
                                                   doc->undo, doc->redo)) {
            upsertJournal(*entry);
            doc->historyChanged = false;
        }
    }
    return _persistJournalNow(request.value(QStringLiteral("id")));
}

vb::ipc::Reply Service::_conflictResolve(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return vb::ipc::Reply::fail(QStringLiteral("no-document"),
                                     QStringLiteral("Unknown document."));
    const QString action = request.value(QStringLiteral("action")).toString();
    doc->seq += 1; // the resolve is one mutation in the ordered pipeline
    if (action == QLatin1String("keep")) {
        // Keep the editor contents WITHOUT adopting the right to
        // overwrite: the external identity becomes the baseline (so the
        // watcher stays quiet about the same external contents), but
        // Auto Save stays suspended for this document until a manual
        // save or the explicit overwrite action supplies authorization.
        doc->identity = statIdentity(doc->path);
        doc->externalDiverged = doc->conflict;
        doc->conflict = false;
        doc->conflictIdentity = FileIdentity{};
        refreshWatches();
        QJsonObject out = stateMeta(*doc);
        out.insert(QStringLiteral("vim"), vimProjection(doc->vim));
        return vb::ipc::Reply::ok(out);
    }
    if (action == QLatin1String("overwrite")) {
        if (doc->path.isEmpty())
            return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                         QStringLiteral("The document has no path."));
        return beginSaveInternal(id, doc->path, true, request.value(QStringLiteral("id")), false);
    }
    if (action == QLatin1String("saveAs")) {
        const QString target = request.value(QStringLiteral("path")).toString();
        return beginSaveInternal(id, target, true, request.value(QStringLiteral("id")), false);
    }
    if (action == QLatin1String("reload")) {
        const QString path = doc->path;
        auto outcome = std::make_shared<ReadOutcome>();
        return _defer(_writes, request.value(QStringLiteral("id")),
                      [path, outcome]() -> DeferredResult {
                          *outcome = readWholeFile(path);
                          if (!outcome->ok)
                              return {false, vb::ipc::Reply::fail(QStringLiteral("read-failed"),
                                                                  outcome->error)};
                          return {true, vb::ipc::Reply::ok({})};
                      },
                      [this, id, path, outcome](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                          if (!ok)
                              return std::nullopt;
                          DocState *doc = findDoc(id);
                          if (!doc)
                              return std::nullopt;
                          doc->doc.setBlocks(outcome->blocks);
                          doc->savedBlocks = outcome->blocks;
                          doc->savedBytes = outcome->bytes;
                          doc->stateId = 0;
                          doc->savedStateId = 0;
                          doc->nextStateId = 1;
                          doc->identity = outcome->identity;
                          doc->conflict = false;
                          doc->externalDiverged = false;
                          doc->conflictIdentity = FileIdentity{};
                          doc->undo.clear();
                          doc->redo.clear();
                          doc->vim = VimEngine::initialState(0);
                          doc->textVersion += 1;
                          restoreJournal(doc, outcome->md5);
                          refreshWatches();
                          QJsonObject out = stateMeta(*doc);
                          out.insert(QStringLiteral("needsFetch"), true);
                          out.insert(QStringLiteral("cursor"), 0);
                          out.insert(QStringLiteral("vim"), vimProjection(doc->vim));
                          return vb::ipc::Reply::ok(out);
                      });
    }
    return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                 QStringLiteral("Unknown conflict action."));
}

int Service::applyRestoredPosition(DocState *doc, const QString &fingerprint)
{
    loadJournalOnce();
    const auto it = _positions.find(doc->path);
    if (it == _positions.end() || it->fingerprint != fingerprint)
        return 0;
    if (it->line < 1 || it->line > doc->doc.lineCount())
        return 0;
    const int offset = doc->doc.offsetForLine(it->line);
    doc->vim.cursor = offset;
    doc->vim.anchor = offset;
    return offset;
}

vb::ipc::Reply Service::_setPosition(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::ok({});
    DocState *doc = findDoc(id);
    int line = 0;
    if (!doc || doc->path.isEmpty() || !intField(request, "line", &line) || line < 1)
        return vb::ipc::Reply::ok({});
    const QString path = doc->path;
    const Snapshot snapshot = snapshotOf(*doc);
    auto fingerprint = std::make_shared<QString>();
    return _defer(_writes, QJsonValue(),
                  [blocks = snapshot.blocks, fingerprint]() -> DeferredResult {
                      Document temp;
                      temp.setBlocks(blocks);
                      *fingerprint = temp.digest();
                      return {true, vb::ipc::Reply::ok({})};
                  },
                  [this, path, line, fingerprint](bool ok, const vb::ipc::Reply &) -> std::optional<vb::ipc::Reply> {
                      if (ok && !fingerprint->isEmpty()) {
                          loadJournalOnce();
                          _positions.insert(path, history::PositionRecord{*fingerprint, line});
                          _journalChanged = true;
                          scheduleJournalPersist();
                      }
                      return std::nullopt;
                  });
}

vb::ipc::Reply Service::_drop(const QJsonObject &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (doc && !isDirty(*doc) && doc->historyChanged && !doc->path.isEmpty()) {
        if (const auto entry = history::checkpoint(doc->path, savedFingerprint(*doc),
                                                   doc->undo, doc->redo))
            upsertJournal(*entry);
    }
    const qint64 droppedUnits = doc ? doc->doc.length() : 0;
    _docs.remove(id);
    if (droppedUnits > 8 * 1024 * 1024)
        releaseRetiredHeap();
    scheduleJournalPersist();
    refreshWatches();
    return vb::ipc::Reply::ok({});
}




