#include "texteditorbackendbridge.h"

#include "../src/service.h"

#include <vb/ipc/reply.h>

#include <QJsonArray>
#include <QJsonValue>
#include <QSet>
#include <QMetaObject>
#include <QQmlEngine>
#include <QThread>
#include <QtGlobal>

#include <unistd.h>

namespace vb::texteditorapp {

namespace {

constexpr int kMaxPendingRequests = 128;

QJSValue jsonToJsValue(QQmlEngine *engine, const QJsonValue &value)
{
    if (engine == nullptr)
        return QJSValue();
    switch (value.type()) {
    case QJsonValue::Null:
    case QJsonValue::Undefined:
        return QJSValue(QJSValue::NullValue);
    case QJsonValue::Bool:
        return QJSValue(value.toBool());
    case QJsonValue::Double:
        return QJSValue(value.toDouble());
    case QJsonValue::String:
        return QJSValue(value.toString());
    case QJsonValue::Array: {
        const QJsonArray array = value.toArray();
        QJSValue result = engine->newArray(static_cast<uint>(array.size()));
        for (qsizetype i = 0; i < array.size(); ++i)
            result.setProperty(static_cast<quint32>(i), jsonToJsValue(engine, array.at(i)));
        return result;
    }
    case QJsonValue::Object: {
        const QJsonObject object = value.toObject();
        QJSValue result = engine->newObject();
        for (auto it = object.constBegin(); it != object.constEnd(); ++it)
            result.setProperty(it.key(), jsonToJsValue(engine, it.value()));
        return result;
    }
    }
    return QJSValue(QJSValue::UndefinedValue);
}

QJSValue variantMapToJsValue(QQmlEngine *engine, const QVariantMap &map)
{
    return jsonToJsValue(engine, QJsonObject::fromVariantMap(map));
}

QJSValue variantToJsValue(QQmlEngine *engine, const QVariant &value)
{
    if (engine == nullptr)
        return QJSValue();
    switch (value.typeId()) {
    case QMetaType::Bool:
        return QJSValue(value.toBool());
    case QMetaType::Int:
    case QMetaType::UInt:
    case QMetaType::LongLong:
    case QMetaType::ULongLong:
    case QMetaType::Double:
    case QMetaType::Float:
        return QJSValue(value.toDouble());
    case QMetaType::QString:
        return QJSValue(value.toString());
    default:
        return QJSValue(QJSValue::UndefinedValue);
    }
}

void setDocumentMeta(QJSValue &object, const DocumentMeta &meta)
{
    object.setProperty(QStringLiteral("seq"), QJSValue(double(meta.seq)));
    object.setProperty(QStringLiteral("dirty"), QJSValue(meta.dirty));
    object.setProperty(QStringLiteral("canUndo"), QJSValue(meta.canUndo));
    object.setProperty(QStringLiteral("canRedo"), QJSValue(meta.canRedo));
    object.setProperty(QStringLiteral("undoDepth"), QJSValue(meta.undoDepth));
    object.setProperty(QStringLiteral("redoDepth"), QJSValue(meta.redoDepth));
    object.setProperty(QStringLiteral("length"), QJSValue(meta.length));
    object.setProperty(QStringLiteral("lines"), QJSValue(meta.lines));
    object.setProperty(QStringLiteral("bytes"), QJSValue(double(meta.bytes)));
    object.setProperty(QStringLiteral("conflict"), QJSValue(meta.conflict));
    object.setProperty(QStringLiteral("externalDiverged"), QJSValue(meta.externalDiverged));
    object.setProperty(QStringLiteral("encoding"), QJSValue(meta.encoding));
    object.setProperty(QStringLiteral("bom"), QJSValue(meta.bom));
    object.setProperty(QStringLiteral("newline"), QJSValue(meta.newline));
    object.setProperty(QStringLiteral("formatValid"), QJSValue(meta.formatValid));
    object.setProperty(QStringLiteral("mixedNewlines"), QJSValue(meta.mixedNewlines));
}

QJSValue statsToJsValue(QQmlEngine *engine, const DocumentStats &stats)
{
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("lines"), QJSValue(double(stats.lines)));
    object.setProperty(QStringLiteral("words"), QJSValue(double(stats.words)));
    object.setProperty(QStringLiteral("bytes"), QJSValue(double(stats.bytes)));
    object.setProperty(QStringLiteral("longestLine"), QJSValue(stats.longestLine));
    object.setProperty(QStringLiteral("columns"), QJSValue(stats.columns));
    object.setProperty(QStringLiteral("tabs"), QJSValue(stats.tabs));
    return object;
}

QJSValue vimToJsValue(QQmlEngine *engine, const VimProjection &vim)
{
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("mode"), QJSValue(vim.mode));
    object.setProperty(QStringLiteral("cursor"), QJSValue(vim.cursor));
    object.setProperty(QStringLiteral("anchor"), QJSValue(vim.anchor));
    object.setProperty(QStringLiteral("count"), QJSValue(vim.count));
    object.setProperty(QStringLiteral("operator"), QJSValue(vim.op));
    object.setProperty(QStringLiteral("opCount"), QJSValue(vim.opCount));
    object.setProperty(QStringLiteral("pending"), QJSValue(vim.pending));
    object.setProperty(QStringLiteral("pendingArg"), QJSValue(vim.pendingArg));
    object.setProperty(QStringLiteral("desiredColumn"), QJSValue(vim.desiredColumn));
    object.setProperty(QStringLiteral("registerName"), QJSValue(vim.registerName));
    object.setProperty(QStringLiteral("register"), QJSValue(vim.registerText));
    object.setProperty(QStringLiteral("registerLinewise"), QJSValue(vim.registerLinewise));
    object.setProperty(QStringLiteral("command"), QJSValue(vim.command));
    object.setProperty(QStringLiteral("commandCursor"), QJSValue(vim.commandCursor));
    object.setProperty(QStringLiteral("commandPrefix"), QJSValue(vim.commandPrefix));
    object.setProperty(QStringLiteral("lastSearch"), QJSValue(vim.lastSearch));
    object.setProperty(QStringLiteral("lastSearchDirection"), QJSValue(vim.lastSearchDirection));
    object.setProperty(QStringLiteral("highlightSearch"), QJSValue(vim.highlightSearch));
    object.setProperty(QStringLiteral("replace"), QJSValue(vim.replace));
    object.setProperty(QStringLiteral("yankSerial"), QJSValue(vim.yankSerial));
    object.setProperty(QStringLiteral("message"), QJSValue(vim.message));
    return object;
}

