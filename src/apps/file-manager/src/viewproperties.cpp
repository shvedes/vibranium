#include "viewproperties.h"

#include "pathkey.h"

#include <QFile>
#include <QFileDevice>
#include <QFileInfo>
#include <QList>
#include <QSaveFile>
#include <QString>

#include <sys/stat.h>

namespace {

constexpr qsizetype kMaxViewPropertiesBytes = 256 * 1024;

int dolphinValue(const QString &mode)
{
    if (mode == QLatin1String("icons"))
        return 0;
    if (mode == QLatin1String("details"))
        return 1;
    if (mode == QLatin1String("list"))
        return 2;
    return -1;
}

QString managerMode(const QByteArray &value)
{
    bool ok = false;
    const int number = value.trimmed().toInt(&ok);
    if (!ok)
        return {};
    switch (number) {
    case 0:
        return QStringLiteral("icons");
    case 1:
        return QStringLiteral("details");
    case 2:
        return QStringLiteral("list");
    default:
        return {};
    }
}

QString propertiesPath(const QByteArray &folderPath)
{
    return QFile::decodeName(joinRawPath(folderPath, QByteArrayLiteral(".directory")));
}

bool isLocalDirectory(const QByteArray &folderPath)
{
    struct stat status;
    return ::stat(folderPath.constData(), &status) == 0 && S_ISDIR(status.st_mode);
}

QByteArray lineWithoutEnding(const QByteArray &line)
{
    return line.endsWith('\r') ? line.chopped(1) : line;
}

bool isGroupHeader(const QByteArray &line, QByteArray *name)
{
    const QByteArray trimmed = lineWithoutEnding(line).trimmed();
    if (trimmed.size() < 2 || !trimmed.startsWith('[') || !trimmed.endsWith(']'))
        return false;
    *name = trimmed.mid(1, trimmed.size() - 2).trimmed();
    return true;
}

bool isKeyLine(const QByteArray &line, const char *key)
{
    const QByteArray bare = lineWithoutEnding(line);
    const qsizetype equals = bare.indexOf('=');
    if (equals < 0)
        return false;
    return bare.left(equals).trimmed().compare(key, Qt::CaseInsensitive) == 0;
}

// Replace every ViewMode line in the first [Dolphin] group. When the group or
// key is absent, add it without disturbing other groups or entries.
QByteArray updatedContents(const QByteArray &contents, const QByteArray &value)
{
    QList<QByteArray> lines = contents.split('\n');
    qsizetype groupStart = -1;
    qsizetype groupEnd = lines.size();
    for (qsizetype i = 0; i < lines.size(); ++i) {
        QByteArray name;
        if (!isGroupHeader(lines.at(i), &name))
            continue;
        if (groupStart < 0) {
            if (name == QByteArrayLiteral("Dolphin"))
                groupStart = i;
        } else {
            groupEnd = i;
            break;
        }
    }

    if (groupStart < 0) {
        QByteArray out = contents;
        if (!out.isEmpty()) {
            if (!out.endsWith('\n'))
                out += '\n';
            if (!out.endsWith("\n\n"))
                out += '\n';
        }
        out += "[Dolphin]\nViewMode=";
        out += value;
        out += '\n';
        return out;
    }

    bool changed = false;
    for (qsizetype i = groupStart + 1; i < groupEnd; ++i) {
        if (!isKeyLine(lines.at(i), "ViewMode"))
            continue;
        QByteArray replacement = "ViewMode=" + value;
        if (lines.at(i).endsWith('\r'))
            replacement += '\r';
        lines[i] = replacement;
        changed = true;
    }
    if (!changed) {
        qsizetype insertAt = groupEnd;
        // Keep trailing blank lines at the end of the file after the key.
        while (insertAt > groupStart + 1 && lines.at(insertAt - 1).trimmed().isEmpty())
            --insertAt;
        lines.insert(insertAt, "ViewMode=" + value);
    }
    return lines.join('\n');
}

} // namespace

