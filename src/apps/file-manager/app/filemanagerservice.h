#pragma once

#include <QObject>
#include <QStringList>

#include <QDBusAbstractAdaptor>
#include <QDBusConnection>

class QTimer;

namespace vb::filemanagerapp {

// org.freedesktop.FileManager1 inside the standalone GUI process
//: the class moved here from the worker so the GUI owns
// the name for exactly its lifetime. ShowFolders/ShowItems arrive
// as signals the bridge forwards into the window list; the idle
// timer asks the bridge to quit only when no window is open, so
// the name is released and the next call re-activates the app.
// If another owner already holds the name (the old worker-hosted
// instance during the switch), registration fails and the app
// simply runs without it — the switch procedure removes the old
// owner first.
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
    void showItemProperties(const QStringList &items);
    void armIdleQuit();

Q_SIGNALS:
    void showFoldersRequested(const QStringList &folders);
    void showItemsRequested(const QStringList &items);
    void showItemPropertiesRequested(const QStringList &items);
    void idleExpired();

private:
    QDBusConnection _bus;
    QObject *_rootObject = nullptr;
    QTimer *_idleTimer = nullptr;
    bool _registered = false;
};

class FileManager1Adaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.FileManager1")

public:
    FileManager1Adaptor(QObject *parent, FileManager1Service *service);

public slots:
    void ShowFolders(const QStringList &folders, const QString &startupId);
    void ShowItems(const QStringList &items, const QString &startupId);
    void ShowItemProperties(const QStringList &items, const QString &startupId);

private:
    FileManager1Service *_service;
};

} // namespace vb::filemanagerapp
