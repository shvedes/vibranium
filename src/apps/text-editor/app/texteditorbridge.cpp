#include "texteditorbridge.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QClipboard>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSaveFile>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

#include <unistd.h>

namespace vb::texteditorapp {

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

QString baseNameOf(const QString &path)
{
    const int slash = path.lastIndexOf(QLatin1Char('/'));
    return slash >= 0 ? path.mid(slash + 1) : path;
}

} // namespace

TextEditorBridge::TextEditorBridge(QObject *parent)
    : QObject(parent)
    , _sessionTimer(new QTimer(this))
{
    _sessionTimer->setSingleShot(true);
    _sessionTimer->setInterval(750);
    connect(_sessionTimer, &QTimer::timeout, this,
            &TextEditorBridge::flushSession);
}

TextEditorBridge::~TextEditorBridge() = default;

QString TextEditorBridge::clipboardText() const
{
    QClipboard *clipboard = QGuiApplication::clipboard();
    return clipboard != nullptr ? clipboard->text() : QString();
}

void TextEditorBridge::setClipboardText(const QString &text)
{
    QClipboard *clipboard = QGuiApplication::clipboard();
    if (clipboard != nullptr)
        clipboard->setText(text);
    Q_EMIT clipboardTextChanged();
}

void TextEditorBridge::quitNow()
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

void TextEditorBridge::setPaths(const QString &stateDir, const QString &stateFile,
                                const QString &markerFile, const QString &sessionFile,
                                const QString &shellJsoncFile)
{
    _stateDir = stateDir;
    _stateFile = stateFile;
    _markerFile = markerFile;
    _sessionFile = sessionFile;
    _shellJsoncFile = shellJsoncFile;
}

bool TextEditorBridge::importShellState() const
{
    if (QFileInfo::exists(_markerFile))
        return true;
    const QJsonObject doc = readJsonObject(_shellJsoncFile);
    QJsonObject state;
    for (const QString &key :
         {QStringLiteral("textEditor"), QStringLiteral("textEditorFiles")}) {
        const QJsonValue value = doc.value(key);
        if (!value.isUndefined())
            state.insert(key, value);
    }
    if (!QFileInfo::exists(_stateFile) && !writeJsonObject(_stateFile, state))
        return false;
    return writeTextFile(_markerFile, QByteArrayLiteral("1\n"));
}

void TextEditorBridge::noteSessionDirty()
{
    if (_sessionTimer != nullptr)
        _sessionTimer->start();
}

void TextEditorBridge::writeSessionDocument(const QVariantMap &doc) const
{
    QJsonObject object;
    for (auto it = doc.constBegin(); it != doc.constEnd(); ++it)
        object.insert(it.key(), QJsonValue::fromVariant(it.value()));
    writeJsonObject(_sessionFile, object);
}

void TextEditorBridge::flushSession()
{
    if (_quitRequested)
        return;
    if (_root == nullptr)
        return;
    QVariant result;
    QMetaObject::invokeMethod(_root, "sessionSnapshot",
                              Q_RETURN_ARG(QVariant, result));
    const QVariantMap map = result.toMap();
    if (map.isEmpty())
        return;
    QVariantMap doc = map;
    doc.insert(QStringLiteral("clean"), false);
    QStringList losses;
    const QVariantList tabs = map.value(QStringLiteral("tabs")).toList();
    for (const QVariant &tabValue : tabs) {
        const QVariantMap tab = tabValue.toMap();
        if (!tab.value(QStringLiteral("truncated")).toBool())
            continue;
        const QString path = tab.value(QStringLiteral("path")).toString();
        losses.append(QStringLiteral("text:")
                      + (path.isEmpty() ? QStringLiteral("untitled")
                                        : baseNameOf(path)));
    }
    doc.insert(QStringLiteral("losses"), losses);
    writeSessionDocument(doc);
}

void TextEditorBridge::writeCleanSession()
{
    if (_sessionFile.isEmpty())
        return;
    writeSessionDocument({{QStringLiteral("version"), 1},
                          {QStringLiteral("clean"), true}});
}

void TextEditorBridge::restoreSessionIfNeeded()
{
    if (_root == nullptr || _sessionFile.isEmpty())
        return;
    const QJsonObject doc = readJsonObject(_sessionFile);
    if (doc.isEmpty() || doc.value(QStringLiteral("clean")).toBool(false))
        return; // clean sessions are not replayed
    // The snapshot crosses as a JSON string: a QVariantList of
    // tab maps arrives in QML as a non-array object, which the
    // window's Array.isArray restore queue would read as empty.
    const QString snapshotJson =
        QString::fromUtf8(QJsonDocument(doc).toJson(QJsonDocument::Compact));
    QVariant result;
    QMetaObject::invokeMethod(_root, "restoreSession",
                              Q_RETURN_ARG(QVariant, result),
                              Q_ARG(QVariant, snapshotJson));
}

} // namespace vb::texteditorapp
