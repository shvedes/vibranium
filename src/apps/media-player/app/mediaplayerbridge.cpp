#include "mediaplayerbridge.h"
#include "vb/host/allocator.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QImageReader>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSaveFile>
#include <QTimer>
#include <QVariantMap>

#include <cstdio>
#include <unistd.h>

namespace vb::mediaplayerapp {

namespace {

// Strip // and /**/ comments from JSONC text, honouring string
// literals, so QJsonDocument can parse shell.jsonc. State files
// are machine-written plain JSON today; this only has to survive
// hand-edited comments.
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

AnnotationAdaptor::AnnotationAdaptor(MediaPlayerBridge *bridge)
    : QDBusAbstractAdaptor(bridge)
    , _bridge(bridge)
{
}

void AnnotationAdaptor::Begin(const QString &requestId, const QString &sourcePath,
                              const QString &savePath, bool &accepted,
                              QString &reason)
{
    accepted = _bridge->beginAnnotation(requestId, sourcePath, savePath, &reason);
}

MediaPlayerBridge::MediaPlayerBridge(QObject *parent)
    : QObject(parent)
    , _sessionTimer(new QTimer(this))
{
    _sessionTimer->setSingleShot(true);
    _sessionTimer->setInterval(750);
    connect(_sessionTimer, &QTimer::timeout, this,
            &MediaPlayerBridge::flushSession);
}

MediaPlayerBridge::~MediaPlayerBridge()
{
    // Ownership of the temp transferred at accept (06 rule 4): a
    // session still live at destruction deletes it here.
    clearPending(true);
}

void MediaPlayerBridge::setPaths(const QString &stateDir, const QString &stateFile,
                                 const QString &markerFile, const QString &sessionFile,
                                 const QString &shellJsoncFile)
{
    _stateDir = stateDir;
    _stateFile = stateFile;
    _markerFile = markerFile;
    _sessionFile = sessionFile;
    _shellJsoncFile = shellJsoncFile;
}

bool MediaPlayerBridge::importShellState() const
{
    if (QFileInfo::exists(_markerFile))
        return true;
    const QJsonObject doc = readJsonObject(_shellJsoncFile);
    QJsonObject state;
    const auto copySection = [&doc, &state](const QString &key) {
        const QJsonValue value = doc.value(key);
        if (!value.isUndefined())
            state.insert(key, value);
    };
    copySection(QStringLiteral("mediaPlayer"));
    copySection(QStringLiteral("mediaPlayerVideo"));
    copySection(QStringLiteral("mediaPlayerVideoMarkup"));
    copySection(QStringLiteral("imageViewer"));
    copySection(QStringLiteral("videoViewer"));
    // Legacy adoption, the shell facade's one-time rule: a section
    // that only exists under its pre-rename key seeds the new key.
    if (!state.contains(QStringLiteral("mediaPlayer"))
        && state.contains(QStringLiteral("imageViewer")))
        state.insert(QStringLiteral("mediaPlayer"),
                     state.value(QStringLiteral("imageViewer")));
    if (!state.contains(QStringLiteral("mediaPlayerVideo"))
        && state.contains(QStringLiteral("videoViewer")))
        state.insert(QStringLiteral("mediaPlayerVideo"),
                     state.value(QStringLiteral("videoViewer")));
    if (!QFileInfo::exists(_stateFile) && !writeJsonObject(_stateFile, state))
        return false;
    return writeTextFile(_markerFile, QByteArrayLiteral("1\n"));
}

bool MediaPlayerBridge::invokeRootBool(const char *method,
                                       const QVariantList &args) const
{
    if (_root == nullptr)
        return false;
    QVariant result;
    switch (args.size()) {
    case 0:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result));
        break;
    case 1:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result),
                                  Q_ARG(QVariant, args.at(0)));
        break;
    case 2:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result),
                                  Q_ARG(QVariant, args.at(0)),
                                  Q_ARG(QVariant, args.at(1)));
        break;
    case 3:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result),
                                  Q_ARG(QVariant, args.at(0)),
                                  Q_ARG(QVariant, args.at(1)),
                                  Q_ARG(QVariant, args.at(2)));
        break;
    default:
        return false;
    }
    return result.toBool();
}

QString MediaPlayerBridge::invokeRootString(const char *method) const
{
    if (_root == nullptr)
        return {};
    QVariant result;
    QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result));
    return result.toString();
}

QVariant MediaPlayerBridge::invokeRootVariant(const char *method,
                                              const QVariantList &args) const
{
    if (_root == nullptr)
        return {};
    QVariant result;
    switch (args.size()) {
    case 0:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result));
        break;
    case 1:
        QMetaObject::invokeMethod(_root, method, Q_RETURN_ARG(QVariant, result),
                                  Q_ARG(QVariant, args.at(0)));
        break;
    default:
        break;
    }
    return result;
}