QJSValue changesToJsValue(QQmlEngine *engine, const QVector<EditChange> &changes)
{
    QJSValue array = engine->newArray(static_cast<uint>(changes.size()));
    for (qsizetype i = 0; i < changes.size(); ++i) {
        const EditChange &change = changes.at(i);
        QJSValue entry = engine->newArray(3);
        entry.setProperty(0, QJSValue(change.offset));
        entry.setProperty(1, QJSValue(change.removedLength));
        entry.setProperty(2, QJSValue(change.inserted));
        array.setProperty(static_cast<quint32>(i), entry);
    }
    return array;
}

QJSValue replyToJsValue(QQmlEngine *engine, const DocumentReply &r)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    // This mirrors documentReplyToJsonObject without building JSON first.
    // Keep the two in step.
    switch (r.kind) {
    case DocumentReplyKind::Pending:
    case DocumentReplyKind::Empty:
    case DocumentReplyKind::Error:
        return out;
    case DocumentReplyKind::Ping:
        out.setProperty(QStringLiteral("protocol"), QJSValue(r.protocol));
        out.setProperty(QStringLiteral("version"), QJSValue(r.version));
        out.setProperty(QStringLiteral("busy"), QJSValue(r.busy));
        return out;
    case DocumentReplyKind::State:
        setDocumentMeta(out, r.meta);
        if (r.hasCursor)
            out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        return out;
    case DocumentReplyKind::UndoLimit:
        out.setProperty(QStringLiteral("limit"), QJSValue(r.limit));
        return out;
    case DocumentReplyKind::AutoSave:
        out.setProperty(QStringLiteral("enabled"), QJSValue(r.enabled));
        out.setProperty(QStringLiteral("intervalMs"), QJSValue(r.intervalMs));
        return out;
    case DocumentReplyKind::BlobLength:
        out.setProperty(QStringLiteral("length"), QJSValue(r.length));
        return out;
    case DocumentReplyKind::BlobSaved:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        out.setProperty(QStringLiteral("savedHash"), QJSValue(r.savedHash));
        return out;
    case DocumentReplyKind::BlobText:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        out.setProperty(QStringLiteral("hash"), QJSValue(r.hash));
        return out;
    case DocumentReplyKind::Edit:
        setDocumentMeta(out, r.meta);
        // A stale edit no longer matched the text and was not applied.
        if (r.stale)
            out.setProperty(QStringLiteral("stale"), QJSValue(true));
        else
            out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        return out;
    case DocumentReplyKind::VimKey:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("changes"), changesToJsValue(engine, r.changes));
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        out.setProperty(QStringLiteral("selectionStart"), QJSValue(r.selectionStart));
        out.setProperty(QStringLiteral("selectionEnd"), QJSValue(r.selectionEnd));
        out.setProperty(QStringLiteral("linewise"), QJSValue(r.linewise));
        out.setProperty(QStringLiteral("edited"), QJSValue(r.edited));
        out.setProperty(QStringLiteral("vim"), vimToJsValue(engine, r.vim));
        if (r.hasClipboard)
            out.setProperty(QStringLiteral("clipboard"), QJSValue(r.clipboard));
        if (r.action) {
            QJSValue action = engine->newObject();
            action.setProperty(QStringLiteral("type"), QJSValue(r.action->type));
            if (r.action->type == QLatin1String("saveAs")
                || r.action->type == QLatin1String("open"))
                action.setProperty(QStringLiteral("path"), QJSValue(r.action->path));
            if (r.action->type == QLatin1String("quit"))
                action.setProperty(QStringLiteral("force"), QJSValue(r.action->force));
            if (r.action->type == QLatin1String("option")) {
                action.setProperty(QStringLiteral("name"), QJSValue(r.action->name));
                action.setProperty(QStringLiteral("value"), variantToJsValue(engine, r.action->value));
            }
            out.setProperty(QStringLiteral("action"), action);
        }
        return out;
    case DocumentReplyKind::VimPaste:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("changes"), changesToJsValue(engine, r.changes));
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        out.setProperty(QStringLiteral("selectionStart"), QJSValue(r.selectionStart));
        out.setProperty(QStringLiteral("selectionEnd"), QJSValue(r.selectionEnd));
        out.setProperty(QStringLiteral("vim"), vimToJsValue(engine, r.vim));
        return out;
    case DocumentReplyKind::VimGet:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("vim"), vimToJsValue(engine, r.vim));
        out.setProperty(QStringLiteral("vimActive"), QJSValue(r.vimActive));
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        return out;
    case DocumentReplyKind::History:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("changes"), changesToJsValue(engine, r.changes));
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        out.setProperty(QStringLiteral("invalid"), QJSValue(r.invalid));
        out.setProperty(QStringLiteral("applied"), QJSValue(r.applied));
        if (r.hasMessage)
            out.setProperty(QStringLiteral("message"), QJSValue(r.message));
        return out;
    case DocumentReplyKind::ReplaceAll:
        if (r.hasMeta)
            setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("count"), QJSValue(r.count));
        out.setProperty(QStringLiteral("stale"), QJSValue(r.stale));
        // Too many replacements to list: the UI fetches the whole text instead.
        out.setProperty(QStringLiteral("changes"),
                        r.needsFetch ? engine->newArray(0) : changesToJsValue(engine, r.changes));
        out.setProperty(QStringLiteral("cursor"), QJSValue(r.cursor));
        if (r.needsFetch)
            out.setProperty(QStringLiteral("needsFetch"), QJSValue(true));
        return out;
    case DocumentReplyKind::Analyse:
        out.setProperty(QStringLiteral("revision"), QJSValue(r.revision));
        if (r.stale) {
            out.setProperty(QStringLiteral("stale"), QJSValue(true));
            return out;
        }
        out.setProperty(QStringLiteral("seq"), QJSValue(double(r.seq)));
        if (r.hasStats)
            out.setProperty(QStringLiteral("stats"), statsToJsValue(engine, r.stats));
        if (r.hasWords)
            out.setProperty(QStringLiteral("words"), QJSValue(double(r.words)));
        if (r.hasMarks) {
            QJSValue marks = engine->newArray(static_cast<uint>(r.marks.size()));
            for (qsizetype i = 0; i < r.marks.size(); ++i)
                marks.setProperty(static_cast<quint32>(i), QJSValue(r.marks.at(i)));
            out.setProperty(QStringLiteral("marks"), marks);
        }
        if (r.hasRuns) {
            QJSValue runs = engine->newArray(static_cast<uint>(r.runs.size()));
            for (qsizetype i = 0; i < r.runs.size(); ++i) {
                const DiffRunValue &run = r.runs.at(i);
                // Runs are [start, end, kind] triples to keep large replies small.
                QJSValue entry = engine->newArray(3);
                entry.setProperty(0, QJSValue(run.start));
                entry.setProperty(1, QJSValue(run.end));
                entry.setProperty(2, QJSValue(run.kind));
                runs.setProperty(static_cast<quint32>(i), entry);
            }
            out.setProperty(QStringLiteral("runs"), runs);
        }
        return out;
    case DocumentReplyKind::Stats:
        if (r.stale) {
            out.setProperty(QStringLiteral("stale"), QJSValue(true));
            return out;
        }
        out.setProperty(QStringLiteral("seq"), QJSValue(double(r.seq)));
        out.setProperty(QStringLiteral("stats"), statsToJsValue(engine, r.stats));
        out.setProperty(QStringLiteral("digest"), QJSValue(r.digest));
        return out;
    case DocumentReplyKind::FindAll: {
        out.setProperty(QStringLiteral("revision"), QJSValue(r.revision));
        if (r.stale)
            out.setProperty(QStringLiteral("stale"), QJSValue(true));
        else
            out.setProperty(QStringLiteral("seq"), QJSValue(double(r.seq)));
        QJSValue matches = engine->newArray(static_cast<uint>(r.matches.size()));
        for (qsizetype i = 0; i < r.matches.size(); ++i) {
            const MatchSpan &match = r.matches.at(i);
            QJSValue entry = engine->newArray(2);
            entry.setProperty(0, QJSValue(match.start));
            entry.setProperty(1, QJSValue(match.length));
            matches.setProperty(static_cast<quint32>(i), entry);
        }
        out.setProperty(QStringLiteral("matches"), matches);
        return out;
    }
    case DocumentReplyKind::GetRange:
        out.setProperty(QStringLiteral("seq"), QJSValue(double(r.seq)));
        out.setProperty(QStringLiteral("start"), QJSValue(r.rangeStart));
        out.setProperty(QStringLiteral("end"), QJSValue(r.rangeEnd));
        out.setProperty(QStringLiteral("text"), QJSValue(r.rangeText));
        out.setProperty(QStringLiteral("length"), QJSValue(r.rangeLength));
        return out;
    case DocumentReplyKind::Save:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("path"), QJSValue(r.savePath));
        out.setProperty(QStringLiteral("bytes"), QJSValue(double(r.saveBytes)));
        return out;
    case DocumentReplyKind::SaveSkipped:
        out.setProperty(QStringLiteral("skipped"), QJSValue(true));
        return out;
    case DocumentReplyKind::Journal:
        if (r.hasBytes)
            out.setProperty(QStringLiteral("bytes"), QJSValue(double(r.bytes)));
        return out;
    case DocumentReplyKind::ConflictKeep:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("vim"), vimToJsValue(engine, r.vim));
        return out;
    case DocumentReplyKind::ConflictReload:
        setDocumentMeta(out, r.meta);
        out.setProperty(QStringLiteral("needsFetch"), QJSValue(true));
        out.setProperty(QStringLiteral("cursor"), QJSValue(0));
        out.setProperty(QStringLiteral("vim"), vimToJsValue(engine, r.vim));
        return out;
    }
    return out;
}