QString ViewProperties::readMode(const QByteArray &folderPath)
{
    if (!isLocalDirectory(folderPath))
        return {};
    QFile file(propertiesPath(folderPath));
    if (!file.exists() || !file.open(QIODevice::ReadOnly))
        return {};
    if (file.size() > kMaxViewPropertiesBytes)
        return {};
    const QByteArray contents = file.read(kMaxViewPropertiesBytes + 1);
    if (contents.size() > kMaxViewPropertiesBytes)
        return {};

    bool inDolphin = false;
    const QList<QByteArray> lines = contents.split('\n');
    for (const QByteArray &rawLine : lines) {
        const QByteArray bare = lineWithoutEnding(rawLine);
        const QByteArray trimmed = bare.trimmed();
        if (trimmed.isEmpty() || trimmed.startsWith('#') || trimmed.startsWith(';'))
            continue;
        QByteArray group;
        if (isGroupHeader(rawLine, &group)) {
            inDolphin = group == QByteArrayLiteral("Dolphin");
            continue;
        }
        if (!inDolphin)
            continue;
        const qsizetype equals = bare.indexOf('=');
        if (equals < 0)
            continue;
        if (bare.left(equals).trimmed().compare("ViewMode", Qt::CaseInsensitive) != 0)
            continue;
        const QString mode = managerMode(bare.mid(equals + 1));
        if (!mode.isEmpty())
            return mode;
    }
    return {};
}

bool ViewProperties::writeMode(const QByteArray &folderPath, const QString &mode,
                               QString *errorCode, QString *errorMessage)
{
    const auto fail = [&](const QString &code, const QString &message) {
        if (errorCode != nullptr)
            *errorCode = code;
        if (errorMessage != nullptr)
            *errorMessage = message;
        return false;
    };
    const int value = dolphinValue(mode);
    if (value < 0)
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("Unknown folder view mode"));
    struct stat status;
    if (::stat(folderPath.constData(), &status) != 0)
        return fail(QStringLiteral("not-found"),
                    QStringLiteral("The folder does not exist"));
    if (!S_ISDIR(status.st_mode))
        return fail(QStringLiteral("not-directory"),
                    QStringLiteral("The folder view target is not a directory"));

    const QString path = propertiesPath(folderPath);
    QByteArray contents;
    const QFileInfo info(path);
    const bool existed = info.exists();
    if (existed) {
        QFile input(path);
        if (!input.open(QIODevice::ReadOnly))
            return fail(QStringLiteral("unreadable"),
                        QStringLiteral("Could not read the folder view properties"));
        if (input.size() > kMaxViewPropertiesBytes)
            return fail(QStringLiteral("too-large"),
                        QStringLiteral("The folder view properties file is too large"));
        contents = input.read(kMaxViewPropertiesBytes + 1);
        if (contents.size() > kMaxViewPropertiesBytes)
            return fail(QStringLiteral("too-large"),
                        QStringLiteral("The folder view properties file is too large"));
    }

    const QByteArray valueBytes = QByteArray::number(value);
    const QByteArray next = contents.isEmpty()
        ? QByteArray("[Dolphin]\nViewMode=") + valueBytes + "\n"
        : updatedContents(contents, valueBytes);
    QSaveFile output(path);
    if (!output.open(QIODevice::WriteOnly))
        return fail(output.error() == QFileDevice::PermissionsError
                        ? QStringLiteral("denied") : QStringLiteral("failed"),
                    QStringLiteral("Could not write the folder view properties"));
    if (existed && info.permissions() != QFileDevice::Permissions())
        output.setPermissions(info.permissions());
    if (output.write(next) != next.size()) {
        output.cancelWriting();
        return fail(QStringLiteral("failed"),
                    QStringLiteral("Could not write the folder view properties"));
    }
    if (!output.commit())
        return fail(output.error() == QFileDevice::PermissionsError
                        ? QStringLiteral("denied") : QStringLiteral("failed"),
                    QStringLiteral("Could not save the folder view properties"));
    return true;
}
