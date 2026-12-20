#pragma once

#include "backendtypes.h"
#include "document.h"
#include "history.h"
#include "vim.h"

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
    // The event context is the QObject whose thread owns this service:
    // its timer, file watcher and deferred completions all run there.
    // A null context means the application object (the stdio harness,
    // where the application thread is the event thread). The in-process
    // bridge passes a context living on its dedicated service thread so
    // the GUI thread never runs service work.
    explicit Service(QObject *eventContext = nullptr);
    ~Service();

    using Responder = std::function<void(QJsonValue id, DocumentReply reply)>;
    void setResponder(Responder responder) { _respond = std::move(responder); }
    using EventSink = std::function<void(const DocumentEvent &)>;
    void setEventSink(EventSink sink) { _events = std::move(sink); }
    void setDrained(std::function<void()> drained) { _drained = std::move(drained); }
    void requestEof();

    DocumentReply handle(const DocumentRequest &request, const QJsonValue &id = {});
    bool shutdownRequested() const { return _shutdown; }
    // Any document whose live state is not its saved state, or a write in
    // flight that could still change that answer. The update guard reads
    // this through AppControl1.Status.
    bool busy();
    int workerCount() const;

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
        // reconciled on every mutation. One byte per separator. Empty
        // for uniform files and frontend-originated documents.
        QByteArray endings;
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
    QObject *_eventContext = nullptr;

    static QString docId(const DocumentRequest &request, bool *ok);
    static DocumentStats statsObject(const DocumentStats &stats);
    static DocumentMeta stateMeta(const DocState &doc);
    static QVector<EditChange> changesJson(const QVector<history::Edit> &edits);
    static VimProjection vimProjection(const VimState &vim);

    // Deferred work plumbing. Work runs on a pool thread; `after` and the
    // reply land on the event thread. An empty request id means no reply
    // is owed (fire-and-forget journal writes).
    struct DeferredResult {
        bool ok = false;
        DocumentReply reply;
    };
    struct HistorySteps {
        QVector<history::Edit> changes;
        int cursor = 0;
        bool invalid = false;
        int applied = 0;
    };
    HistorySteps doHistorySteps(DocState *doc, int count, bool towardsRedo);
    void removeJournalPath(const QString &path);
    DocumentReply _persistJournalNow(const QJsonValue &id);
    void startJournalJob(const QJsonValue &id);
    void emitJournalPending();
    DocumentReply beginSaveInternal(const QString &docId, const QString &target, bool force,
                                    const QJsonValue &id, bool automatic);
    // `after` runs on the event thread before the reply is sent and may
    // replace it (replace-all decides its result on the event thread).
    DocumentReply _defer(QThreadPool &pool, const QJsonValue &id,
                         std::function<DeferredResult()> work,
                         std::function<std::optional<DocumentReply>(bool, const DocumentReply &)> after = {});
    void _finishDeferred(const QJsonValue &id, const DocumentReply &reply);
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
    DocumentReply beginSave(const DocumentRequest &request, bool automatic);
    void spliceTracked(DocState *doc, int start, int end, const QString &text);
    void reconcileEndings(DocState *doc, int firstLine, int linesBefore, int linesAfter);
    void finishSaveSuccess(const QString &id, const QString &path, const Snapshot &snapshot,
                           const QVector<history::Transaction> &undo,
                           const QVector<history::Transaction> &redo,
                           const QString &fingerprint, qint64 historyVersion,
                           const FileIdentity &identity, const FileFormat &format);

    DocumentReply _ping(const DocumentRequest &request);
    DocumentReply _setHistoryPath(const DocumentRequest &request);
    DocumentReply _setUndoLimit(const DocumentRequest &request);
    DocumentReply _setAutoSave(const DocumentRequest &request);
    DocumentReply _createDoc(const DocumentRequest &request);
    DocumentReply _open(const DocumentRequest &request);
    DocumentReply _blobBegin(const DocumentRequest &request);
    DocumentReply _blobChunk(const DocumentRequest &request);
    DocumentReply _blobEnd(const DocumentRequest &request);
    DocumentReply _edit(const DocumentRequest &request);
    DocumentReply _vimKey(const DocumentRequest &request);
    DocumentReply _vimPaste(const DocumentRequest &request);
    DocumentReply _vimGet(const DocumentRequest &request);
    DocumentReply _historyStep(const DocumentRequest &request, bool redo);
    DocumentReply _replaceAll(const DocumentRequest &request);
    DocumentReply _analyse(const DocumentRequest &request);
    DocumentReply _stats(const DocumentRequest &request);
    DocumentReply _findAll(const DocumentRequest &request);
    DocumentReply _getRange(const DocumentRequest &request);
    DocumentReply _save(const DocumentRequest &request);
    DocumentReply _flushHistory(const DocumentRequest &request);
    DocumentReply _conflictResolve(const DocumentRequest &request);
    DocumentReply _setPosition(const DocumentRequest &request);
    int applyRestoredPosition(DocState *doc, const QString &fingerprint);
    DocumentReply _drop(const DocumentRequest &request);
};
