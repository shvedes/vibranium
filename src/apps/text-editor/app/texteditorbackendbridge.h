#pragma once

// In-process host for the Text Editor document Service. The Service runs on
// a dedicated worker thread inside the GUI process; QML reaches it through
// the request/event surface NativeBackend exposed.

#include "../src/backendtypes.h"

#include <QHash>
#include <QJSValue>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QTimer>
#include <QVariant>
#include <QVariantMap>
#include <QtQml/qqmlregistration.h>

#include <deque>

class QThread;
class QQmlEngine;
class QJSEngine;
class Service;

namespace vb::texteditorapp {

class TextEditorBackendBridge : public QObject {
    Q_OBJECT
    QML_NAMED_ELEMENT(TextEditorNativeBackend)
    QML_SINGLETON
    Q_PROPERTY(bool ready READ ready NOTIFY stateChanged)
    Q_PROPERTY(bool starting READ starting NOTIFY stateChanged)
    Q_PROPERTY(bool stopping READ stopping NOTIFY stateChanged)
    Q_PROPERTY(bool acceptingRequests READ acceptingRequests WRITE setAcceptingRequests NOTIFY stateChanged)
    Q_PROPERTY(bool failed READ failed NOTIFY stateChanged)
    Q_PROPERTY(QString failure READ failure NOTIFY stateChanged)
    Q_PROPERTY(QString lastError READ lastError NOTIFY stateChanged)
    Q_PROPERTY(bool available READ available NOTIFY stateChanged)
    Q_PROPERTY(QString cancelReadCommand READ cancelReadCommand WRITE setCancelReadCommand NOTIFY stateChanged)
    Q_PROPERTY(QString cancelOperationCommand READ cancelOperationCommand WRITE setCancelOperationCommand NOTIFY stateChanged)

public:
    explicit TextEditorBackendBridge(QObject *parent = nullptr);
    ~TextEditorBackendBridge() override;
    static TextEditorBackendBridge *create(QQmlEngine *engine,
                                           QJSEngine *scriptEngine);

    void setEngine(QQmlEngine *engine) { _engine = engine; }

    bool ready() const { return _ready; }
    bool starting() const { return _starting; }
    bool stopping() const { return _stopping; }
    bool acceptingRequests() const { return _acceptingRequests; }
    void setAcceptingRequests(bool accepting) { _acceptingRequests = accepting; }
    bool failed() const { return _failed; }
    QString failure() const { return _failure; }
    QString lastError() const { return _lastError; }
    bool available() const { return _ready || _starting; }
    QString cancelReadCommand() const { return _cancelReadCommand; }
    void setCancelReadCommand(const QString &command) { _cancelReadCommand = command; }
    QString cancelOperationCommand() const { return _cancelOperationCommand; }
    void setCancelOperationCommand(const QString &command) { _cancelOperationCommand = command; }

    Q_INVOKABLE void start();
    Q_INVOKABLE void stop(const QString &shutdownCommand);

    // Typed document API: QML calls these named methods instead of building
    // command strings and argument maps at the bridge boundary.
    Q_INVOKABLE double setHistoryPath(const QString &path);
    Q_INVOKABLE double setUndoLimit(int limit, const QString &docId,
                                    const QJSValue &onOk);
    Q_INVOKABLE double setAutoSave(bool enabled);
    Q_INVOKABLE double blobBegin(const QString &docId, const QString &kind,
                                 int length, const QString &path);
    Q_INVOKABLE double blobChunk(const QString &docId, const QString &kind,
                                 const QString &text);
    Q_INVOKABLE double blobEnd(const QString &docId, const QString &kind,
                               bool clean, const QJSValue &onOk,
                               const QJSValue &onFail);
    Q_INVOKABLE double createDoc(const QString &docId, const QString &path,
                                 const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double openDoc(const QString &docId, const QString &path,
                               const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double editDoc(const QString &docId, qint64 baseSeq,
                               int start, int end, const QString &removed,
                               const QString &text, int cursorBefore,
                               int cursorAfter, bool standalone,
                               const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double vimKey(const QString &docId, const QString &key,
                              int cursor, bool hasCursor, int viewTopLine,
                              int viewBottomLine, const QJSValue &onOk,
                              const QJSValue &onFail);
    Q_INVOKABLE double vimPaste(const QString &docId, const QString &text,
                                int cursor, bool hasCursor,
                                const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double vimGet(const QString &docId, int cursor, bool hasCursor,
                              const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double vimSetEnabled(const QString &docId, bool enabled,
                                     const QVariant &cursor,
                                     const QJSValue &onOk,
                                     const QJSValue &onFail);
    Q_INVOKABLE double historyStep(const QString &docId, int count,
                                   bool towardsRedo, const QJSValue &onOk,
                                   const QJSValue &onFail);
    Q_INVOKABLE double replaceAll(const QString &docId, const QString &query,
                                  const QString &replacement, bool matchCase,
                                  int cursor, const QJSValue &onOk,
                                  const QJSValue &onFail);
    Q_INVOKABLE double analyse(const QString &docId, int revision, bool count,
                               bool diff, const QString &format,
                               const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double findAll(const QString &docId, const QString &query,
                               bool matchCase, int limit, int revision,
                               const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double getRange(const QString &docId, int start, int end,
                                const QJSValue &onOk, const QJSValue &onFail);
    Q_INVOKABLE double saveDoc(const QString &docId, const QString &path,
                               bool force, const QJSValue &onOk,
                               const QJSValue &onFail);
    Q_INVOKABLE double flushHistory(const QString &docId, const QJSValue &onOk,
                                    const QJSValue &onFail);
    Q_INVOKABLE double conflictResolve(const QString &docId,
                                       const QString &action,
                                       const QString &path,
                                       const QJSValue &onOk,
                                       const QJSValue &onFail);
    Q_INVOKABLE double reportPosition(const QString &docId, int line);
    Q_INVOKABLE double dropDoc(const QString &docId);

    Q_INVOKABLE void release(const QJSValue &owner);
    Q_INVOKABLE bool withdraw(double id);
    QString busyDetail() const;
    int workerCount() const;

signals:
    void event(const QJSValue &payload);
    void stateChanged();

private:
    struct Pending {
        QJSValue onOk;
        QJSValue onFail;
        QJSValue onEvent;
        QJSValue owner;
        QString replaceKey;
    };
    struct Queued {
        double id = 0;
        DocumentRequest request;
    };

    static QString idKey(const QJsonValue &id);
    static QString idKey(double id);
    double request(const QString &command, const QVariantMap &args,
                   const QJSValue &onOk, const QJSValue &onFail,
                   const QJSValue &onEvent, const QJSValue &owner);
    void dispatch(const DocumentRequest &request, const QJsonValue &id);
    void deliverReply(const QJsonValue &id, const DocumentReply &reply);
    void deliverEvent(const DocumentEvent &event);
    void failAll(const QString &code, const QString &message);
    void onServiceReady();
    void finishStop();
    void onThreadFinished();

    QQmlEngine *_engine = nullptr;
    QThread *_thread = nullptr;
    QObject *_worker = nullptr;
    Service *_service = nullptr;

    bool _ready = false;
    bool _starting = false;
    bool _stopping = false;
    bool _acceptingRequests = true;
    bool _failed = false;
    bool _restartRequested = false;
    QString _failure;
    QString _lastError;
    QString _cancelReadCommand;
    QString _cancelOperationCommand;

    double _nextId = 1;
    QHash<QString, Pending> _pending;
    std::deque<Queued> _queue;
};

} // namespace vb::texteditorapp
