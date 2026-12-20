#include "deliver.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>

namespace vb {

bool writeUniquePng(const QString &requestedPath, const QByteArray &bytes, QString *actualPath,
                    QString *error)
{
    if (requestedPath.isEmpty()) {
        if (error)
            *error = QStringLiteral("save path is empty");
        return false;
    }
    const QFileInfo info(requestedPath);
    const QString parent = info.absolutePath();
    if (!QDir().mkpath(parent)) {
        if (error)
            *error = QStringLiteral("cannot create parent directory %1").arg(parent);
        return false;
    }

    for (int suffix = 0; suffix < 100000; ++suffix) {
        const QString candidate = suffix == 0
            ? requestedPath
            : requestedPath + QLatin1Char('.') + QString::number(suffix);
        QFile file(candidate);
        if (!file.open(QIODevice::WriteOnly | QIODevice::NewOnly)) {
            if (QFileInfo::exists(candidate))
                continue;
            if (error)
                *error = QStringLiteral("cannot create %1: %2").arg(candidate, file.errorString());
            return false;
        }
        const qint64 written = file.write(bytes);
        if (written != bytes.size() || !file.flush()) {
            const QString reason = file.errorString();
            file.close();
            QFile::remove(candidate);
            if (error)
                *error = QStringLiteral("cannot write %1: %2").arg(candidate, reason);
            return false;
        }
        file.close();
        if (actualPath)
            *actualPath = candidate;
        return true;
    }
    if (error)
        *error = QStringLiteral("too many existing files beside %1").arg(requestedPath);
    return false;
}

} // namespace vb
