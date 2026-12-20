#include "filemanagerservice.h"

#include <QTimer>


namespace {

constexpr const char *kServiceName = "org.freedesktop.FileManager1";
constexpr const char *kObjectPath = "/org/freedesktop/FileManager1";
// Idle residency bound: after this with no method call the bridge
// is asked to quit when no window is open; the name is released
// and D-Bus activation starts the app again on the next call.
constexpr int kIdleQuitMs = 120000;

} // namespace

namespace vb::filemanagerapp {

FileManager1Adaptor::FileManager1Adaptor(QObject *parent, FileManager1Service *service)
    : QDBusAbstractAdaptor(parent), _service(service)
{
}

void FileManager1Adaptor::ShowFolders(const QStringList &folders, const QString & /*startupId*/)
{
    _service->showFolders(folders);
}

void FileManager1Adaptor::ShowItems(const QStringList &items, const QString & /*startupId*/)
{
    _service->showItems(items);
}

void FileManager1Adaptor::ShowItemProperties(const QStringList &items, const QString & /*startupId*/)
{
    _service->showItemProperties(items);
}

FileManager1Service::FileManager1Service(QObject *parent)
    : QObject(parent), _bus(QDBusConnection::sessionBus())
{
    _rootObject = new QObject(this);
    new FileManager1Adaptor(_rootObject, this);
    _idleTimer = new QTimer(this);
    _idleTimer->setSingleShot(true);
    connect(_idleTimer, &QTimer::timeout, this, [this] { Q_EMIT idleExpired(); });
}

FileManager1Service::~FileManager1Service()
{
    if (_bus.isConnected() && _registered) {
        _bus.unregisterService(QString::fromLatin1(kServiceName));
        _bus.unregisterObject(QString::fromLatin1(kObjectPath));
    }
}

bool FileManager1Service::start()
{
    if (!_bus.isConnected())
        return false;
    const bool objectOk = _bus.registerObject(QString::fromLatin1(kObjectPath), _rootObject,
                                              QDBusConnection::ExportAdaptors);
    if (!objectOk)
        return false;
    // No AllowReplacement: when another file manager owns the name the
    // registration simply fails and the app runs without it.
    _registered = _bus.registerService(QString::fromLatin1(kServiceName));
    if (!_registered)
        return false;
    armIdleQuit();
    return true;
}

void FileManager1Service::armIdleQuit()
{
    if (_idleTimer != nullptr)
        _idleTimer->start(kIdleQuitMs);
}

void FileManager1Service::showFolders(const QStringList &folders)
{
    armIdleQuit();
    QStringList clean;
    for (const QString &folder : folders) {
        if (!folder.isEmpty())
            clean.append(folder);
    }
    if (!clean.isEmpty())
        Q_EMIT showFoldersRequested(clean);
}

void FileManager1Service::showItems(const QStringList &items)
{
    armIdleQuit();
    QStringList clean;
    for (const QString &item : items) {
        if (!item.isEmpty())
            clean.append(item);
    }
    if (!clean.isEmpty())
        Q_EMIT showItemsRequested(clean);
}

void FileManager1Service::showItemProperties(const QStringList &items)
{
    armIdleQuit();
    QStringList clean;
    for (const QString &item : items) {
        if (!item.isEmpty())
            clean.append(item);
    }
    if (!clean.isEmpty())
        Q_EMIT showItemPropertiesRequested(clean);
}


} // namespace vb::filemanagerapp

#include "filemanagerservice.moc"
