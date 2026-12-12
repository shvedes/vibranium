#pragma once

#include "document.h"
#include "history.h"
#include "vim.h"

#include <vb/ipc/reply.h>

#include <QFileSystemWatcher>
#include <QHash>
#include <QJsonObject>
#include <QJsonValue>
#include <QThreadPool>
#include <QTimer>

#include <QCryptographicHash>
#include <atomic>
#include <functional>
#include <memory>

// The text editor's authoritative document service (protocol 2).
//
// The service owns every open document: its text, saved snapshot, revision
// sequence, undo history, Vim state, file identity and conflict state. The
// QML window keeps a rendering projection of the active document and sends
// editing intentions; replies carry the authoritative changes to apply.
// Every text mutation (typing, Vim, undo/redo, replace-all, paste) funnels
// through the same transaction recorder on this event thread, in arrival
// order. Analysis, search and file reads/writes run on bounded worker
// pools against immutable block snapshots tagged with the document
// revision they describe; stale results are discarded by the client and
// by the replace-all apply check.
class Service
{
public:
    Service();
    ~Service();

    using Responder = std::function<void(QJsonValue id, vb::ipc::Reply reply)>;
    void setResponder(Responder responder) { _respond = std::move(responder); }
    using EventSink = std::function<void(const QJsonObject &)>;
    void setEventSink(EventSink sink) { _events = std::move(sink); }
    void setDrained(std::function<void()> drained) { _drained = std::move(drained); }
    void requestEof();

    vb::ipc::Reply handle(const QJsonObject &request);
    bool shutdownRequested() const { return _shutdown; }
    // Any document whose live state is not its saved state, or a write in
    // flight that could still change that answer. The update guard reads
    // this through the control socket.
    bool busy();

    struct FileIdentity {
        bool valid = false;
        quint64 device = 0;
        quint64 inode = 0;
        qint64 mtimeSec = 0;
        qint64 mtimeNsec = 0;
        qint64 size = -1;
        bool operator==(const FileIdentity &) const = default;
    };
    static FileIdentity statIdentity(const QString &path);

    // On-disk representation of a document, captured at open. The engine
    // works on LF-normalized text; this is what lets a save reproduce
    // the file's own BOM, encoding and per-line newline spellings.
    struct FileFormat {
        QString encoding = QStringLiteral("utf-8"); // utf-8 | utf-16le | utf-16be
        bool bom = false;
        bool valid = true; // decodable losslessly; invalid refuses in-place saves
        QString dominantNewline = QStringLiteral("\n");
        bool mixedNewlines = false;
        // Separator after each line but the last, captured at open and
        // reconciled on every mutation. Empty when `tracked` is false
        // (frontend-originated documents save with the dominant style).
        QVector<QString> endings;
        bool tracked = false;
    };

private:

    struct Snapshot {
        QVector<QString> blocks;
        qint64 bytes = 0;
        qint64 seq = 0;
        qint64 textVersion = 0;
        qint64 stateId = 0;
    };

    struct Blob {
        Document doc;
        qint64 expected = -1;
        bool active = false;
        QString path;
        QString fmtEncoding;
        QString fmtNewline;
        bool fmtBom = false;
        QString hexDigest() const;
    };

    struct DocState {
        Document doc;
        QVector<QString> savedBlocks;
        qint64 savedBytes = 0;
        qint64 savedStateId = -1;
        qint64 stateId = 0;
        qint64 nextStateId = 1;
        qint64 seq = 0;
        qint64 textVersion = 0;
        QString path;
        FileIdentity identity;
        QVector<history::Transaction> undo;
        QVector<history::Transaction> redo;
        VimState vim;
        bool vimActive = false;
        bool groupOpen = false;
        qint64 lastEditMs = 0;
        bool historyChanged = false;
        qint64 historyVersion = 0;
        bool saveInFlight = false;
        bool conflict = false;
        FileFormat format;
        // The user kept the editor contents over a changed disk file:
        // the external identity is the baseline, but overwriting it
        // still needs a manual save or the explicit overwrite action.
        bool externalDiverged = false;
        FileIdentity conflictIdentity;
        bool watchDeferred = false;
        Blob loadText;
        Blob loadSaved;
        bool pendingJournalRestore = false;
    };

    QHash<QString, DocState> _docs;
    QVector<history::JournalEntry> _journal;
    QHash<QString, history::PositionRecord> _positions;
    bool _journalLoaded = false;
    bool _journalChanged = false;
    QString _journalPath;
    bool _journalWriting = false;
    bool _journalQueued = false;
    int _undoLimit = 50;
    bool _autoSave = false;
    int _autoSaveMs = 15000;

    QThreadPool _analysis;
    QThreadPool _writes;
    int _writesPending = 0;
    bool _shutdown = false;
    bool _shutdownPending = false;
    bool _eofPending = false;
    QJsonValue _shutdownId;
    Responder _respond;
    EventSink _events;
    std::function<void()> _drained;

    struct JobSlot {
        std::shared_ptr<std::atomic<int>> generation = std::make_shared<std::atomic<int>>(0);
        std::shared_ptr<std::atomic<bool>> cancel = std::make_shared<std::atomic<bool>>(false);
    };
    QHash<QString, JobSlot> _jobSlots;
    // Begin a new job for (doc, kind): supersedes the previous one (its
    // cancel flag flips; its reply becomes a stale marker). Returns the
    // generation and cancel flag the new job must check.
    QPair<int, std::shared_ptr<std::atomic<bool>>> beginJob(const QString &docId, const char *kind);

