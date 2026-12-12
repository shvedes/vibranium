#pragma once

#include <QObject>
#include <QStringList>

#ifdef HAVE_QTDBUS
#include <QDBusAbstractAdaptor>
#include <QDBusConnection>
#endif

class QTimer;

// org.freedesktop.FileManager1, served by a `--filemanager1` mode of
// vb-file-manager. The service is D-Bus activated (see
// share/org.freedesktop.FileManager1.service): the bus starts this
// process on the first ShowFolders/ShowItems call, so the name is
// available whether or not a File Manager window is open, and no
// filesystem backend, worker or thumbnail pool runs beside it — the
// process is a QtDBus event loop that forwards each call into the
// running shell through the same vb-shell IPC every other caller
// uses. It exits after an idle interval; the next call re-activates
// it. If another file manager already owns the name, registration
// fails and the process exits quietly instead of replacing it.
class FileManager1Service : public QObject {
    Q_OBJECT
public:
    explicit FileManager1Service(QObject *parent = nullptr);
    ~FileManager1Service() override;

    // Claim /org/freedesktop/FileManager1. False when there is no
    // session bus or another owner already holds the name.
    bool start();

    void showFolders(const QStringList &folders);
    void showItems(const QStringList &items);

private:
    void forward(const QString &verb, const QStringList &args);
    void armIdleQuit();

#ifdef HAVE_QTDBUS
    QDBusConnection _bus;
    QObject *_rootObject = nullptr;
    QTimer *_idleQuit = nullptr;
    bool _registered = false;
#endif
};

#ifdef HAVE_QTDBUS
class FileManager1Adaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.FileManager1")

public:
    FileManager1Adaptor(QObject *parent, FileManager1Service *service);

public slots:
    void ShowFolders(const QStringList &folders, const QString &startupId);
    void ShowItems(const QStringList &items, const QString &startupId);

private:
    FileManager1Service *_service;
};
#endif

// Runs the service event loop. Returns the process exit code.
int runFileManager1Service();