QJSValue eventToJsValue(QQmlEngine *engine, const DocumentEvent &event)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    switch (event.kind) {
    case DocumentEvent::Kind::JournalPending:
        out.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("journal")));
        out.setProperty(QStringLiteral("pending"), QJSValue(event.pending));
        break;
    case DocumentEvent::Kind::Conflict:
        out.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("conflict")));
        out.setProperty(QStringLiteral("doc"), QJSValue(event.doc));
        out.setProperty(QStringLiteral("path"), QJSValue(event.path));
        out.setProperty(QStringLiteral("dirty"), QJSValue(event.dirty));
        break;
    case DocumentEvent::Kind::SaveError:
        out.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("saveError")));
        out.setProperty(QStringLiteral("doc"), QJSValue(event.doc));
        out.setProperty(QStringLiteral("message"), QJSValue(event.message));
        break;
    }
    return out;
}

struct ServiceOwner : QObject {
    ::Service *service = nullptr;

    ~ServiceOwner() override
    {
        delete service;
        service = nullptr;
    }

    QString busyDetail()
    {
        return service != nullptr && service->busy()
            ? QStringLiteral("unsaved changes") : QString();
    }

    int workerCount() const
    {
        return service != nullptr ? service->workerCount() : 0;
    }
};

} // namespace