    QTimer *_autoTimer = nullptr;
    QFileSystemWatcher *_watcher = nullptr;

    static QString docId(const QJsonObject &request, bool *ok);
    static bool intField(const QJsonObject &request, const char *key, int *out);
    static bool qintField(const QJsonObject &request, const char *key, qint64 *out);
    static QJsonObject statsObject(const DocumentStats &stats);
    static QJsonObject stateMeta(const DocState &doc);
    static QJsonArray changesJson(const QVector<history::Edit> &edits);
    static QJsonObject vimProjection(const VimState &vim);

    // Deferred work plumbing. Work runs on a pool thread; `after` and the
    // reply land on the event thread. An empty request id means no reply
    // is owed (fire-and-forget journal writes).
    struct DeferredResult {
        bool ok = false;
        vb::ipc::Reply reply;
    };
    struct HistorySteps {
        QVector<history::Edit> changes;
        int cursor = 0;
        bool invalid = false;
        int applied = 0;
    };
    HistorySteps doHistorySteps(DocState *doc, int count, bool towardsRedo);
    void removeJournalPath(const QString &path);
    vb::ipc::Reply _persistJournalNow(const QJsonValue &id);
    void startJournalJob(const QJsonValue &id);
    void emitJournalPending();
    vb::ipc::Reply beginSaveInternal(const QString &docId, const QString &target, bool force,
                                     const QJsonValue &id, bool automatic);
    // `after` runs on the event thread before the reply is sent and may
    // replace it (replace-all decides its result on the event thread).
    vb::ipc::Reply _defer(QThreadPool &pool, const QJsonValue &id,
                          std::function<DeferredResult()> work,
                          std::function<std::optional<vb::ipc::Reply>(bool, const vb::ipc::Reply &)> after = {});
    void _finishDeferred(const QJsonValue &id, const vb::ipc::Reply &reply);
    void _noteWriteDone();

    DocState *findDoc(const QString &id);
    Snapshot snapshotOf(const DocState &doc) const;
    static Snapshot snapshotBlocks(const QVector<QString> &blocks, qint64 bytes);
    bool isDirty(const DocState &doc) const { return doc.stateId != doc.savedStateId; }

    // Apply sequential edits to the document and record one transaction.
    // Returns false when `edits` is empty (no state transition).
    bool applyTransaction(DocState *doc, const QVector<history::Edit> &edits,
                          int cursorBefore, int cursorAfter, bool standalone, bool vimSession);
    void breakGroup(DocState *doc);
    void afterMutation(DocState *doc);
    void restoreJournal(DocState *doc, const QString &fingerprint);
    void upsertJournal(const history::JournalEntry &entry);
    void scheduleJournalPersist();
    void loadJournalOnce();
    QString savedFingerprint(const DocState &doc);

    void refreshWatches();
    void checkExternal(const QString &docId, bool fromSave);
    void enterConflict(DocState *doc, const QString &id, const FileIdentity &identity);
    void autoSaveTick();
    vb::ipc::Reply beginSave(const QJsonObject &request, bool automatic);
    void spliceTracked(DocState *doc, int start, int end, const QString &text);
    void reconcileEndings(DocState *doc, int firstLine, int linesBefore, int linesAfter);
    void finishSaveSuccess(const QString &id, const QString &path, const Snapshot &snapshot,
                           const QVector<history::Transaction> &undo,
                           const QVector<history::Transaction> &redo,
                           const QString &fingerprint, qint64 historyVersion,
                           const FileIdentity &identity, const FileFormat &format);

    vb::ipc::Reply _ping(const QJsonObject &request);
    vb::ipc::Reply _setHistoryPath(const QJsonObject &request);
    vb::ipc::Reply _setUndoLimit(const QJsonObject &request);
    vb::ipc::Reply _setAutoSave(const QJsonObject &request);
    vb::ipc::Reply _createDoc(const QJsonObject &request);
    vb::ipc::Reply _open(const QJsonObject &request);
    vb::ipc::Reply _blobBegin(const QJsonObject &request);
    vb::ipc::Reply _blobChunk(const QJsonObject &request);
    vb::ipc::Reply _blobEnd(const QJsonObject &request);
    vb::ipc::Reply _edit(const QJsonObject &request);
    vb::ipc::Reply _vimKey(const QJsonObject &request);
    vb::ipc::Reply _vimPaste(const QJsonObject &request);
    vb::ipc::Reply _vimGet(const QJsonObject &request);
    vb::ipc::Reply _historyStep(const QJsonObject &request, bool redo);
    vb::ipc::Reply _replaceAll(const QJsonObject &request);
    vb::ipc::Reply _analyse(const QJsonObject &request);
    vb::ipc::Reply _stats(const QJsonObject &request);
    vb::ipc::Reply _findAll(const QJsonObject &request);
    vb::ipc::Reply _getRange(const QJsonObject &request);
    vb::ipc::Reply _save(const QJsonObject &request);
    vb::ipc::Reply _flushHistory(const QJsonObject &request);
    vb::ipc::Reply _conflictResolve(const QJsonObject &request);
    vb::ipc::Reply _setPosition(const QJsonObject &request);
    int applyRestoredPosition(DocState *doc, const QString &fingerprint);
    vb::ipc::Reply _drop(const QJsonObject &request);
};
