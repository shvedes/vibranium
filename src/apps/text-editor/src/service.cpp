#include "service.h"
#include "fileio.h"
#include "linediff.h"

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>
#include <QMetaObject>
#include <QRunnable>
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
#include <utility>

namespace {

constexpr qint64 BlobLimit = qint64(1) << 30;
constexpr int MaxRangeUnits = 1024 * 1024;
constexpr int TypingMergeMs = 600;

DocumentReply failReply(const QString &code, const QString &message)
{
    DocumentReply reply;
    reply.kind = DocumentReplyKind::Error;
    reply.error = {code, message};
    return reply;
}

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

} // namespace

// --------------------------------------------------------------------- Blob

QString Service::Blob::hexDigest() const
{
    return tefileio::md5HexOfBlocks(doc.blockTexts());
}

// ------------------------------------------------------------------ Service

Service::Service(QObject *eventContext)
    : _eventContext(eventContext != nullptr ? eventContext
                                             : QCoreApplication::instance())
{
    _analysis.setMaxThreadCount(2);
    _writes.setMaxThreadCount(1);
    _autoTimer = new QTimer(_eventContext);
    _autoTimer->setInterval(_autoSaveMs);
    QObject::connect(_autoTimer, &QTimer::timeout, _eventContext,
                     [this] { autoSaveTick(); });
    _watcher = new QFileSystemWatcher(_eventContext);
    const auto onPathEvent = [this](const QString &) {
        const QStringList ids = _docs.keys();
        for (const QString &id : ids)
            checkExternal(id, false);
    };
    QObject::connect(_watcher, &QFileSystemWatcher::fileChanged, _eventContext,
                     onPathEvent);
    QObject::connect(_watcher, &QFileSystemWatcher::directoryChanged, _eventContext,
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

int Service::workerCount() const
{
    return _analysis.activeThreadCount() + _writes.activeThreadCount();
}

DocumentReply Service::_defer(QThreadPool &pool, const QJsonValue &id,
                              std::function<DeferredResult()> work,
                              std::function<std::optional<DocumentReply>(bool, const DocumentReply &)> after)
{
    const bool isWrite = &pool == &_writes;
    if (isWrite)
        ++_writesPending;
    pool.start(QRunnable::create(
        [this, id, isWrite, work = std::move(work), after = std::move(after)]() mutable {
            DeferredResult result = work();
            QMetaObject::invokeMethod(
                _eventContext,
                [this, id, isWrite, result = std::move(result), after = std::move(after)]() mutable {
                    std::optional<DocumentReply> replaced;
                    if (after)
                        replaced = after(result.ok, result.reply);
                    if (isWrite)
                        --_writesPending;
                    _finishDeferred(id, replaced ? *replaced : result.reply);
                },
                Qt::QueuedConnection);
        }));
    return DocumentReply::pending();
}

void Service::_finishDeferred(const QJsonValue &id, const DocumentReply &reply)
{
    if (_shutdownPending && _writesPending == 0) {
        _shutdown = true;
        if (_respond)
            _respond(_shutdownId, DocumentReply::empty());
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

QString Service::docId(const DocumentRequest &request, bool *ok)
{
    const QString id = request.doc;
    *ok = !id.isEmpty() && id.size() <= 128;
    return id;
}

DocumentStats Service::statsObject(const DocumentStats &stats)
{
    return stats;
}

DocumentMeta Service::stateMeta(const DocState &doc)
{
    DocumentMeta meta;
    meta.seq = doc.seq;
    meta.dirty = doc.stateId != doc.savedStateId;
    meta.canUndo = !doc.undo.isEmpty();
    meta.canRedo = !doc.redo.isEmpty();
    meta.undoDepth = doc.undo.size();
    meta.redoDepth = doc.redo.size();
    meta.length = doc.doc.length();
    meta.lines = doc.doc.lineCount();
    meta.bytes = doc.doc.utf8Bytes();
    meta.conflict = doc.conflict;
    meta.externalDiverged = doc.externalDiverged;
    meta.encoding = doc.format.encoding;
    meta.bom = doc.format.bom;
    meta.newline = doc.format.dominantNewline;
    meta.formatValid = doc.format.valid;
    meta.mixedNewlines = doc.format.mixedNewlines;
    return meta;
}

QVector<EditChange> Service::changesJson(const QVector<history::Edit> &edits)
{
    QVector<EditChange> out;
    out.reserve(edits.size());
    for (const history::Edit &edit : edits)
        out.append(EditChange{edit.offset, int(edit.removed.size()), edit.inserted});
    return out;
}

VimProjection Service::vimProjection(const VimState &vim)
{
    VimProjection out;
    out.mode = VimEngine::modeName(vim.mode);
    out.cursor = vim.cursor;
    out.anchor = vim.anchor;
    out.count = vim.count;
    out.op = vim.op;
    out.opCount = vim.opCount;
    out.pending = vim.pending;
    out.pendingArg = vim.pendingArg;
    out.desiredColumn = vim.desiredColumn;
    out.registerName = vim.registerName;
    out.registerText = vim.registerText;
    out.registerLinewise = vim.registerLinewise;
    out.command = vim.command;
    out.commandCursor = vim.commandCursor;
    out.commandPrefix = vim.commandPrefix;
    out.lastSearch = vim.lastSearch;
    out.lastSearchDirection = vim.lastSearchDirection;
    out.highlightSearch = vim.highlightSearch;
    out.replace = vim.replace;
    out.yankSerial = vim.yankSerial;
    out.message = vim.message;
    return out;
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
    const qsizetype at = std::min<qsizetype>(
        std::clamp(firstLine, 0, std::max(0, linesAfter - 1)), endings.size());
    const char dominant = tefileio::newlineCode(doc->format.dominantNewline);
    if (delta > 0) {
        const char aff = at < endings.size() ? endings.at(at) : dominant;
        endings.insert(at, delta, aff);
    } else if (delta < 0) {
        endings.remove(at, std::min<qsizetype>(endings.size() - at, -qsizetype(delta)));
    }
    const qsizetype wanted = std::max(0, linesAfter - 1);
    if (endings.size() > wanted)
        endings.truncate(wanted);
    else if (endings.size() < wanted)
        endings.append(wanted - endings.size(), dominant);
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
    return tefileio::md5HexOfBlocks(doc.savedBlocks);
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
    if (_events) {
        DocumentEvent event;
        event.kind = DocumentEvent::Kind::JournalPending;
        event.pending = _journalWriting;
        _events(event);
    }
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
                   return {false, failReply(QStringLiteral("write-failed"), error)};
               DocumentReply reply;
               reply.kind = DocumentReplyKind::Journal;
               reply.bytes = data.size();
               reply.hasBytes = true;
               return {true, reply};
           },
           [this](bool, const DocumentReply &) {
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

DocumentReply Service::_persistJournalNow(const QJsonValue &id)
{
    if (_journalPath.isEmpty())
        return DocumentReply::empty();
    loadJournalOnce();
    if (!_journalChanged && !_journalWriting)
        return DocumentReply::empty();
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
                          return {false, failReply(QStringLiteral("write-failed"), error)};
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::Journal;
                      reply.bytes = data.size();
                      reply.hasBytes = true;
                      return {true, reply};
                  },
                  [this](bool, const DocumentReply &) {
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
    if (_events) {
        DocumentEvent event;
        event.kind = DocumentEvent::Kind::Conflict;
        event.doc = id;
        event.path = doc->path;
        event.dirty = isDirty(*doc);
        _events(event);
    }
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

DocumentReply Service::beginSaveInternal(const QString &docId, const QString &target, bool force,
                                         const QJsonValue &id, bool automatic)
{
    DocState *doc = findDoc(docId);
    if (!doc)
        return failReply(QStringLiteral("no-document"), QStringLiteral("Unknown document."));
    QString path;
    if (!cleanPath(target, &path))
        return failReply(QStringLiteral("invalid-argument"),
                                     QStringLiteral("The save path must be absolute."));
    if (automatic && (doc->externalDiverged || !doc->format.valid)) {
        DocumentReply reply;
        reply.kind = DocumentReplyKind::SaveSkipped;
        return reply;
    }
    if (!doc->format.valid && !force && path == doc->path)
        return failReply(QStringLiteral("unsupported-encoding"),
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
        return failReply(QStringLiteral("external-modification"),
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
    auto outcome = std::make_shared<tefileio::SaveOutcome>();
    return _defer(_writes, id,
                  [path, blocks = snapshot.blocks, baseline, verify, outcome, saveFormat]() -> DeferredResult {
                      *outcome = tefileio::writeSnapshotFile(path, blocks, baseline, verify, saveFormat);
                      if (outcome->ok)
                          outcome->md5 = tefileio::md5HexOfBlocks(blocks);
                      if (outcome->external) {
                          return {false, failReply(
                                              QStringLiteral("external-modification"),
                                              QStringLiteral("The file changed on disk."))};
                      }
                      if (!outcome->ok) {
                          return {false, failReply(QStringLiteral("write-failed"),
                                                              outcome->error)};
                      }
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::Save;
                      reply.savePath = path;
                      reply.saveBytes = outcome->bytes;
                      return {true, reply};
                  },
                  [this, docId, path, snapshot, undo, redo, capturedHistoryVersion, outcome,
                   automatic, saveFormat](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      DocState *doc = findDoc(docId);
                      if (!doc)
                          return std::nullopt;
                      doc->saveInFlight = false;
                      if (ok) {
                          finishSaveSuccess(docId, path, snapshot, undo, redo, outcome->md5,
                                            capturedHistoryVersion, outcome->identity, saveFormat);
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::Save;
                          reply.meta = stateMeta(*doc);
                          reply.hasMeta = true;
                          reply.savePath = path;
                          reply.saveBytes = outcome->bytes;
                          return reply;
                      } else if (outcome->external) {
                          enterConflict(doc, docId, outcome->observed.valid ? outcome->observed
                                                                             : statIdentity(path));
                      } else if (automatic && _events) {
                          DocumentEvent event;
                          event.kind = DocumentEvent::Kind::SaveError;
                          event.doc = docId;
                          event.message = outcome->error;
                          _events(event);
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

DocumentReply Service::handle(const DocumentRequest &request, const QJsonValue &id)
{
    DocumentRequest req = request;
    req.id = id;
    const QString command = req.rawCommand;
    if (req.command == DocumentCommand::Ping)
        return _ping(req);
    if (req.command == DocumentCommand::Shutdown) {
        if (_writesPending > 0) {
            _shutdownPending = true;
            _shutdownId = id;
            return DocumentReply::pending();
        }
        _shutdown = true;
        return DocumentReply::empty();
    }
    if (req.command == DocumentCommand::SetHistoryPath)
        return _setHistoryPath(req);
    if (req.command == DocumentCommand::SetUndoLimit)
        return _setUndoLimit(req);
    if (req.command == DocumentCommand::SetAutoSave)
        return _setAutoSave(req);
    if (req.command == DocumentCommand::CreateDoc)
        return _createDoc(req);
    if (req.command == DocumentCommand::Open)
        return _open(req);
    if (req.command == DocumentCommand::BlobBegin)
        return _blobBegin(req);
    if (req.command == DocumentCommand::BlobChunk)
        return _blobChunk(req);
    if (req.command == DocumentCommand::BlobEnd)
        return _blobEnd(req);
    if (req.command == DocumentCommand::Edit)
        return _edit(req);
    if (req.command == DocumentCommand::VimKey)
        return _vimKey(req);
    if (req.command == DocumentCommand::VimPaste)
        return _vimPaste(req);
    if (req.command == DocumentCommand::VimGet
        || req.command == DocumentCommand::VimSetEnabled)
        return _vimGet(req);
    if (req.command == DocumentCommand::Undo)
        return _historyStep(req, false);
    if (req.command == DocumentCommand::Redo)
        return _historyStep(req, true);
    if (req.command == DocumentCommand::ReplaceAll)
        return _replaceAll(req);
    if (req.command == DocumentCommand::Analyse)
        return _analyse(req);
    if (req.command == DocumentCommand::Stats)
        return _stats(req);
    if (req.command == DocumentCommand::FindAll)
        return _findAll(req);
    if (req.command == DocumentCommand::GetRange)
        return _getRange(req);
    if (req.command == DocumentCommand::Save)
        return _save(req);
    if (req.command == DocumentCommand::FlushHistory)
        return _flushHistory(req);
    if (req.command == DocumentCommand::ConflictResolve)
        return _conflictResolve(req);
    if (req.command == DocumentCommand::SetPosition)
        return _setPosition(req);
    if (req.command == DocumentCommand::Drop)
        return _drop(req);
    return failReply(QStringLiteral("unknown-command"),
                     QStringLiteral("Unknown command: %1").arg(command));
}

DocumentReply Service::_ping(const DocumentRequest &)
{
    DocumentReply reply;
    reply.kind = DocumentReplyKind::Ping;
    reply.protocol = 2;
    reply.version = QStringLiteral("2.0");
    reply.busy = busy();
    return reply;
}

DocumentReply Service::_setHistoryPath(const DocumentRequest &request)
{
    QString path;
    if (!cleanPath(request.path, &path))
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The history path must be absolute."));
    if (path != _journalPath) {
        _journalPath = path;
        _journal.clear();
        _journalLoaded = false;
        _journalChanged = false;
    }
    return DocumentReply::empty();
}

DocumentReply Service::_setUndoLimit(const DocumentRequest &request)
{
    if (!request.limit.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Invalid undo limit."));
    const int limit = request.limit.value;
    _undoLimit = std::clamp(limit, 1, 500);
    for (DocState &doc : _docs) {
        doc.undo = history::trim(doc.undo, _undoLimit, history::MemoryBudget);
        doc.redo = history::trim(doc.redo, _undoLimit, history::MemoryBudget);
    }
    bool ok = false;
    const QString id = docId(request, &ok);
    if (ok) {
        if (DocState *doc = findDoc(id)) {
            DocumentReply reply;
            reply.kind = DocumentReplyKind::State;
            reply.meta = stateMeta(*doc);
            reply.hasMeta = true;
            return reply;
        }
    }
    DocumentReply reply;
    reply.kind = DocumentReplyKind::UndoLimit;
    reply.limit = _undoLimit;
    return reply;
}

DocumentReply Service::_setAutoSave(const DocumentRequest &request)
{
    if (!request.enabled.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("enabled must be a boolean."));
    _autoSave = request.enabled.value;
    if (request.intervalMs.valid && request.intervalMs.value >= 250 && request.intervalMs.value <= 60000) {
        _autoSaveMs = request.intervalMs.value;
        _autoTimer->setInterval(_autoSaveMs);
    }
    if (_autoSave)
        _autoTimer->start();
    else
        _autoTimer->stop();
    DocumentReply reply;
    reply.kind = DocumentReplyKind::AutoSave;
    reply.enabled = _autoSave;
    reply.intervalMs = _autoSaveMs;
    return reply;
}

DocumentReply Service::_createDoc(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    if (DocState *existing = findDoc(id)) {
        DocumentReply reply;
        reply.kind = DocumentReplyKind::State;
        reply.meta = stateMeta(*existing);
        reply.hasMeta = true;
        return reply;
    }
    DocState fresh;
    fresh.savedStateId = 0;
    fresh.vim = VimEngine::initialState(0);
    QString path;
    if (cleanPath(request.path, &path))
        fresh.path = path;
    _docs.insert(id, std::move(fresh));
    refreshWatches();
    DocState &doc = _docs[id];
    DocumentReply reply;
    reply.kind = DocumentReplyKind::State;
    reply.meta = stateMeta(doc);
    reply.hasMeta = true;
    return reply;
}

DocumentReply Service::_open(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    QString path;
    if (!cleanPath(request.path, &path))
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The file path must be absolute."));
    auto outcome = std::make_shared<tefileio::ReadOutcome>();
    return _defer(_analysis, request.id,
                  [path, outcome]() -> DeferredResult {
                      *outcome = tefileio::readWholeFile(path);
                      if (!outcome->ok)
                          return {false, failReply(QStringLiteral("read-failed"),
                                                   outcome->error)};
                      return {true, DocumentReply::empty()};
                  },
                  [this, id, path, outcome](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      if (!ok)
                          return std::nullopt;
                      DocState fresh;
                      fresh.doc = std::move(outcome->document);
                      fresh.savedBlocks = fresh.doc.blockTexts();
                      fresh.savedBytes = fresh.doc.utf8Bytes();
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
                      if (doc->savedBytes > 8 * 1024 * 1024)
                          releaseRetiredHeap();
                      refreshWatches();
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::State;
                      reply.meta = stateMeta(*doc);
                      reply.hasMeta = true;
                      reply.cursor = restoredCursor;
                      reply.hasCursor = true;
                      return reply;
                  });
}

DocumentReply Service::_blobBegin(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    const QString kind = request.kind;
    if (kind != QLatin1String("text") && kind != QLatin1String("saved"))
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Unknown blob kind."));
    if (!request.length.valid || qint64(request.length.value) > BlobLimit)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Invalid document length."));
    const int length = request.length.value;
    DocState &state = _docs[id];
    Blob &blob = kind == QLatin1String("text") ? state.loadText : state.loadSaved;
    blob.doc.clear();
    blob.doc.beginBulk();
    blob.expected = length;
    blob.active = true;
    blob.path = request.path;
    blob.fmtEncoding = request.encoding;
    blob.fmtNewline = request.newline;
    blob.fmtBom = request.bom;
    DocumentReply reply;
    reply.kind = DocumentReplyKind::BlobLength;
    reply.length = length;
    return reply;
}

DocumentReply Service::_blobChunk(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    if (!request.text.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A blob chunk carries text."));
    auto it = _docs.find(id);
    if (it == _docs.end())
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    Blob &blob = request.kind == QLatin1String("saved") ? it->loadSaved : it->loadText;
    if (!blob.active)
        return failReply(QStringLiteral("no-blob"),
                         QStringLiteral("No blob is open."));
    const QString chunk = request.text.value;
    if (blob.expected >= 0 && qint64(blob.doc.length()) + chunk.size() > blob.expected)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The document is longer than declared."));
    blob.doc.appendChunk(chunk);
    DocumentReply reply;
    reply.kind = DocumentReplyKind::BlobLength;
    reply.length = blob.doc.length();
    return reply;
}

DocumentReply Service::_blobEnd(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    const QString kind = request.kind;
    auto it = _docs.find(id);
    if (it == _docs.end())
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    Blob &blob = kind == QLatin1String("saved") ? it->loadSaved : it->loadText;
    if (!blob.active)
        return failReply(QStringLiteral("no-blob"),
                         QStringLiteral("No blob is open."));
    blob.active = false;
    blob.doc.endBulk();
    if (blob.expected >= 0 && blob.doc.length() != blob.expected)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The document is shorter than declared."));
    const QString hash = blob.hexDigest();
    DocState &doc = it.value();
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
                    && tefileio::md5HexOfBlocks(doc.savedBlocks) == doc.doc.digest()
                ? doc.stateId : -1;
        }
        DocumentReply reply;
        reply.kind = DocumentReplyKind::BlobSaved;
        reply.meta = stateMeta(doc);
        reply.hasMeta = true;
        reply.cursor = restoredCursor;
        reply.savedHash = hash;
        return reply;
    }
    // Text blob: replace the whole document (load / reseed).
    const bool clean = request.clean;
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
    DocumentReply reply;
    reply.kind = DocumentReplyKind::BlobText;
    reply.meta = stateMeta(*installed);
    reply.hasMeta = true;
    reply.cursor = restoredCursor;
    reply.hash = hash;
    return reply;
}

DocumentReply Service::_edit(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    if (!request.start.valid || !request.end.valid || request.end.value < request.start.value
        || !request.baseSeq.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Invalid edit fields."));
    const int start = request.start.value;
    const int end = request.end.value;
    const qint64 baseSeq = request.baseSeq.value;
    if (!request.text.valid || !request.removed.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("An edit carries text."));
    if (end > doc->doc.length())
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The edit range is outside the document."));
    const auto splitsPair = [doc](int offset) {
        return offset > 0 && offset < doc->doc.length()
            && QChar::isLowSurrogate(doc->doc.unitAt(offset).unicode())
            && QChar::isHighSurrogate(doc->doc.unitAt(offset - 1).unicode());
    };
    if (splitsPair(start) || splitsPair(end))
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("The edit range splits a character."));
    const QString inserted = request.text.value;
    const QString removed = request.removed.value;
    const bool stale = baseSeq != doc->seq || doc->doc.slice(start, end) != removed;
    if (stale) {
        DocumentReply reply;
        reply.kind = DocumentReplyKind::Edit;
        reply.meta = stateMeta(*doc);
        reply.hasMeta = true;
        reply.stale = true;
        return reply;
    }
    int cursorBefore = start;
    int cursorAfter = start + int(inserted.size());
    if (request.cursorBefore.valid)
        cursorBefore = request.cursorBefore.value;
    if (request.cursorAfter.valid)
        cursorAfter = request.cursorAfter.value;
    const bool standalone = request.standalone;
    spliceTracked(doc, start, end, inserted);
    const bool vimSession = doc->vimActive && doc->vim.mode == VimState::Mode::Insert;
    applyTransaction(doc, {{start, removed, inserted}}, cursorBefore, cursorAfter,
                     standalone, vimSession);
    doc->seq += 1;
    afterMutation(doc);
    DocumentReply reply;
    reply.kind = DocumentReplyKind::Edit;
    reply.meta = stateMeta(*doc);
    reply.hasMeta = true;
    reply.cursor = std::clamp(cursorAfter, 0, doc->doc.length());
    return reply;
}

DocumentReply Service::_vimKey(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const QString key = request.key;
    if (key.isEmpty())
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A vim key is required."));
    VimEngine engine(doc->doc, doc->vim);
    if (request.cursor.valid)
        engine.syncCursor(request.cursor.value);
    if (request.viewTopLine.valid && request.viewTopLine.value >= 1)
        doc->vim.viewTopLine = request.viewTopLine.value;
    if (request.viewBottomLine.valid && request.viewBottomLine.value >= 1)
        doc->vim.viewBottomLine = request.viewBottomLine.value;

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

    DocumentReply reply;
    reply.kind = DocumentReplyKind::VimKey;
    reply.meta = stateMeta(*doc);
    reply.hasMeta = true;
    reply.changes = changesJson(changes);
    reply.cursor = std::clamp(cursorAfter, 0, doc->doc.length());
    reply.selectionStart = result.selectionStart;
    reply.selectionEnd = result.selectionEnd;
    reply.linewise = result.linewise;
    reply.edited = result.edited;
    reply.vim = vimProjection(doc->vim);
    if (doc->vim.yankSerial != yankBefore && !doc->vim.clipboard.isEmpty()) {
        reply.clipboard = doc->vim.clipboard;
        reply.hasClipboard = true;
    }
    if (result.action && !consumed) {
        VimActionValue action;
        action.type = result.action->type;
        action.path = result.action->path;
        action.force = result.action->force;
        action.name = result.action->name;
        action.value = result.action->value;
        reply.action = action;
    }
    return reply;
}

DocumentReply Service::_vimPaste(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    if (!request.text.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Paste carries text."));
    VimEngine engine(doc->doc, doc->vim);
    if (request.cursor.valid)
        engine.syncCursor(request.cursor.value);
    const VimState::Mode beforeMode = doc->vim.mode;
    const int preCursor = doc->vim.cursor;
    const int linesBefore = doc->doc.lineCount();
    const int preCursorLine = doc->doc.lineForOffset(preCursor) - 1;
    const VimResult result = engine.pasteSystemText(request.text.value);
    reconcileEndings(doc, preCursorLine, linesBefore, doc->doc.lineCount());
    if (!result.edits.isEmpty())
        applyTransaction(doc, result.edits, preCursor, result.cursor,
                         beforeMode != VimState::Mode::Insert,
                         beforeMode == VimState::Mode::Insert);
    doc->seq += 1;
    afterMutation(doc);
    DocumentReply reply;
    reply.kind = DocumentReplyKind::VimPaste;
    reply.meta = stateMeta(*doc);
    reply.hasMeta = true;
    reply.changes = changesJson(result.edits);
    reply.cursor = result.cursor;
    reply.selectionStart = result.selectionStart;
    reply.selectionEnd = result.selectionEnd;
    reply.vim = vimProjection(doc->vim);
    return reply;
}

DocumentReply Service::_vimGet(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const bool hasCursor = request.cursor.valid;
    const int cursor = hasCursor ? request.cursor.value : 0;
    if (request.command == DocumentCommand::VimSetEnabled) {
        const bool enabled = request.enabled.valid ? request.enabled.value : false;
        doc->vimActive = enabled;
        doc->vim = VimEngine::initialState(hasCursor ? cursor : doc->vim.cursor);
        breakGroup(doc);
    } else if (hasCursor) {
        VimEngine engine(doc->doc, doc->vim);
        engine.syncCursor(cursor);
    }
    DocumentReply reply;
    reply.kind = DocumentReplyKind::VimGet;
    reply.meta = stateMeta(*doc);
    reply.hasMeta = true;
    reply.vim = vimProjection(doc->vim);
    reply.vimActive = doc->vimActive;
    reply.cursor = doc->vim.cursor;
    return reply;
}

DocumentReply Service::_historyStep(const DocumentRequest &request, bool towardsRedo)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    int count = 1;
    if (request.count.valid)
        count = request.count.value;
    HistorySteps steps = doHistorySteps(doc, count, towardsRedo);
    doc->seq += 1;
    afterMutation(doc);
    DocumentReply reply;
    reply.kind = DocumentReplyKind::History;
    reply.meta = stateMeta(*doc);
    reply.hasMeta = true;
    reply.changes = changesJson(steps.changes);
    reply.cursor = steps.cursor;
    reply.invalid = steps.invalid;
    reply.applied = steps.applied;
    if (steps.invalid) {
        reply.hasMessage = true;
        reply.message = QStringLiteral("Undo history no longer matches this file and was cleared");
    }
    return reply;
}

DocumentReply Service::_replaceAll(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const QString query = request.query;
    const QString replacement = request.replacement;
    const bool matchCase = request.matchCase;
    int cursorBefore = doc->vim.cursor;
    if (request.cursor.valid)
        cursorBefore = request.cursor.value;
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
    return _defer(_analysis, request.id,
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
                      return {true, DocumentReply::empty()};
                  },
                  [this, id, slotKey, gen, snapshot, replacement, cursorBefore, outcome](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      DocState *doc = findDoc(id);
                      const auto staleReply = [doc, cursorBefore] {
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::ReplaceAll;
                          if (doc) {
                              reply.meta = stateMeta(*doc);
                              reply.hasMeta = true;
                          }
                          reply.count = 0;
                          reply.stale = true;
                          reply.cursor = cursorBefore;
                          return reply;
                      };
                      if (!doc || !ok)
                          return std::nullopt;
                      const auto slot = _jobSlots.find(slotKey);
                      if (slot == _jobSlots.end()
                          || slot.value().generation->load(std::memory_order_relaxed) != gen
                          || outcome->cancelled
                          || doc->textVersion != snapshot.textVersion)
                          return staleReply();
                      if (outcome->count == 0 || outcome->spanStart < 0) {
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::ReplaceAll;
                          reply.meta = stateMeta(*doc);
                          reply.hasMeta = true;
                          reply.count = 0;
                          reply.stale = false;
                          reply.cursor = cursorBefore;
                          return reply;
                      }
                      const QString removed = doc->doc.slice(outcome->spanStart, outcome->spanEnd);
                      const int cursorAfter = outcome->spanStart + int(outcome->joined.size());
                      spliceTracked(doc, outcome->spanStart, outcome->spanEnd, outcome->joined);
                      applyTransaction(doc, {{outcome->spanStart, removed, outcome->joined}},
                                       cursorBefore, cursorAfter, true, false);
                      afterMutation(doc);
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::ReplaceAll;
                      reply.meta = stateMeta(*doc);
                      reply.hasMeta = true;
                      reply.count = outcome->count;
                      reply.stale = false;
                      reply.cursor = cursorAfter;
                      if (outcome->joined.size() > 1024 * 1024) {
                          // Too large to inline in a reply line: the window
                          // fetches the range instead.
                          reply.needsFetch = true;
                      } else {
                          reply.changes = changesJson(
                              {{outcome->spanStart, removed, outcome->joined}});
                      }
                      return reply;
                  });
}

DocumentReply Service::_analyse(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const int revision = request.revision;
    const bool wantStats = request.wantStats;
    const bool wantCount = request.wantCount;
    const bool wantDiff = request.wantDiff;
    const QString format = request.format;
    const Snapshot live = snapshotOf(*doc);
    const QVector<QString> savedBlocks = doc->savedBlocks;
    const auto job = beginJob(id, "analyse");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|analyse");
    return _defer(_analysis, request.id,
                  [live, savedBlocks, revision, wantStats, wantCount, wantDiff, format, cancel]() -> DeferredResult {
                      Document current;
                      current.beginBulk();
                      current.setBlocks(live.blocks);
                      current.endBulk();
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::Analyse;
                      reply.revision = revision;
                      reply.seq = live.seq;
                      if (wantStats || wantCount) {
                          const DocumentStats stats = current.stats(cancel.get());
                          if (wantStats) {
                              reply.stats = statsObject(stats);
                              reply.hasStats = true;
                          }
                          if (wantCount) {
                              reply.words = stats.words;
                              reply.hasWords = true;
                          }
                      }
                      if (wantDiff && !cancel->load(std::memory_order_relaxed)) {
                          if (format == QLatin1String("lines")) {
                              const QVector<DiffMark> marks =
                                  lineMarksBlocks(savedBlocks, live.blocks, cancel.get());
                              for (const DiffMark mark : marks) {
                                  const char *name = markName(mark);
                                  reply.marks.append(name[0] == '\0' ? QString() : QString::fromLatin1(name));
                              }
                              reply.hasMarks = true;
                          } else {
                              const QVector<DiffRun> runs =
                                  diffRunsBlocks(savedBlocks, live.blocks, cancel.get());
                              for (const DiffRun &run : runs)
                                  reply.runs.append(DiffRunValue{run.start, run.end, run.kind});
                              reply.hasRuns = true;
                          }
                      }
                      return {true, reply};
                  },
                  [this, slotKey, gen, revision, live](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      if (live.bytes > 8 * 1024 * 1024)
                          releaseRetiredHeap();
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen) {
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::Analyse;
                          reply.revision = revision;
                          reply.stale = true;
                          return reply;
                      }
                      return std::nullopt;
                  });
}

DocumentReply Service::_stats(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const Snapshot live = snapshotOf(*doc);
    const auto job = beginJob(id, "stats");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|stats");
    return _defer(_analysis, request.id,
                  [live, cancel]() -> DeferredResult {
                      Document current;
                      current.setBlocks(live.blocks);
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::Stats;
                      reply.seq = live.seq;
                      reply.stats = statsObject(current.stats(cancel.get()));
                      reply.digest = current.digest();
                      return {true, reply};
                  },
                  [this, slotKey, gen](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen) {
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::Stats;
                          reply.stale = true;
                          return reply;
                      }
                      return std::nullopt;
                  });
}

DocumentReply Service::_findAll(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const QString query = request.query;
    const bool matchCase = request.matchCase;
    int limit = 10000;
    if (request.limit.present && !request.limit.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Invalid match limit."));
    if (request.limit.valid)
        limit = request.limit.value;
    const int revision = request.revision;
    const Snapshot live = snapshotOf(*doc);
    const auto job = beginJob(id, "findAll");
    const int gen = job.first;
    const auto cancel = job.second;
    const QString slotKey = id + QLatin1String("|findAll");
    return _defer(_analysis, request.id,
                  [live, query, matchCase, limit, revision, cancel]() -> DeferredResult {
                      Document current;
                      current.setBlocks(live.blocks);
                      DocumentReply reply;
                      reply.kind = DocumentReplyKind::FindAll;
                      reply.revision = revision;
                      reply.seq = live.seq;
                      for (const Document::Match &match : current.findAll(query, matchCase, limit, cancel.get()))
                          reply.matches.append(MatchSpan{match.start, match.length});
                      return {true, reply};
                  },
                  [this, slotKey, gen, revision](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      const auto it = _jobSlots.find(slotKey);
                      if (!ok || it == _jobSlots.end()
                          || it.value().generation->load(std::memory_order_relaxed) != gen) {
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::FindAll;
                          reply.revision = revision;
                          reply.stale = true;
                          return reply;
                      }
                      return std::nullopt;
                  });
}

DocumentReply Service::_getRange(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    if (!request.start.valid || !request.end.valid)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Invalid range."));
    const int start = std::clamp(request.start.value, 0, doc->doc.length());
    const int end = std::clamp(request.end.value, start, doc->doc.length());
    if (end - start > MaxRangeUnits)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("Range exceeds the fetch limit."));
    DocumentReply reply;
    reply.kind = DocumentReplyKind::GetRange;
    reply.seq = doc->seq;
    reply.rangeStart = start;
    reply.rangeEnd = end;
    reply.rangeText = doc->doc.slice(start, end);
    reply.rangeLength = doc->doc.length();
    return reply;
}

DocumentReply Service::_save(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    return beginSaveInternal(id, request.path, request.force, request.id, false);
}

DocumentReply Service::_flushHistory(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    if (!isDirty(*doc) && doc->historyChanged && !doc->path.isEmpty()) {
        if (const auto entry = history::checkpoint(doc->path, savedFingerprint(*doc),
                                                   doc->undo, doc->redo)) {
            upsertJournal(*entry);
            doc->historyChanged = false;
        }
    }
    return _persistJournalNow(request.id);
}

DocumentReply Service::_conflictResolve(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
                         QStringLiteral("A document id is required."));
    DocState *doc = findDoc(id);
    if (!doc)
        return failReply(QStringLiteral("no-document"),
                         QStringLiteral("Unknown document."));
    const QString action = request.action;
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
        DocumentReply reply;
        reply.kind = DocumentReplyKind::ConflictKeep;
        reply.meta = stateMeta(*doc);
        reply.hasMeta = true;
        reply.vim = vimProjection(doc->vim);
        return reply;
    }
    if (action == QLatin1String("overwrite")) {
        if (doc->path.isEmpty())
            return failReply(QStringLiteral("invalid-argument"),
                             QStringLiteral("The document has no path."));
        return beginSaveInternal(id, doc->path, true, request.id, false);
    }
    if (action == QLatin1String("saveAs")) {
        return beginSaveInternal(id, request.path, true, request.id, false);
    }
    if (action == QLatin1String("reload")) {
        const QString path = doc->path;
        auto outcome = std::make_shared<tefileio::ReadOutcome>();
        return _defer(_writes, request.id,
                      [path, outcome]() -> DeferredResult {
                          *outcome = tefileio::readWholeFile(path);
                          if (!outcome->ok)
                              return {false, failReply(QStringLiteral("read-failed"),
                                                       outcome->error)};
                          return {true, DocumentReply::empty()};
                      },
                      [this, id, path, outcome](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                          if (!ok)
                              return std::nullopt;
                          DocState *doc = findDoc(id);
                          if (!doc)
                              return std::nullopt;
                          doc->doc = std::move(outcome->document);
                          doc->savedBlocks = doc->doc.blockTexts();
                          doc->savedBytes = doc->doc.utf8Bytes();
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
                          DocumentReply reply;
                          reply.kind = DocumentReplyKind::ConflictReload;
                          reply.meta = stateMeta(*doc);
                          reply.hasMeta = true;
                          reply.vim = vimProjection(doc->vim);
                          return reply;
                      });
    }
    return failReply(QStringLiteral("invalid-argument"),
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

DocumentReply Service::_setPosition(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return DocumentReply::empty();
    DocState *doc = findDoc(id);
    if (!doc || doc->path.isEmpty() || !request.line.valid || request.line.value < 1)
        return DocumentReply::empty();
    const int line = request.line.value;
    const QString path = doc->path;
    const Snapshot snapshot = snapshotOf(*doc);
    auto fingerprint = std::make_shared<QString>();
    return _defer(_writes, QJsonValue(),
                  [blocks = snapshot.blocks, fingerprint]() -> DeferredResult {
                      Document temp;
                      temp.setBlocks(blocks);
                      *fingerprint = temp.digest();
                      return {true, DocumentReply::empty()};
                  },
                  [this, path, line, fingerprint](bool ok, const DocumentReply &) -> std::optional<DocumentReply> {
                      if (ok && !fingerprint->isEmpty()) {
                          loadJournalOnce();
                          _positions.insert(path, history::PositionRecord{*fingerprint, line});
                          _journalChanged = true;
                          scheduleJournalPersist();
                      }
                      return std::nullopt;
                  });
}

DocumentReply Service::_drop(const DocumentRequest &request)
{
    bool idOk = false;
    const QString id = docId(request, &idOk);
    if (!idOk)
        return failReply(QStringLiteral("invalid-argument"),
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
    return DocumentReply::empty();
}




