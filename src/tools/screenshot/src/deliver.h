#pragma once

#include <QByteArray>
#include <QString>

namespace vb {

// Writes bytes to requestedPath, or requestedPath.1, requestedPath.2,...
// when the requested name already exists. Never overwrites an existing file.
bool writeUniquePng(const QString &requestedPath, const QByteArray &bytes, QString *actualPath,
                    QString *error);

} // namespace vb