TextEditorBackendBridge::TextEditorBackendBridge(QObject *parent)
    : QObject(parent)
{
}

TextEditorBackendBridge::~TextEditorBackendBridge()
{
    _restartRequested = false;
    if (_thread != nullptr && _thread->isRunning()) {
        _thread->quit();
        _thread->wait();
    }
}

QString TextEditorBackendBridge::busyDetail() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return {};
    auto *owner = static_cast<ServiceOwner *>(_worker);
    if (QThread::currentThread() == _thread)
        return owner->busyDetail();
    QString detail;
    QMetaObject::invokeMethod(owner, [owner, &detail] {
        detail = owner->busyDetail();
    }, Qt::BlockingQueuedConnection);
    return detail;
}

int TextEditorBackendBridge::workerCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return 0;
    auto *owner = static_cast<ServiceOwner *>(_worker);
    if (QThread::currentThread() == _thread)
        return owner->workerCount();
    int count = 0;
    QMetaObject::invokeMethod(owner, [owner, &count] {
        count = owner->workerCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

QString TextEditorBackendBridge::idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString TextEditorBackendBridge::idKey(double id)
{
    return QString::number(qint64(id));
}

void TextEditorBackendBridge::start()
{
    if (!_acceptingRequests)
        return;
    if (_stopping) {
        _restartRequested = true;
        return;
    }
    if (_thread != nullptr && _thread->isRunning())
        return;
    if (_starting)
        return;
    _starting = true;
    _failed = false;
    _failure.clear();
    _lastError.clear();
    emit stateChanged();

    _thread = new QThread(this);
    auto *owner = new ServiceOwner;
    _worker = owner;
    _worker->moveToThread(_thread);
    connect(_thread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_thread, &QThread::finished, this, &TextEditorBackendBridge::onThreadFinished,
            Qt::QueuedConnection);
    _thread->start();

    QObject *worker = _worker;
    QPointer<TextEditorBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, worker] {
        if (!guard)
            return;
        auto *serviceOwner = static_cast<ServiceOwner *>(worker);
        auto *service = new ::Service(serviceOwner);
        serviceOwner->service = service;
        guard->_service = service;
        service->setResponder([guard, service](QJsonValue id, const DocumentReply &reply) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard, id, reply] {
                if (guard)
                    guard->deliverReply(id, reply);
            }, Qt::QueuedConnection);
            if (service->shutdownRequested()) {
                QMetaObject::invokeMethod(target, [guard] {
                    if (guard)
                        guard->finishStop();
                }, Qt::QueuedConnection);
            }
        });
        service->setEventSink([guard](const DocumentEvent &event) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard, event] {
                if (guard)
                    guard->deliverEvent(event);
            }, Qt::QueuedConnection);
        });
        service->setDrained([guard] {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard] {
                if (guard)
                    guard->finishStop();
            }, Qt::QueuedConnection);
        });
        QObject *target = guard.data();
        if (target != nullptr) {
            QMetaObject::invokeMethod(target, [guard] {
                if (guard)
                    guard->onServiceReady();
            }, Qt::QueuedConnection);
        }
    }, Qt::QueuedConnection);
}

