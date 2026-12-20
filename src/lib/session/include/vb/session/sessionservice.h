#pragma once

// The one-call wiring every GUI app needs: single-instance name, the
// org.freedesktop.Application adaptor, and the AppControl1 server,
// registered on one object. Order matters and is owned here:
//
// 1. object registered with ExportAdaptors (unreachable until step 2)
// 2. name acquired with DO_NOT_QUEUE (SingleInstance); on failure the
//    registration is withdrawn
//
// ExportAdaptors only reaches adaptors that are direct children of
// the registered object: both adaptors are constructed as direct
// children of the SessionService. AppControlServer keeps the
// handlers and status; its adaptor delegates to it.
//
// Entry points forward a launch to an existing owner before building
// anything (vb::session::forwardIntent, launchintent.h) and only then
// call start(); a start() that loses a race reports Failed with
// singleInstance()->nameTaken() set, and the caller forwards the same
// intent and exits. Callers connect to
// applicationAdaptor signals and set AppControl handlers before
// or after start; both adaptors are live from construction.

#include <QObject>
#include <QString>

#include "vb/session/singleinstance.h"

namespace vb::session {

class ApplicationAdaptor;
class AppControlAdaptor;
class AppControlServer;
class Presentation;

class SessionService : public QObject {
    Q_OBJECT

public:
    explicit SessionService(QObject *parent = nullptr);
    ~SessionService() override;

    // Acquire the name and register /objectPath. Returns Acquired
    // only when this process owns the name and the object is up.
    SingleInstance::Result start(const QString &busName, const QString &objectPath);

    // Acquire, or forward `files` to the owner and report Forwarded.
    SingleInstance::Result startOrForward(const QString &busName, const QString &objectPath,
                                          const QStringList &files);
    void stop();

    ApplicationAdaptor *applicationAdaptor() { return _applicationAdaptor; }
    AppControlServer *appControl() { return _appControl; }
    Presentation *presentation() { return _presentation; }
    SingleInstance *singleInstance() { return _singleInstance; }
    bool isStarted() const { return _started; }

Q_SIGNALS:
    void activateRequested(const QVariantMap &platformData);
    void openRequested(const QStringList &uris, const QVariantMap &platformData);
    void activateActionRequested(const QString &actionName, const QVariantList &parameter,
                                 const QVariantMap &platformData);

private:
    // Registers _objectPath on the session bus with both adaptors
    // exported (see the parenting note above). Caller handles the
    // SingleInstance release on failure.
    bool registerObjectOnSessionBus();

    SingleInstance *_singleInstance = nullptr;
    ApplicationAdaptor *_applicationAdaptor = nullptr;
    AppControlServer *_appControl = nullptr;
    AppControlAdaptor *_appControlAdaptor = nullptr;
    Presentation *_presentation = nullptr;
    QString _busName;
    QString _objectPath;
    bool _started = false;
};

} // namespace vb::session
