#include "vb/session/sessionservice.h"

#include "vb/session/applicationadaptor.h"
#include "vb/session/appcontrol.h"
#include "vb/session/presentation.h"

#include <QDBusConnection>

namespace vb::session {

SessionService::SessionService(QObject *parent)
    : QObject(parent)
    , _singleInstance(new SingleInstance(this))
    , _applicationAdaptor(new ApplicationAdaptor(this))
    , _appControl(new AppControlServer(this))
    , _appControlAdaptor(new AppControlAdaptor(this, _appControl))
    , _presentation(new Presentation(this))
{
    connect(_applicationAdaptor, &ApplicationAdaptor::activateRequested, this,
            &SessionService::activateRequested);
    connect(_applicationAdaptor, &ApplicationAdaptor::openRequested, this,
            &SessionService::openRequested);
    connect(_applicationAdaptor, &ApplicationAdaptor::activateActionRequested, this,
            &SessionService::activateActionRequested);
}

SessionService::~SessionService()
{
    stop();
}

bool SessionService::registerObjectOnSessionBus()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    return bus.registerObject(_objectPath, this, QDBusConnection::ExportAdaptors);
}

SingleInstance::Result SessionService::start(const QString &busName, const QString &objectPath)
{
    stop();
    _busName = busName;
    _objectPath = objectPath;
    // Register the object first, then claim the name: the bus routes calls
    // to the name the moment it is owned, so every adaptor must already be
    // exported (an Open or Toggle that raced the claim would otherwise get
    // "No such object"). An unowned registration is invisible to callers.
    if (!registerObjectOnSessionBus())
        return SingleInstance::Result::Failed;
    if (_singleInstance->acquire(busName) != SingleInstance::Result::Acquired) {
        QDBusConnection::sessionBus().unregisterObject(_objectPath);
        return SingleInstance::Result::Failed;
    }
    _started = true;
    return SingleInstance::Result::Acquired;
}

SingleInstance::Result SessionService::startOrForward(const QString &busName,
                                                      const QString &objectPath,
                                                      const QStringList &files)
{
    // Deprecated: forwards Activate/Open only. New entry points forward
    // their actual verb with vb::session::forwardIntent() before creating
    // any GUI, then call start() (launchintent.h).
    const SingleInstance::Result started = start(busName, objectPath);
    if (started == SingleInstance::Result::Acquired)
        return started;
    if (!_singleInstance->nameTaken())
        return SingleInstance::Result::Failed;
    return _singleInstance->forward(busName, files)
        ? SingleInstance::Result::Forwarded
        : SingleInstance::Result::Failed;
}

void SessionService::stop()
{
    if (!_started)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (bus.isConnected() && !_objectPath.isEmpty())
        bus.unregisterObject(_objectPath);
    _started = false;
    _singleInstance->release();
}

} // namespace vb::session
