#pragma once

#include <QByteArray>
#include <QString>

// KDE Dolphin stores per-folder view properties in a local `.directory`
// file inside the folder. The file is KConfig-style INI text; the view mode
// lives in the `[Dolphin]` group as `ViewMode=0` (Icons), `1` (Details) or
// `2` (Compact). The File Manager maps its List view to Dolphin's Compact
// value and preserves every other line and key when it updates the file.
namespace ViewProperties {
QString readMode(const QByteArray &folderPath);
bool writeMode(const QByteArray &folderPath, const QString &mode,
               QString *errorCode, QString *errorMessage);
}