void TextEditorBackendBridge::onServiceReady()
{
    if (!_starting || _stopping || _service == nullptr)
        return;
    _starting = false;
    _ready = true;
    _failed = false;
    _failure.clear();
    emit stateChanged();

    const std::deque<Queued> queued = std::move(_queue);
    _queue.clear();
    for (const Queued &entry : queued) {
        if (_pending.contains(idKey(entry.id)))
            dispatch(entry.request, QJsonValue(entry.id));
    }

    const QJsonArray commands{
        QStringLiteral("ping"), QStringLiteral("setHistoryPath"),
        QStringLiteral("setUndoLimit"), QStringLiteral("setAutoSave"),
        QStringLiteral("createDoc"), QStringLiteral("open"),
        QStringLiteral("blobBegin"), QStringLiteral("blobChunk"),
        QStringLiteral("blobEnd"), QStringLiteral("edit"),
        QStringLiteral("vimKey"), QStringLiteral("vimPaste"),
        QStringLiteral("vimGet"), QStringLiteral("vimSetEnabled"),
        QStringLiteral("undo"), QStringLiteral("redo"),
        QStringLiteral("replaceAll"), QStringLiteral("analyse"),
        QStringLiteral("stats"), QStringLiteral("findAll"),
        QStringLiteral("getRange"), QStringLiteral("save"),
        QStringLiteral("flushHistory"), QStringLiteral("conflictResolve"),
        QStringLiteral("setPosition"), QStringLiteral("drop"),
        QStringLiteral("shutdown")};
    const QVariantMap ready{
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 2},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"), commands.toVariantList()},
    };
    emit event(variantMapToJsValue(_engine, ready));
}