bool MediaPlayerBridge::beginAnnotation(const QString &requestId,
                                        const QString &sourcePath,
                                        const QString &savePath, QString *reason)
{
    const auto refuse = [reason](const QString &why) {
        if (reason != nullptr)
            *reason = why;
        return false;
    };
    if (_pendingToken != 0)
        return refuse(QStringLiteral("annotation-busy"));
    const QFileInfo source(sourcePath);
    if (!source.isFile() || !source.isReadable())
        return refuse(QStringLiteral("invalid-source"));
    QImageReader reader(sourcePath);
    if (!reader.canRead())
        return refuse(QStringLiteral("invalid-source"));

    const int token = ++_nextToken;
    _pendingToken = token;
    _pendingRequestId = requestId.isEmpty()
        ? QStringLiteral("local-%1").arg(token)
        : requestId;
    _pendingSource = sourcePath;
    _pendingSavePath = savePath;
    Q_EMIT annotationTokenChanged();

    const bool accepted = invokeRootBool(
        "mpBeginAnnotation", {sourcePath, savePath, token});
    if (!accepted) {
        clearPending(false);
        return refuse(QStringLiteral("refused"));
    }
    if (reason != nullptr)
        *reason = QString();
    return true;
}

void MediaPlayerBridge::markCleanClose()
{
    if (_cleanCloseStarted)
        return;
    _cleanCloseStarted = true;
    writeCleanSession();
}

void MediaPlayerBridge::quitNow()
{
    _quitRequested = true;
    _cleanCloseStarted = true;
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

bool MediaPlayerBridge::beginAnnotationLocal(const QString &sourcePath,
                                             const QString &savePath)
{
    QString reason;
    return beginAnnotation(QString(), sourcePath, savePath, &reason);
}

void MediaPlayerBridge::clearPending(bool removeSource)
{
    if (_pendingToken == 0)
        return;
    if (removeSource && !_pendingSource.isEmpty()
        && _pendingSource != _pendingSavePath)
        QFile::remove(_pendingSource);
    _pendingToken = 0;
    _pendingRequestId.clear();
    _pendingSource.clear();
    _pendingSavePath.clear();
    Q_EMIT annotationTokenChanged();
}

void MediaPlayerBridge::annotationDone(int token, const QString &savedPath)
{
    if (_pendingToken == 0 || token != _pendingToken)
        return; // stale completion: the caller rejects it, we stay silent
    const QString requestId = _pendingRequestId;
    const QString source = _pendingSource;
    const QString savePath = _pendingSavePath;
    const bool saved = !savedPath.isEmpty();
    const QString outcome =
        saved ? QStringLiteral("saved") : QStringLiteral("cancelled");
    clearPending(false);
    // The temp transferred at accept; after a save the edited file
    // lives at the save path, and after a cancel nowhere else
    // references the temp. Either way the source temp goes (06
    // rule 4), unless it somehow is the save target itself.
    if (!source.isEmpty() && source != savedPath && source != savePath)
        QFile::remove(source);
    Q_EMIT annotationFinished(requestId, outcome, saved ? savedPath : QString());
}

void MediaPlayerBridge::annotationCancelled(int token)
{
    annotationDone(token, QString());
}

void MediaPlayerBridge::noteSessionDirty()
{
    if (_sessionTimer != nullptr)
        _sessionTimer->start();
}

void MediaPlayerBridge::reclaimMemory()
{
    // The Qt Multimedia decoder and scene-graph textures free large arenas
    // when VideoPlayback unloads; return those pages after teardown settles.
    vb::host::trimAllocator();
}

void MediaPlayerBridge::writeSessionDocument(const QVariantMap &doc) const
{
    QJsonObject object;
    for (auto it = doc.constBegin(); it != doc.constEnd(); ++it)
        object.insert(it.key(), QJsonValue::fromVariant(it.value()));
    writeJsonObject(_sessionFile, object);
}

void MediaPlayerBridge::flushSession()
{
    if (_quitRequested || _cleanCloseStarted)
        return;
    if (_root == nullptr)
        return;
    const QVariant snapshot = invokeRootVariant("sessionSnapshot", {});
    const QVariantMap map = snapshot.toMap();
    if (map.isEmpty())
        return;
    QVariantMap doc = map;
    doc.insert(QStringLiteral("clean"), false);
    QStringList losses;
    if (map.value(QStringLiteral("unsavedEdits")).toBool())
        losses.append(QStringLiteral("unsavedEdits"));
    doc.insert(QStringLiteral("losses"), losses);
    writeSessionDocument(doc);
}

void MediaPlayerBridge::writeCleanSession()
{
    if (_sessionFile.isEmpty())
        return;
    writeSessionDocument({{QStringLiteral("version"), 1},
                          {QStringLiteral("clean"), true}});
}

void MediaPlayerBridge::restoreSessionIfNeeded()
{
    if (_root == nullptr || _sessionFile.isEmpty())
        return;
    const QJsonObject doc = readJsonObject(_sessionFile);
    if (doc.isEmpty() || doc.value(QStringLiteral("clean")).toBool(false))
        return; // clean sessions are not replayed
    QVariantMap snapshot;
    for (auto it = doc.constBegin(); it != doc.constEnd(); ++it)
        snapshot.insert(it.key(), it.value().toVariant());
    invokeRootBool("restoreSession", {snapshot});
    QStringList losses;
    for (const QJsonValue &value : doc.value(QStringLiteral("losses")).toArray())
        losses.append(value.toString());
    Q_EMIT sessionRestored(losses);
}

} // namespace vb::mediaplayerapp
