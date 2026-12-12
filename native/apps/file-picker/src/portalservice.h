#pragma once

#include "portaloptions.h"
#include "shellbridge.h"

#include <QDBusAbstractAdaptor>
#include <QDBusContext>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QList>
#include <QObject>
#include <QTimer>
#include <QVariantMap>

class PortalService;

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
    bool sentToShell = false;
    QObject *object = nullptr; // exported PortalRequestObject at `handle`
};

// org.freedesktop.impl.portal.Request, exported at the handle path the
// frontend passes in. Close() is how the frontend forwards an application's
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
// D-Bus reply open until the shell settles the request (or cancels it):
// this interface has no immediate return value beyond that delayed reply.
// The delayed-reply context lives on PortalService (the registered object);
// the adaptor only forwards, synchronously, into it.
class FileChooserAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.impl.portal.FileChooser")
public:
    explicit FileChooserAdaptor(PortalService *service);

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

// Owns the request queue and the one-at-a-time presentation to the shell.
// D-Bus registration, shell results, Close forwarding and every completion
// path (success, user cancel, shell loss, timeout, validation failure) meet
// here, so a request completes exactly once.
class PortalService : public QObject, protected QDBusContext {
    Q_OBJECT
public:
    explicit PortalService(ShellBridge *bridge, QObject *parent = nullptr);
    ~PortalService() override;

    bool registerOnBus();
    // Called synchronously from the adaptor slots, while the D-Bus call is
    // still on the stack: captures the message and delays its reply.
    void beginRequest(const QString &method, const QDBusObjectPath &handle,
                      const QString &appId, const QString &parentWindow,
                      const QString &title, const QVariantMap &options);
    void cancelRequest(quint64 id);
    bool hasPending() const { return _presented != nullptr || !_queue.isEmpty(); }

signals:
    void finished();

private slots:
    void onShellMessage(const QJsonObject &message);
    void onShellReadyChanged();
    void onShellDisconnected();
    void onIdleExpired();
    void onShellWaitTimeout();

private:
    void tryPresentNext();
    void complete(PortalRequest *request, uint response, const QVariantMap &results);
    void failAllPending(uint response);
    QJsonObject requestJson(const PortalRequest *request) const;
    QVariantMap resultsFromShell(PortalRequest *request, const QJsonObject &payload,
                                  uint *response);

    ShellBridge *_bridge = nullptr;
    QObject *_chooser = nullptr;
    QList<PortalRequest *> _queue;
    PortalRequest *_presented = nullptr;
    quint64 _nextId = 1;
    QTimer *_shellWaitTimer = new QTimer(this);
    int _shellWaitMs = 20000;
};