void TextEditorBackendBridge::stop(const QString &shutdownCommand)
{
    _restartRequested = false;
    if (_stopping)
        return;
    if (_thread == nullptr || !_thread->isRunning()) {
        _ready = false;
        _starting = false;
        _failed = false;
        _failure.clear();
        emit stateChanged();
        failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));
        return;
    }
    _stopping = true;
    const bool wasReady = _ready;
    _ready = false;
    _starting = false;
    _failed = false;
    _failure.clear();
    emit stateChanged();
    failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));

    QObject *worker = _worker;
    QPointer<TextEditorBackendBridge> guard(this);
    if (worker != nullptr) {
        QMetaObject::invokeMethod(worker, [guard, worker, wasReady, shutdownCommand] {
            if (!guard)
                return;
            auto *owner = static_cast<ServiceOwner *>(worker);
            ::Service *service = owner->service;
            if (service == nullptr)
                return;
            if (wasReady && !shutdownCommand.isEmpty()) {
                DocumentRequest request;
                request.rawCommand = shutdownCommand;
                request.command = shutdownCommand == QLatin1String("shutdown")
                    ? DocumentCommand::Shutdown : DocumentCommand::Unknown;
                const DocumentReply reply = service->handle(request, QJsonValue(0));
                Q_UNUSED(reply)
                if (service->shutdownRequested()) {
                    QObject *target = guard.data();
                    if (target != nullptr) {
                        QMetaObject::invokeMethod(target, [guard] {
                            if (guard)
                                guard->finishStop();
                        }, Qt::QueuedConnection);
                    }
                }
            } else {
                service->requestEof();
            }
        }, Qt::QueuedConnection);
    }
    QTimer::singleShot(3000, this, [guard] {
        if (guard)
            guard->finishStop();
    });
}

void TextEditorBackendBridge::finishStop()
{
    if (!_stopping)
        return;
    if (_thread != nullptr && _thread->isRunning()) {
        _thread->quit();
        return;
    }
    if (_thread == nullptr)
        onThreadFinished();
}

void TextEditorBackendBridge::onThreadFinished()
{
    _worker = nullptr;
    _service = nullptr;
    if (_thread != nullptr) {
        _thread->deleteLater();
        _thread = nullptr;
    }
    const bool wasStopping = _stopping;
    _stopping = false;
    emit stateChanged();
    if (_restartRequested) {
        _restartRequested = false;
        start();
    } else if (wasStopping) {
        _ready = false;
        _starting = false;
    }
}

double TextEditorBackendBridge::request(const QString &command, const QVariantMap &args,
                                        const QJSValue &onOk, const QJSValue &onFail,
                                        const QJSValue &onEvent, const QJSValue &owner)
{
    if (!_acceptingRequests)
        return 0;
    if (_stopping && !_restartRequested) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("backend-stopping")},
                {QStringLiteral("message"), QStringLiteral("The native backend is closing.")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }
    const double id = _nextId++;
    const QString key = idKey(id);
    const bool cancelRead = !command.isEmpty() && command == _cancelReadCommand;
    const bool cancelOperation = !command.isEmpty() && command == _cancelOperationCommand;
    const int limit = _ready
        ? (cancelOperation ? kMaxPendingRequests * 3
                           : (cancelRead ? kMaxPendingRequests * 2 : kMaxPendingRequests))
        : kMaxPendingRequests;
    if (_pending.size() >= limit) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("busy")},
                {QStringLiteral("message"), QStringLiteral("The native request queue is full")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }
    const DocumentRequest request = documentRequestFromVariant(command, args);

    Pending pending;
    pending.onOk = onOk;
    pending.onFail = onFail;
    pending.onEvent = onEvent;
    pending.owner = owner;
    if (!cancelRead)
        pending.replaceKey = args.value(QStringLiteral("replaceKey")).toString();
    _pending.insert(key, pending);

    if (_ready && _service != nullptr) {
        dispatch(request, QJsonValue(id));
        return id;
    }
    if (!_starting && !_stopping && (_thread == nullptr || !_thread->isRunning()))
        start();
    _queue.push_back(Queued{id, request});
    return id;
}

