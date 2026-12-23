#include "ytbridge.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMetaObject>
#include <QSaveFile>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

namespace vb::ytapp {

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

// Search field text lives only for the owner process: the full snapshot
// stays in owner memory for hide/show, but a cold launch must never
// restore the last query into the Search tab.
void stripSessionLocalSearchQuery(QJsonObject &doc)
{
    doc.remove(QStringLiteral("searchQuery"));
    if (!doc.contains(QStringLiteral("search")))
        return;
    const QJsonValue value = doc.value(QStringLiteral("search"));
    if (!value.isObject()) {
        doc.remove(QStringLiteral("search"));
        return;
    }
    QJsonObject search = value.toObject();
    search.remove(QStringLiteral("query"));
    doc.insert(QStringLiteral("search"), search);
}

} // namespace

YtBridge::YtBridge(QObject *parent)
    : QObject(parent)
    , _sessionTimer(new QTimer(this))
{
    _sessionTimer->setSingleShot(true);
    _sessionTimer->setInterval(750);
    // The session Key changes on navigation/search commits only;
    // a periodic flush keeps the checkpoint honest between edges.
    _periodicTimer = new QTimer(this);
    _periodicTimer->setInterval(5000);
    connect(_periodicTimer, &QTimer::timeout, this, [this] {
        if (_root != nullptr)
            flushSession();
    });
    connect(_sessionTimer, &QTimer::timeout, this,
            &YtBridge::flushSession);
}

void YtBridge::setRootObject(QObject *root)
{
    _root = root;
    if (_root == nullptr) {
        _sessionTimer->stop();
        _periodicTimer->stop();
    } else if (!_periodicTimer->isActive()) {
        _periodicTimer->start();
    }
}

void YtBridge::setPaths(const QString &stateDir, const QString &stateFile,
                        const QString &markerFile, const QString &sessionFile,
                        const QString &shellJsoncFile)
{
    _stateDir = stateDir;
    _stateFile = stateFile;
    _markerFile = markerFile;
    _sessionFile = sessionFile;
    _shellJsoncFile = shellJsoncFile;
}

bool YtBridge::importShellState() const
{
    if (QFileInfo::exists(_markerFile))
        return true;
    const QJsonObject doc = readJsonObject(_shellJsoncFile);
    QJsonObject state;
    for (const QString &key : {QStringLiteral("ytMusic")}) {
        const QJsonValue value = doc.value(key);
        if (!value.isUndefined())
            state.insert(key, value);
    }
    if (!QFileInfo::exists(_stateFile) && !writeJsonObject(_stateFile, state))
        return false;
    return writeTextFile(_markerFile, QByteArrayLiteral("1\n"));
}

void YtBridge::setSessionSnapshotSink(std::function<void(const QJsonObject &)> sink)
{
    _sessionSink = std::move(sink);
}

void YtBridge::setPresentationStateSink(std::function<void(const QJsonObject &)> sink)
{
    _stateSink = std::move(sink);
}

void YtBridge::noteSessionDirty()
{
    if (_sessionTimer != nullptr)
        _sessionTimer->start();
}

void YtBridge::notePresentationState()
{
    if (!_stateSink)
        return;
    QJsonObject state;
    if (_root != nullptr) {
        state.insert(QStringLiteral("visible"), _root->property("visible").toBool());
        state.insert(QStringLiteral("probeReady"), _root->property("probeReady").toBool());
        state.insert(QStringLiteral("icons"), _root->property("indexedIconCount").toInt());
        QVariant status;
        QMetaObject::invokeMethod(_root, "mpStatus", Q_RETURN_ARG(QVariant, status));
        const QVariantMap map = status.toMap();
        state.insert(QStringLiteral("windows"), map.value(QStringLiteral("windows")).toInt());
        state.insert(QStringLiteral("page"), map.value(QStringLiteral("page")).toString());
        state.insert(QStringLiteral("connected"), map.value(QStringLiteral("connected")).toBool());
    }
    _stateSink(state);
}

QJsonObject YtBridge::sessionSnapshot() const
{
    if (_root == nullptr)
        return {};
    QVariant result;
    QMetaObject::invokeMethod(_root, "sessionSnapshot",
                              Q_RETURN_ARG(QVariant, result));
    const QVariantMap map = result.toMap();
    if (map.isEmpty())
        return {};
    return QJsonObject::fromVariantMap(map);
}

void YtBridge::flushSession()
{
    const QJsonObject snapshot = sessionSnapshot();
    if (snapshot.isEmpty() || !_sessionSink)
        return;
    _sessionSink(snapshot);
}

void YtBridge::writeSessionDocument(const QJsonObject &doc) const
{
    writeJsonObject(_sessionFile, doc);
}

QString YtBridge::readUncleanSessionJson() const
{
    if (_sessionFile.isEmpty())
        return {};
    QJsonObject doc = readJsonObject(_sessionFile);
    if (doc.isEmpty() || doc.value(QStringLiteral("clean")).toBool(false))
        return {};
    stripSessionLocalSearchQuery(doc);
    return QString::fromUtf8(QJsonDocument(doc).toJson(QJsonDocument::Compact));
}

bool YtBridge::writeUncleanSession(const QJsonObject &snapshot) const
{
    if (_sessionFile.isEmpty() || snapshot.isEmpty())
        return false;
    QJsonObject doc = snapshot;
    stripSessionLocalSearchQuery(doc);
    doc.insert(QStringLiteral("clean"), false);
    doc.insert(QStringLiteral("losses"), QJsonArray{});
    writeSessionDocument(doc);
    return true;
}

void YtBridge::writeCleanSession()
{
    if (_sessionFile.isEmpty())
        return;
    writeSessionDocument({{QStringLiteral("version"), 1},
                          {QStringLiteral("clean"), true}});
}

} // namespace vb::ytapp
