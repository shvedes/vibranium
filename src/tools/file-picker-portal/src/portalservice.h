#pragma once

#include "pickersession.h"
#include "portaloptions.h"

#include <QDBusAbstractAdaptor>
#include <QDBusContext>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QList>
#include <QMap>
#include <QObject>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

class PickerParent;
class PickerSession;
class PortalService;
class QWindow;
struct PickerResult;

struct PortalRequest {
    quint64 id = 0;
    QString method; // OpenFile | SaveFile | SaveFiles
    QDBusObjectPath handle;
    QString appId;
    QString parentWindow;
    QString title;
    QDBusMessage call;
    PortalOptions options;
    bool completed = false;
    bool sent = false;
    bool suppressSettle = false;
    QObject *object = nullptr; // exported PortalRequestObject at `handle`
};

// org.freedesktop.impl.portal.Request, exported at the handle path the
// frontend passes in. Close is how the frontend forwards an application's
// cancellation; Created tells the frontend the object is ready to receive it.
class PortalRequestObject : public QObject {
    Q_OBJECT
public:
    explicit PortalRequestObject(quint64 id, PortalService *service, QObject *parent = nullptr);
    quint64 id() const { return _id; }

signals:
    void closeRequested(quint64 id);

private:
    quint64 _id;
    PortalService *_service;
};

class PortalRequestAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.impl.portal.Request")
    Q_PROPERTY(uint version READ version CONSTANT)
public:
    explicit PortalRequestAdaptor(PortalRequestObject *object);
    uint version() const { return 2; }

public slots:
    void Close();

signals:
    void Created();
};

// org.freedesktop.impl.portal.FileChooser. The three methods hold their
// D-Bus reply open until the presenter settles the request (or cancels
// it): this interface has no immediate return value beyond that delayed
// reply. The delayed-reply context lives on PortalService (the registered
// object); the adaptor only forwards, synchronously, into it.
class FileChooserAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.impl.portal.FileChooser")
    Q_PROPERTY(bool Busy READ Busy)
public:
    explicit FileChooserAdaptor(PortalService *service);
    bool Busy() const;

public slots:
    void OpenFile(const QDBusObjectPath &handle, const QString &app_id,
                  const QString &parent_window, const QString &title,
                  const QVariantMap &options);
    void SaveFile(const QDBusObjectPath &handle, const QString &app_id,
                  const QString &parent_window, const QString &title,
                  const QVariantMap &options);
    void SaveFiles(const QDBusObjectPath &handle, const QString &app_id,
                   const QString &parent_window, const QString &title,
                   const QVariantMap &options);

private:
    PortalService *_service;
};

// Owns the request queue and the one-at-a-time presentation in the
// in-process QML window (PickerSession). D-Bus registration, presenter
// results, Close forwarding and every completion path (success, user
// cancel, Close, validation failure) meet here, so a request completes
// exactly once.
class PortalService : public QObject, protected QDBusContext {
    Q_OBJECT
public:
    // Admission policy: 1 active + at most this many
    // queued. The next request is rejected with response 2 before
    // admission (no Created, no exported object).
    static constexpr int kMaxQueued = 31;

    explicit PortalService(QObject *parent = nullptr);
    ~PortalService() override;

    bool registerOnBus();
    // Called synchronously from the adaptor slots, while the D-Bus call
    // is still on the stack: captures the message and delays its reply.
    void beginRequest(const QString &method, const QDBusObjectPath &handle,
                      const QString &appId, const QString &parentWindow,
                      const QString &title, const QVariantMap &options);
    void cancelRequest(quint64 id);
    bool hasPending() const { return _presented != nullptr || !_queue.isEmpty(); }
    int queuedCount() const { return _queue.size(); }
    quint64 presentedId() const { return _presented != nullptr ? _presented->id : 0; }

    // The in-process presentation session owned by this service.
    PickerSession *pickerSession() const { return _session; }
    // The QML root window, used for xdg-foreign parent import on Wayland.
    void setPickerWindow(QWindow *window);
    // Called by main once the QML window exists and its Connections are
    // live; presents anything admitted during engine load.
    void presenterReady();

Q_SIGNALS:
    void finished();
    void presenterNeeded();

private slots:
    void onIdleExpired();

private:
    void onSessionSettled(const PickerResult &result);
    void tryPresentNext();
    void complete(PortalRequest *request, uint response, const QVariantMap &results);
    void failAllPending(uint response);
    void startIdleTimer();
    void stopIdleTimer();
    PickerRequest pickerRequestFrom(const PortalRequest *request) const;
    QVariantMap resultsFromPayload(PortalRequest *request, int wireResponse,
                                   const QList<QByteArray> &rawPaths,
                                   const QMap<QString, QString> &choices, int filterIndex,
                                   bool writable, uint *response);
    void sendImmediateReply(const QDBusMessage &call);

    PickerSession *_session = nullptr;
    PickerParent *_pickerParent = nullptr;
    QObject *_chooser = nullptr;
    QList<PortalRequest *> _queue;
    PortalRequest *_presented = nullptr;
    quint64 _nextId = 1;
    QTimer *_idleTimer = new QTimer(this);
    int _idleMs = 10000;
    bool _presenterReady = false;
};
