#include "shell_settings.h"

#include <vb/paths/paths.h>

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QSaveFile>

namespace vb::ytmusic {
namespace {

constexpr qint64 kMaxFileBytes = 16 * 1024 * 1024;
const QString kSection = QStringLiteral("ytMusic");

} // namespace

QString ShellSettings::defaultPath()
{
    const QString override = qEnvironmentVariable("VB_YT_MUSIC_SETTINGS_FILE");
    if (!override.isEmpty())
        return override;
    const QString state = QString::fromStdString(vb::paths::vibraniumState());
    const QString appPath = QDir(state)
        .filePath(QStringLiteral("apps/org.vibranium.YtMusic/settings.json"));
    if (QFileInfo::exists(appPath))
        return appPath;
    // First start after the move: copy the ytMusic section out of
    // shell.jsonc (never deleted there, so rollback reads it again)
    // and keep using the app file from now on.
    const QString legacyPath = QDir(state).filePath(QStringLiteral("shell.jsonc"));
    QJsonObject legacy;
    bool ok = false;
    {
        QFile f(legacyPath);
        if (f.open(QIODevice::ReadOnly))
            legacy = parseJsonc(f.readAll(), &ok);
    }
    const QJsonObject data = legacy.value(QStringLiteral("data")).toObject();
    const QJsonValue section = data.value(QStringLiteral("ytMusic"));
    if (ok && section.isObject()) {
        QDir().mkpath(QFileInfo(appPath).absolutePath());
        QSaveFile out(appPath);
        if (out.open(QIODevice::WriteOnly)) {
            QJsonObject root;
            root.insert(QStringLiteral("data"),
                        QJsonObject{{QStringLiteral("ytMusic"), section}});
            out.write(QJsonDocument(root).toJson(QJsonDocument::Indented));
            out.write("\n");
            out.commit();
        }
    }
    return appPath;
}

ShellSettings::ShellSettings(QObject *parent) : QObject(parent), _path(defaultPath())
{
    _debounce.setSingleShot(true);
    _debounce.setInterval(200);
    connect(&_debounce, &QTimer::timeout, this, &ShellSettings::onFileEvent);
    _verify.setSingleShot(true);
    _verify.setInterval(1500);
    connect(&_verify, &QTimer::timeout, this, &ShellSettings::verifyLastWrite);
    connect(&_watcher, &QFileSystemWatcher::fileChanged, &_debounce, qOverload<>(&QTimer::start));
    connect(&_watcher, &QFileSystemWatcher::directoryChanged, &_debounce, qOverload<>(&QTimer::start));
    watch();
}

void ShellSettings::watch()
{
    // Atomic replacement swaps the inode, which drops a file watch: watch the
    // directory too and re-arm the file watch after every event.
    const QString dir = QFileInfo(_path).absolutePath();
    if (QFileInfo::exists(dir) && !_watcher.directories().contains(dir))
        _watcher.addPath(dir);
    if (QFileInfo::exists(_path) && !_watcher.files().contains(_path))
        _watcher.addPath(_path);
}

QJsonObject ShellSettings::parseJsonc(const QByteArray &text, bool *ok)
{
    QByteArray clean;
    clean.reserve(text.size());
    bool inString = false;
    qsizetype next = 0;
    while (next < text.size()) {
        const char c = text[next++];
        if (inString) {
            clean += c;
            if (c == '\\' && next < text.size())
                clean += text[next++];
            else if (c == '"')
                inString = false;
            continue;
        }
        if (c == '"') {
            inString = true;
            clean += c;
        } else if (c == '/' && next < text.size() && text[next] == '/') {
            // The newline itself is left for the next round to copy.
            while (next < text.size() && text[next] != '\n')
                ++next;
        } else if (c == '/' && next < text.size() && text[next] == '*') {
            ++next;
            while (next + 1 < text.size() && !(text[next] == '*' && text[next + 1] == '/'))
                ++next;
            next += 2;
        } else {
            clean += c;
        }
    }
    QJsonParseError error{};
    const QJsonDocument doc = QJsonDocument::fromJson(clean, &error);
    if (ok)
        *ok = error.error == QJsonParseError::NoError && doc.isObject();
    return doc.object();
}

QJsonObject ShellSettings::load(bool *ok) const
{
    if (ok)
        *ok = true;
    QFile file(_path);
    if (!file.exists())
        return {};
    if (!file.open(QIODevice::ReadOnly) || file.size() > kMaxFileBytes) {
        if (ok)
            *ok = false;
        return {};
    }
    bool parsed = false;
    const QJsonObject root = parseJsonc(file.readAll(), &parsed);
    if (!parsed) {
        if (ok)
            *ok = false;
        return {};
    }
    return root.value(QStringLiteral("data")).toObject().value(kSection).toObject();
}

bool ShellSettings::save(const QJsonObject &section)
{
    QJsonObject root;
    QFile existing(_path);
    if (existing.exists()) {
        if (!existing.open(QIODevice::ReadOnly) || existing.size() > kMaxFileBytes)
            return false;
        bool parsed = false;
        root = parseJsonc(existing.readAll(), &parsed);
        existing.close();
        if (!parsed)
            return false; // never overwrite a file we cannot read back faithfully
    }
    QJsonObject data = root.value(QStringLiteral("data")).toObject();
    if (data.value(kSection).toObject() == section)
        return true; // nothing to write
    data.insert(kSection, section);
    root.insert(QStringLiteral("data"), data);
    if (!QDir().mkpath(QFileInfo(_path).absolutePath()))
        return false;
    QSaveFile out(_path);
    if (!out.open(QIODevice::WriteOnly))
        return false;
    out.write(QJsonDocument(root).toJson(QJsonDocument::Indented));
    if (!out.commit())
        return false;
    _previousWritten = _lastWritten;
    _lastWritten = section;
    _verify.start();
    watch();
    return true;
}

void ShellSettings::verifyLastWrite()
{
    bool ok = false;
    const QJsonObject now = load(&ok);
    // Reverted to our previous version: a stale whole-file write from the
    // shell landed after ours. Write ours again (once per check).
    if (ok && now != _lastWritten && now == _previousWritten) {
        const QJsonObject desired = _lastWritten;
        _lastWritten = _previousWritten; // so save does not treat it as a no-op echo
        save(desired);
    }
}

void ShellSettings::onFileEvent()
{
    watch();
    bool ok = false;
    const QJsonObject now = load(&ok);
    if (!ok || now == _lastWritten)
        return; // unreadable mid-write, or our own echo
    if (_verify.isActive() && now == _previousWritten)
        return; // stale clobber; verifyLastWrite restores ours
    _previousWritten = _lastWritten;
    _lastWritten = now;
    emit externalChange(now);
}

} // namespace vb::ytmusic
