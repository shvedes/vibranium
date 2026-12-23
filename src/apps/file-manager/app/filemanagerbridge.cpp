#include "filemanagerbridge.h"

#include "filemanagerservice.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QKeyEvent>
#include <QSaveFile>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

#include <cstdio>
#include <unistd.h>

namespace vb::filemanagerapp {

namespace {

// Strip // and /**/ comments from JSONC text, honouring string
// literals, so QJsonDocument can parse shell.jsonc.
QByteArray stripJsonComments(const QByteArray &input)
{
    QByteArray out;
    out.reserve(input.size());
    bool inString = false;
    bool escaped = false;
    qsizetype next = 0;
    while (next < input.size()) {
        const char c = input.at(next++);
        if (inString) {
            out.append(c);
            if (escaped)
                escaped = false;
            else if (c == '\\')
                escaped = true;
            else if (c == '"')
                inString = false;
            continue;
        }
        if (c == '"') {
            inString = true;
            out.append(c);
            continue;
        }
        if (c == '/' && next < input.size() && input.at(next) == '/') {
            // The newline itself is left for the next round to copy.
            while (next < input.size() && input.at(next) != '\n')
                next++;
            continue;
        }
        if (c == '/' && next < input.size() && input.at(next) == '*') {
            next++;
            while (next + 1 < input.size()
                   && !(input.at(next) == '*' && input.at(next + 1) == '/'))
                next++;
            next += 2;
            continue;
        }
        out.append(c);
    }
    return out;
}

QJsonObject readJsonObject(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    const QJsonDocument doc =
        QJsonDocument::fromJson(stripJsonComments(file.readAll()));
    return doc.isObject() ? doc.object() : QJsonObject{};
}

bool writeJsonObject(const QString &path, const QJsonObject &doc)
{
    const QFileInfo info(path);
    QDir dir;
    dir.mkpath(info.absolutePath());
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        return false;
    file.write(QJsonDocument(doc).toJson(QJsonDocument::Indented));
    file.write("\n");
    return file.commit();
}

bool writeTextFile(const QString &path, const QByteArray &text)
{
    const QFileInfo info(path);
    QDir dir;
    dir.mkpath(info.absolutePath());
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        return false;
    file.write(text);
    return file.commit();
}

} // namespace

FileManagerBridge::FileManagerBridge(QObject *parent)
    : QObject(parent)
    , _sessionTimer(new QTimer(this))
{
    _sessionTimer->setSingleShot(true);
    _sessionTimer->setInterval(750);
    // The facade's session Key changes with window ids, but a
    // long-lived single window produces no further key edges
    // after boot; a periodic flush keeps the checkpoint honest
    // (unclean exits between edges must still find it).
    _periodicTimer = new QTimer(this);
    _periodicTimer->setInterval(5000);
    connect(_periodicTimer, &QTimer::timeout, this, [this] {
        if (_app != nullptr)
            flushSession();
    });
    connect(_sessionTimer, &QTimer::timeout, this,
            &FileManagerBridge::flushSession);
}

FileManagerBridge::~FileManagerBridge() = default;

void FileManagerBridge::setApp(QObject *app)
{
    if (_app == app)
        return;
    _app = app;
    Q_EMIT appChanged();
}

void FileManagerBridge::setCapsLock(bool on)
{
    if (_capsLock == on)
        return;
    _capsLock = on;
    Q_EMIT capsLockChanged();
}

void FileManagerBridge::toggleCapsLock()
{
    // No portable client API flips the compositor's Lock state;
    // the indicator keeps following the physical keyboard.
}

void FileManagerBridge::installCapsFilter()
{
    if (_capsFilterInstalled || QCoreApplication::instance() == nullptr)
        return;
    QCoreApplication::instance()->installEventFilter(this);
    _capsFilterInstalled = true;
    // The periodic checkpoint flush can only run once an event
    // dispatcher exists (the host body installs this filter).
    if (_periodicTimer != nullptr && !_periodicTimer->isActive())
        _periodicTimer->start();
}

bool FileManagerBridge::eventFilter(QObject *watched, QEvent *event)
{
    if (event->type() == QEvent::KeyPress || event->type() == QEvent::KeyRelease) {
        const auto *key = static_cast<const QKeyEvent *>(event);
        // XKB Lock mask bit (0x2) in the native modifier mask on
        // the Wayland platform.
        setCapsLock((key->nativeModifiers() & 0x2) != 0);
    }
    return QObject::eventFilter(watched, event);
}

bool FileManagerBridge::startFileManager1()
{
    if (_fm1 != nullptr)
        return true;
    _fm1 = new FileManager1Service(this);
    connect(_fm1, &FileManager1Service::showFoldersRequested, this,
            [this](const QStringList &folders) {
                if (_app != nullptr)
                    QMetaObject::invokeMethod(
                        _app, "fmShowFolders",
                        Q_ARG(QVariant, QVariant(folders)));
            });
    connect(_fm1, &FileManager1Service::showItemsRequested, this,
            [this](const QStringList &items) {
                if (_app != nullptr)
                    QMetaObject::invokeMethod(
                        _app, "fmShowItems",
                        Q_ARG(QVariant, QVariant(items)));
            });
    connect(_fm1, &FileManager1Service::showItemPropertiesRequested, this,
            [this](const QStringList &items) {
                if (_app != nullptr)
                    QMetaObject::invokeMethod(
                        _app, "fmShowItemProperties",
                        Q_ARG(QVariant, QVariant(items)));
            });
    connect(_fm1, &FileManager1Service::idleExpired, this, [this] {
        // Quit only with no window open; otherwise stay resident
        // and re-arm (the next Show call re-arms anyway).
        bool open = false;
        if (_app != nullptr) {
            QVariant result;
            QMetaObject::invokeMethod(_app, "mpStatus",
                                      Q_RETURN_ARG(QVariant, result));
            open = result.toMap().value(QStringLiteral("windows"), 0).toInt() > 0;
        }
        if (open)
            _fm1->armIdleQuit();
        else
            quitNow();
    });
    if (!_fm1->start()) {
        std::fprintf(stderr,
                     "vb-app-file-manager: org.freedesktop.FileManager1 is held by another owner; running without it\n");
        delete _fm1;
        _fm1 = nullptr;
        return false;
    }
    return true;
}

void FileManagerBridge::quitNow()
{
    _quitRequested = true;
    // Clean checkpoint first, synchronously: a quit posted from inside
    // a nested event spin can be consumed by that loop alone, and a
    // session flush landing afterwards must not overwrite the clean
    // marker (flushSession stays silent once _quitRequested is set).
    // The deferred second quit lands in the outer loop once the
    // handler has unwound; the hard-exit backstop bounds the wait if
    // a spin keeps consuming quits (the checkpoint is already safe).
    writeCleanSession();
    QCoreApplication::quit();
    QTimer::singleShot(200, qApp, [] { QCoreApplication::quit(); });
    QTimer::singleShot(1500, qApp, [] { ::_exit(0); });
}

void FileManagerBridge::setPaths(const QString &stateDir, const QString &stateFile,
                                 const QString &markerFile, const QString &sessionFile,
                                 const QString &shellJsoncFile)
{
    _stateDir = stateDir;
    _stateFile = stateFile;
    _markerFile = markerFile;
    _sessionFile = sessionFile;
    _shellJsoncFile = shellJsoncFile;
}

bool FileManagerBridge::importShellState() const
{
    if (QFileInfo::exists(_markerFile))
        return true;
    const QJsonObject doc = readJsonObject(_shellJsoncFile);
    QJsonObject state;
    for (const QString &key :
         {QStringLiteral("fileManager"), QStringLiteral("fileManagerSession")}) {
        const QJsonValue value = doc.value(key);
        if (!value.isUndefined())
            state.insert(key, value);
    }
    if (!QFileInfo::exists(_stateFile) && !writeJsonObject(_stateFile, state))
        return false;
    return writeTextFile(_markerFile, QByteArrayLiteral("1\n"));
}

void FileManagerBridge::noteSessionDirty()
{
    if (_sessionTimer != nullptr)
        _sessionTimer->start();
}

void FileManagerBridge::writeSessionDocument(const QVariantMap &doc) const
{
    QJsonObject object;
    for (auto it = doc.constBegin(); it != doc.constEnd(); ++it)
        object.insert(it.key(), QJsonValue::fromVariant(it.value()));
    writeJsonObject(_sessionFile, object);
}

void FileManagerBridge::flushSession()
{
    if (_quitRequested)
        return;
    if (_app == nullptr)
        return;
    QVariant result;
    QMetaObject::invokeMethod(_app, "sessionSnapshot",
                              Q_RETURN_ARG(QVariant, result));
    QVariantMap map = result.toMap();
    if (map.isEmpty())
        map = {{QStringLiteral("version"), 1}};
    QVariantMap doc = map;
    doc.insert(QStringLiteral("clean"), false);
    QStringList losses;
    const QVariantList operations =
        map.value(QStringLiteral("operations")).toList();
    for (const QVariant &value : operations) {
        const QString label = value.toString();
        if (!label.isEmpty())
            losses.append(QStringLiteral("operation:") + label);
    }
    doc.insert(QStringLiteral("losses"), losses);
    writeSessionDocument(doc);
}

void FileManagerBridge::writeCleanSession()
{
    if (_sessionFile.isEmpty())
        return;
    writeSessionDocument({{QStringLiteral("version"), 1},
                          {QStringLiteral("clean"), true}});
}

void FileManagerBridge::restoreSessionIfNeeded()
{
    if (_app == nullptr || _sessionFile.isEmpty())
        return;
    const QJsonObject doc = readJsonObject(_sessionFile);
    if (doc.isEmpty() || doc.value(QStringLiteral("clean")).toBool(false))
        return; // clean sessions are not replayed
    // The facade's own stored sessions (ShellState section
    // fileManagerSession) restore on the first window creation;
    // this call only ensures that window exists and surfaces the
    // interrupted-operation losses.
    const QString snapshotJson =
        QString::fromUtf8(QJsonDocument(doc).toJson(QJsonDocument::Compact));
    QVariant result;
    QMetaObject::invokeMethod(_app, "restoreSession",
                              Q_RETURN_ARG(QVariant, result),
                              Q_ARG(QVariant, snapshotJson));
}

} // namespace vb::filemanagerapp
