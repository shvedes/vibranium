#include "filemanager1service.h"

#include <QCoreApplication>
#include <QFileInfo>
#include <QProcess>
#include <QStandardPaths>
#include <QTimer>

#ifdef HAVE_QTDBUS

namespace {

constexpr const char *kServiceName = "org.freedesktop.FileManager1";
constexpr const char *kObjectPath = "/org/freedesktop/FileManager1";
// Idle residency bound: after this with no method call the service
// quits and releases the name; D-Bus activation starts it again on
// the next ShowFolders/ShowItems.
constexpr int kIdleQuitMs = 120000;

QString shellProgram()
{
    const QString vibranium = QString::fromLocal8Bit(qgetenv("VIBRANIUM"));
    if (!vibranium.isEmpty()) {
        const QString candidate = vibranium + QStringLiteral("/bin/vb-shell");
        if (QFileInfo::exists(candidate))
            return candidate;
    }
    const QString onPath = QStandardPaths::findExecutable(QStringLiteral("vb-shell"));
    if (!onPath.isEmpty())
        return onPath;
    const QString home = QString::fromLocal8Bit(qgetenv("HOME"));
    return home + QStringLiteral("/.local/share/vibranium/bin/vb-shell");
}

} // namespace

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

FileManager1Service::FileManager1Service(QObject *parent)
    : QObject(parent), _bus(QDBusConnection::sessionBus())
{
    _rootObject = new QObject(this);
    new FileManager1Adaptor(_rootObject, this);
    _idleQuit = new QTimer(this);
    _idleQuit->setSingleShot(true);
    connect(_idleQuit, &QTimer::timeout, qApp, &QCoreApplication::quit);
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
    // registration simply fails and this process exits quietly.
    _registered = _bus.registerService(QString::fromLatin1(kServiceName));
    if (!_registered)
        return false;
    armIdleQuit();
    return true;
}

void FileManager1Service::armIdleQuit()
{
    _idleQuit->start(kIdleQuitMs);
}

void FileManager1Service::forward(const QString &verb, const QStringList &args)
{
    armIdleQuit();
    QStringList call{QStringLiteral("app"), QStringLiteral("call"),
                     QStringLiteral("fileManager"), verb};
    call += args;
    // Detached and argument-vector only: the shell owns the windows,
    // this process merely knocked. A missing shell fails silently —
    // the method calls are void by protocol either way.
    QProcess::startDetached(shellProgram(), call);
}

void FileManager1Service::showFolders(const QStringList &folders)
{
    // The first folder reuses the active window when one is open; every
    // further folder gets its own window, which is also what a second
    // folder means in a conventional manager. The shell applies the
    // tabs-instead-of-windows preference to both spellings.
    int index = 0;
    for (const QString &folder : folders) {
        if (folder.isEmpty())
            continue;
        forward(index == 0 ? QStringLiteral("openPath") : QStringLiteral("newWindow"),
                {folder});
        ++index;
    }
    if (index == 0)
        armIdleQuit();
}

void FileManager1Service::showItems(const QStringList &items)
{
    QStringList clean;
    for (const QString &item : items) {
        if (!item.isEmpty())
            clean.append(item);
    }
    if (clean.isEmpty()) {
        armIdleQuit();
        return;
    }
    forward(QStringLiteral("showItems"), clean);
}

int runFileManager1Service()
{
    FileManager1Service service;
    if (!service.start())
        return 0;
    return QCoreApplication::exec();
}

#else

FileManager1Service::FileManager1Service(QObject *parent)
    : QObject(parent)
{
}

FileManager1Service::~FileManager1Service() = default;

bool FileManager1Service::start()
{
    return false;
}

void FileManager1Service::showFolders(const QStringList & /*folders*/)
{
}

void FileManager1Service::showItems(const QStringList & /*items*/)
{
}

void FileManager1Service::forward(const QString & /*verb*/, const QStringList & /*args*/)
{
}

void FileManager1Service::armIdleQuit()
{
}

int runFileManager1Service()
{
    return 1;
}

#endif

#include "filemanager1service.moc"
