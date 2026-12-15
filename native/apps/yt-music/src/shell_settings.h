#pragma once

// YouTube Music settings in the shell's shared state file (WP-34).
//
// File: $VIBRANIUM_STATE/shell.jsonc (fallback $XDG_STATE_HOME/vibranium,
// then ~/.local/state/vibranium; VB_YT_MUSIC_SETTINGS_FILE overrides for
// tests). Layout, shared with the shell's ShellState/AppState slot "shell":
//
//   { "data": { "fileManager": {...}, "mpdPlayer": {...}, "ytMusic": {...} } }
//
// The backend owns the "ytMusic" section and never touches the others.
// Two writers share the file (the shell writes the other sections; the
// UI may also write "ytMusic" through ShellState), so:
//   - every write re-reads the file and replaces only "ytMusic", atomically
//     (QSaveFile), preserving everything else;
//   - a watcher reports outside changes to "ytMusic" (externalChange), so a
//     UI or hand edit applies live;
//   - a write is re-checked ~1.5 s later: if the section reverted to our
//     previous version, the shell overwrote it from a stale in-memory copy
//     and it is written again (a different value is a deliberate edit).
// Never store secrets here (the sign-in lives in the keyring).

#include <QFileSystemWatcher>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QTimer>

namespace vb::ytmusic {

class ShellSettings : public QObject {
    Q_OBJECT
public:
    explicit ShellSettings(QObject *parent = nullptr);

    static QString defaultPath();
    QString path() const { return _path; }
    // The "ytMusic" section, or {} when absent/unreadable (`ok` false when
    // the file exists but cannot be parsed: then nothing is written over it).
    QJsonObject load(bool *ok = nullptr) const;
    // Replaces the "ytMusic" section, preserving every other section.
    bool save(const QJsonObject &section);

    // Comment-tolerant parse of the shell's JSONC (line and block comments
    // outside strings). Pure; unit-tested.
    static QJsonObject parseJsonc(const QByteArray &text, bool *ok);

signals:
    void externalChange(const QJsonObject &section);

private:
    void onFileEvent();
    void verifyLastWrite();
    void watch();

    QString _path;
    QFileSystemWatcher _watcher;
    QTimer _debounce;
    QTimer _verify;
    QJsonObject _lastWritten;
    QJsonObject _previousWritten;
};

} // namespace vb::ytmusic