void TextEditorBackendBridge::dispatch(const DocumentRequest &request, const QJsonValue &id)
{
    if (_worker == nullptr || _service == nullptr)
        return;
    QObject *worker = _worker;
    ::Service *service = _service;
    QPointer<TextEditorBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, service, request, id] {
        if (!guard || service == nullptr)
            return;
        const DocumentReply reply = service->handle(request, id);
        if (reply.kind != DocumentReplyKind::Pending) {
            QObject *target = guard.data();
            if (target != nullptr) {
                QMetaObject::invokeMethod(target, [guard, id, reply] {
                    if (guard)
                        guard->deliverReply(id, reply);
                }, Qt::QueuedConnection);
            }
        }
        if (service->shutdownRequested()) {
            QObject *target = guard.data();
            if (target != nullptr) {
                QMetaObject::invokeMethod(target, [guard] {
                    if (guard)
                        guard->finishStop();
                }, Qt::QueuedConnection);
            }
        }
    }, Qt::QueuedConnection);
}

void TextEditorBackendBridge::deliverReply(const QJsonValue &id, const DocumentReply &reply)
{
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (reply.kind != DocumentReplyKind::Error) {
        if (pending.onOk.isCallable() && _engine != nullptr)
            pending.onOk.call(QJSValueList{replyToJsValue(_engine, reply)});
        return;
    }
    if (pending.onFail.isCallable() && _engine != nullptr) {
        QVariantMap error;
        error.insert(QStringLiteral("code"),
                     reply.error.code.isEmpty() ? QStringLiteral("failed") : reply.error.code);
        error.insert(QStringLiteral("message"),
                     reply.error.message.isEmpty() ? QStringLiteral("The operation failed")
                                                   : reply.error.message);
        pending.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
    }
}

void TextEditorBackendBridge::deliverEvent(const DocumentEvent &eventData)
{
    emit event(eventToJsValue(_engine, eventData));
}

void TextEditorBackendBridge::release(const QJSValue &owner)
{
    QSet<QString> cancelKeys;
    for (auto it = _pending.begin(); it != _pending.end();) {
        if (it->owner.strictlyEquals(owner)) {
            if (!it->replaceKey.isEmpty())
                cancelKeys.insert(it->replaceKey);
            it = _pending.erase(it);
        } else {
            ++it;
        }
    }
    for (auto it = _queue.begin(); it != _queue.end();) {
        if (!_pending.contains(idKey(it->id)))
            it = _queue.erase(it);
        else
            ++it;
    }
    if (!_ready || _cancelReadCommand.isEmpty())
        return;
    for (const Pending &pending : _pending) {
        if (!pending.replaceKey.isEmpty())
            cancelKeys.remove(pending.replaceKey);
    }
    const QJSValue none;
    for (const QString &key : cancelKeys)
        request(_cancelReadCommand, QVariantMap{{QStringLiteral("replaceKey"), key}},
                none, none, none, none);
}

bool TextEditorBackendBridge::withdraw(double id)
{
    const QString key = idKey(id);
    for (auto it = _queue.begin(); it != _queue.end(); ++it) {
        if (idKey(it->id) != key)
            continue;
        _queue.erase(it);
        auto pending = _pending.find(key);
        if (pending != _pending.end()) {
            const Pending entry = pending.value();
            _pending.erase(pending);
            if (entry.onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("cancelled")},
                    {QStringLiteral("message"), QStringLiteral("The operation was cancelled.")},
                };
                entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
        }
        return true;
    }
    return false;
}

void TextEditorBackendBridge::failAll(const QString &code, const QString &message)
{
    const QHash<QString, Pending> pending = _pending;
    _pending.clear();
    _queue.clear();
    for (const Pending &entry : pending) {
        if (entry.onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), code},
                {QStringLiteral("message"), message},
            };
            entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
    }
}

} // namespace vb::texteditorapp
