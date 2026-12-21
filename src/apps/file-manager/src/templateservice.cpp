#include "templateservice.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonArray>
#include <QSet>
#include <QVector>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>

// Qt's keyword macro rewrites the GIO/GDBus field name before the headers.
#undef signals
#include <gio/gio.h>
#include <glib.h>

namespace {

struct DirChild {
    QString name;
    QString path;
    bool isDir = false;
    bool isFile = false;
    bool isSymlink = false;
};

struct SourceInfo {
    QString path;
    bool isDir = false;
};

QString fromLocalBytes(const char *bytes)
{
    return bytes != nullptr ? QString::fromLocal8Bit(bytes) : QString();
}

QString cleanPath(const QString &path)
{
    if (path.isEmpty())
        return QString();
    gchar *cleaned = g_canonicalize_filename(QFile::encodeName(path).constData(), nullptr);
    const QString result = fromLocalBytes(cleaned);
    g_free(cleaned);
    return result;
}

bool isDirectoryPath(const QString &path)
{
    if (path.isEmpty())
        return false;
    GFile *file = g_file_new_for_path(QFile::encodeName(path).constData());
    GError *error = nullptr;
    GFileInfo *info = g_file_query_info(file, G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                        G_FILE_QUERY_INFO_NONE, nullptr, &error);
    const bool directory = info != nullptr
        && g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY;
    if (info != nullptr)
        g_object_unref(info);
    if (error != nullptr)
        g_error_free(error);
    g_object_unref(file);
    return directory;
}

QString environmentString(const char *name)
{
    const gchar *value = g_getenv(name);
    return value != nullptr ? fromLocalBytes(value).trimmed() : QString();
}

QString expandHome(const QString &path)
{
    if (path.isEmpty())
        return QString();
    const QString home = fromLocalBytes(g_get_home_dir());
    if (home.isEmpty())
        return path;
    if (path == QLatin1String("~"))
        return home;
    if (path.startsWith(QLatin1String("~/")))
        return home + path.mid(1);
    if (path == QLatin1String("$HOME"))
        return home;
    if (path.startsWith(QLatin1String("$HOME/")))
        return home + path.mid(5);
    return path;
}

QString configDirectory();

QString unquoteUserDirValue(QString value)
{
    value = value.trimmed();
    if (value.size() >= 2 && value.startsWith(QLatin1Char('"'))
        && value.endsWith(QLatin1Char('"')))
        value = value.mid(1, value.size() - 2);
    return value;
}

// GLib caches g_get_user_special_dir() for the process lifetime, but the XDG
// user-dirs file can change while the File Manager is open. Read the single
// key through GLib's file APIs on every scan so a moved template folder is
// noticed too. Returns true when the file was readable (even if the key was
// absent), so a removed key falls back to the standard ~/Templates folder
// instead of a cached old path.
bool readUserDirsTemplates(QString *out)
{
    const QString configDir = configDirectory();
    if (configDir.isEmpty())
        return false;
    const QString path = configDir + QStringLiteral("/user-dirs.dirs");
    gchar *contents = nullptr;
    gsize length = 0;
    GError *error = nullptr;
    if (!g_file_get_contents(QFile::encodeName(path).constData(), &contents, &length,
                             &error)) {
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    const QStringList lines = QString::fromUtf8(contents, qsizetype(length)).split(QLatin1Char('\n'));
    g_free(contents);
    for (const QString &rawLine : lines) {
        const QString line = rawLine.trimmed();
        if (line.isEmpty() || line.startsWith(QLatin1Char('#')))
            continue;
        const int equals = line.indexOf(QLatin1Char('='));
        if (equals <= 0)
            continue;
        if (line.left(equals).trimmed() != QLatin1String("XDG_TEMPLATES_DIR"))
            continue;
        QString value = unquoteUserDirValue(line.mid(equals + 1));
        // The XDG format expands $HOME (and ${HOME}) at the front of the value.
        const QString home = fromLocalBytes(g_get_home_dir());
        if (!home.isEmpty()) {
            if (value.startsWith(QLatin1String("$HOME/")))
                value = home + value.mid(5);
            else if (value == QLatin1String("$HOME"))
                value = home;
            else if (value.startsWith(QLatin1String("${HOME}/")))
                value = home + value.mid(7);
            else if (value == QLatin1String("${HOME}"))
                value = home;
        }
        *out = value.trimmed();
        return true;
    }
    return true;
}

QString userTemplateDirectory()
{
    QString directory = environmentString("XDG_TEMPLATES_DIR");
    if (directory.isEmpty()) {
        QString configured;
        if (readUserDirsTemplates(&configured)) {
            directory = configured;
        } else {
            const gchar *special = g_get_user_special_dir(G_USER_DIRECTORY_TEMPLATES);
            if (special != nullptr && *special != '\0')
                directory = fromLocalBytes(special);
        }
    }
    if (directory.isEmpty())
        directory = fromLocalBytes(g_get_home_dir()) + QStringLiteral("/Templates");
    directory = expandHome(directory);
    if (directory.isEmpty() || !directory.startsWith('/'))
        return QString();
    directory = cleanPath(directory);
    // A template directory pointed at $HOME would expose the whole home folder
    // as templates; KDE ignores this misconfiguration too.
    const QString home = cleanPath(fromLocalBytes(g_get_home_dir()));
    if (!home.isEmpty() && directory == home)
        return QString();
    return directory;
}

QStringList dataTemplateDirectories()
{
    QStringList roots;
    const QString dataHome = fromLocalBytes(g_get_user_data_dir());
    if (!dataHome.isEmpty() && dataHome.startsWith('/'))
        roots.append(cleanPath(dataHome) + QStringLiteral("/templates"));
    const gchar *const *systemDirs = g_get_system_data_dirs();
    if (systemDirs != nullptr) {
        for (int i = 0; systemDirs[i] != nullptr; ++i) {
            const QString dir = fromLocalBytes(systemDirs[i]);
            if (!dir.isEmpty() && dir.startsWith('/'))
                roots.append(cleanPath(dir) + QStringLiteral("/templates"));
        }
    }
    return roots;
}

QString configDirectory()
{
    const QString dir = fromLocalBytes(g_get_user_config_dir());
    return (!dir.isEmpty() && dir.startsWith('/')) ? cleanPath(dir) : QString();
}

bool listDirectory(const QString &directory, QVector<DirChild> *children)
{
    children->clear();
    if (directory.isEmpty())
        return false;
    GFile *dir = g_file_new_for_path(QFile::encodeName(directory).constData());
    GError *error = nullptr;
    GFileEnumerator *enumerator = g_file_enumerate_children(
        dir, G_FILE_ATTRIBUTE_STANDARD_NAME "," G_FILE_ATTRIBUTE_STANDARD_TYPE,
        G_FILE_QUERY_INFO_NONE, nullptr, &error);
    bool ok = enumerator != nullptr;
    if (enumerator == nullptr) {
        if (error != nullptr)
            g_error_free(error);
        g_object_unref(dir);
        return false;
    }
    while (true) {
        GFileInfo *info = g_file_enumerator_next_file(enumerator, nullptr, &error);
        if (info == nullptr)
            break;
        const char *rawName = g_file_info_get_name(info);
        const QString name = rawName != nullptr ? QString::fromUtf8(rawName) : QString();
        GFileType type = g_file_info_get_file_type(info);
        DirChild child;
        child.name = name;
        child.path = directory + QLatin1Char('/') + name;
        child.isSymlink = type == G_FILE_TYPE_SYMBOLIC_LINK;
        if (child.isSymlink) {
            GFile *entry = g_file_new_for_path(QFile::encodeName(child.path).constData());
            GError *linkError = nullptr;
            GFileInfo *target = g_file_query_info(entry, G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                                 G_FILE_QUERY_INFO_NONE, nullptr, &linkError);
            if (target != nullptr) {
                type = g_file_info_get_file_type(target);
                g_object_unref(target);
            }
            if (linkError != nullptr)
                g_error_free(linkError);
            g_object_unref(entry);
        }
        child.isDir = type == G_FILE_TYPE_DIRECTORY;
        child.isFile = type == G_FILE_TYPE_REGULAR;
        if (!name.isEmpty())
            children->append(child);
        g_object_unref(info);
    }
    if (error != nullptr)
        g_error_free(error);
    g_object_unref(enumerator);
    g_object_unref(dir);
    std::sort(children->begin(), children->end(), [](const DirChild &a, const DirChild &b) {
        const int byName = QString::compare(a.name, b.name, Qt::CaseInsensitive);
        return byName != 0 ? byName < 0 : a.name < b.name;
    });
    return ok;
}

bool querySource(const QString &path, SourceInfo *out)
{
    if (path.isEmpty() || path.contains(QChar::Null))
        return false;
    QByteArray raw = QFile::encodeName(path);
    GFile *file = g_file_new_for_path(raw.constData());
    GError *error = nullptr;
    GFileInfo *info = g_file_query_info(
        file, G_FILE_ATTRIBUTE_STANDARD_TYPE "," G_FILE_ATTRIBUTE_ACCESS_CAN_READ,
        G_FILE_QUERY_INFO_NONE, nullptr, &error);
    bool ok = info != nullptr;
    if (ok) {
        const GFileType type = g_file_info_get_file_type(info);
        const bool readable = !g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ)
            || g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ);
        if (type != G_FILE_TYPE_REGULAR && type != G_FILE_TYPE_DIRECTORY)
            ok = false;
        if (!readable)
            ok = false;
        if (ok) {
            out->path = cleanPath(path);
            out->isDir = type == G_FILE_TYPE_DIRECTORY;
        }
        g_object_unref(info);
    }
    if (error != nullptr)
        g_error_free(error);
    g_object_unref(file);
    return ok;
}

QStringList localeCandidates()
{
    QString locale = environmentString("LC_ALL");
    if (locale.isEmpty())
        locale = environmentString("LC_MESSAGES");
    if (locale.isEmpty())
        locale = environmentString("LANG");
    locale = locale.trimmed();
    QStringList keys;
    if (locale.isEmpty() || locale == QLatin1String("C")
        || locale == QLatin1String("POSIX"))
        return keys;
    const int dot = locale.indexOf(QLatin1Char('.'));
    if (dot >= 0)
        locale = locale.left(dot);
    QString modifier;
    const int at = locale.indexOf(QLatin1Char('@'));
    if (at >= 0) {
        modifier = locale.mid(at + 1);
        locale = locale.left(at);
    }
    QString language = locale;
    QString country;
    const int underscore = locale.indexOf(QLatin1Char('_'));
    if (underscore >= 0) {
        language = locale.left(underscore);
        country = locale.mid(underscore + 1);
    }
    if (!language.isEmpty() && !country.isEmpty() && !modifier.isEmpty())
        keys.append(language + QLatin1Char('_') + country + QLatin1Char('@') + modifier);
    if (!language.isEmpty() && !country.isEmpty())
        keys.append(language + QLatin1Char('_') + country);
    if (!language.isEmpty() && !modifier.isEmpty())
        keys.append(language + QLatin1Char('@') + modifier);
    if (!language.isEmpty())
        keys.append(language);
    keys.removeDuplicates();
    return keys;
}

QString keyFileString(GKeyFile *keyFile, const char *key)
{
    GError *error = nullptr;
    gchar *value = g_key_file_get_string(keyFile, "Desktop Entry", key, &error);
    if (error != nullptr)
        g_error_free(error);
    const QString result = value != nullptr ? QString::fromUtf8(value).trimmed() : QString();
    g_free(value);
    return result;
}

QString keyFileLocalized(GKeyFile *keyFile, const char *key, const QStringList &locales)
{
    for (const QString &locale : locales) {
        const QByteArray localizedKey = QByteArray(key) + "[" + locale.toUtf8() + "]";
        if (!g_key_file_has_key(keyFile, "Desktop Entry", localizedKey.constData(), nullptr))
            continue;
        const QString value = keyFileString(keyFile, localizedKey.constData());
        if (!value.isEmpty())
            return value;
    }
    return keyFileString(keyFile, key);
}

bool keyFileBool(GKeyFile *keyFile, const char *key)
{
    GError *error = nullptr;
    gboolean value = g_key_file_get_boolean(keyFile, "Desktop Entry", key, &error);
    const bool parsed = error == nullptr;
    if (error != nullptr)
        g_error_free(error);
    return parsed && value;
}

QStringList keyFileStringList(GKeyFile *keyFile, const char *key)
{
    QStringList result;
    GError *error = nullptr;
    gsize length = 0;
    gchar **values = g_key_file_get_string_list(keyFile, "Desktop Entry", key,
                                                &length, &error);
    if (error != nullptr)
        g_error_free(error);
    if (values != nullptr) {
        for (gsize i = 0; i < length; ++i) {
            const QString value = QString::fromUtf8(values[i]).trimmed();
            if (!value.isEmpty())
                result.append(value);
        }
        g_strfreev(values);
    }
    return result;
}

bool desktopAllowed(GKeyFile *keyFile)
{
    QStringList current;
    const QString desktops = environmentString("XDG_CURRENT_DESKTOP");
    for (const QString &part : desktops.split(QLatin1Char(':'), Qt::SkipEmptyParts))
        current.append(part.trimmed());

    const QStringList only = keyFileStringList(keyFile, "OnlyShowIn");
    if (!only.isEmpty()) {
        bool matched = false;
        for (const QString &desktop : current) {
            if (only.contains(desktop)) {
                matched = true;
                break;
            }
        }
        if (!matched)
            return false;
    }
    const QStringList notShow = keyFileStringList(keyFile, "NotShowIn");
    for (const QString &desktop : current) {
        if (notShow.contains(desktop))
            return false;
    }
    return true;
}

bool hasUriScheme(const QString &value)
{
    const int colon = value.indexOf(QLatin1Char(':'));
    if (colon <= 0)
        return false;
    if (value.left(colon).contains(QLatin1Char('/')))
        return false;
    return true;
}

QString unescapePath(const QString &value)
{
    gchar *decoded = g_uri_unescape_string(value.toUtf8().constData(), nullptr);
    if (decoded == nullptr)
        return QString();
    const QString result = fromLocalBytes(decoded);
    g_free(decoded);
    return result;
}

bool resolveDescriptorSource(const QString &descriptorPath, const QString &url,
                             SourceInfo *out)
{
    if (url.isEmpty() || url.contains(QChar::Null))
        return false;
    const auto tryCandidate = [out](const QString &candidate) {
        SourceInfo info;
        if (!querySource(candidate, &info))
            return false;
        *out = info;
        return true;
    };
    if (url.startsWith(QLatin1String("file:"), Qt::CaseInsensitive)) {
        GError *error = nullptr;
        gchar *decoded = g_filename_from_uri(url.toUtf8().constData(), nullptr, &error);
        const bool ok = decoded != nullptr && tryCandidate(fromLocalBytes(decoded));
        g_free(decoded);
        if (error != nullptr)
            g_error_free(error);
        return ok;
    }
    if (hasUriScheme(url))
        return false;
    if (url.startsWith('/')) {
        if (tryCandidate(url))
            return true;
        const QString decoded = unescapePath(url);
        return !decoded.isEmpty() && decoded != url && tryCandidate(decoded);
    }
    const QString descriptorDir = QFileInfo(descriptorPath).absolutePath();
    if (descriptorDir.isEmpty())
        return false;
    const auto resolveRelative = [&descriptorDir](const QString &relative) {
        GFile *base = g_file_new_for_path(QFile::encodeName(descriptorDir).constData());
        GFile *resolved = g_file_resolve_relative_path(base, relative.toUtf8().constData());
        gchar *path = resolved != nullptr ? g_file_get_path(resolved) : nullptr;
        const QString result = fromLocalBytes(path);
        g_free(path);
        if (resolved != nullptr)
            g_object_unref(resolved);
        g_object_unref(base);
        return result;
    };
    const QString rawCandidate = resolveRelative(url);
    if (!rawCandidate.isEmpty() && tryCandidate(rawCandidate))
        return true;
    const QString decoded = unescapePath(url);
    if (decoded.isEmpty() || decoded == url)
        return false;
    const QString decodedCandidate = resolveRelative(decoded);
    return !decodedCandidate.isEmpty() && decodedCandidate != rawCandidate
        && tryCandidate(decodedCandidate);
}

QString stripEllipsis(QString text)
{
    // Match KDE's suggested-name rule: the ellipsis is fine in the menu label
    // but not in the default filename.
    text.remove(QLatin1String("..."));
    text.remove(QString::fromUtf8("\xE2\x80\xA6"));
    return text.trimmed();
}

struct TemplateRecord {
    QString name;
    QString comment;
    QString icon;
    QString source;
    QString group;
    QString suggestedName;
    QString originName;
    bool isDir = false;
};

QString sourceSuffix(const QString &sourcePath)
{
    const QString fileName = QFileInfo(sourcePath).fileName();
    return QFileInfo(fileName).completeSuffix();
}

QString suggestedNameFor(const QString &displayName, const SourceInfo &source)
{
    QString base = stripEllipsis(displayName);
    if (base.isEmpty())
        base = QFileInfo(source.path).completeBaseName();
    if (source.isDir) {
        if (base.isEmpty())
            base = QFileInfo(source.path).fileName();
        return base;
    }
    const QString suffix = sourceSuffix(source.path);
    if (!suffix.isEmpty() && !base.endsWith(QLatin1Char('.') + suffix, Qt::CaseInsensitive))
        base += QLatin1Char('.') + suffix;
    if (base.isEmpty())
        base = QFileInfo(source.path).fileName();
    return base;
}

QString canonicalSource(const QString &path)
{
    QByteArray raw = QFile::encodeName(path);
    GFile *file = g_file_new_for_path(raw.constData());
    gchar *uri = g_file_get_uri(file);
    const QString result = uri != nullptr ? QString::fromUtf8(uri) : cleanPath(path);
    g_free(uri);
    g_object_unref(file);
    return result;
}

bool parseDescriptor(const QString &descriptorPath, const QString &group,
                     const QStringList &locales, TemplateRecord *record)
{
    GKeyFile *keyFile = g_key_file_new();
    GError *error = nullptr;
    if (!g_key_file_load_from_file(keyFile, QFile::encodeName(descriptorPath).constData(),
                                   G_KEY_FILE_NONE, &error)) {
        if (error != nullptr)
            g_error_free(error);
        g_key_file_free(keyFile);
        return false;
    }
    if (!g_key_file_has_group(keyFile, "Desktop Entry")) {
        g_key_file_free(keyFile);
        return false;
    }
    if (keyFileBool(keyFile, "Hidden") || keyFileBool(keyFile, "NoDisplay")
        || !desktopAllowed(keyFile)) {
        g_key_file_free(keyFile);
        return false;
    }
    const QString type = keyFileString(keyFile, "Type");
    if (type.compare(QLatin1String("Link"), Qt::CaseInsensitive) != 0) {
        g_key_file_free(keyFile);
        return false;
    }
    const QString url = keyFileString(keyFile, "URL");
    SourceInfo source;
    if (!resolveDescriptorSource(descriptorPath, url, &source)) {
        g_key_file_free(keyFile);
        return false;
    }
    QString name = keyFileLocalized(keyFile, "Name", locales);
    if (name.isEmpty())
        name = QFileInfo(descriptorPath).completeBaseName();
    if (name.isEmpty())
        name = QFileInfo(source.path).fileName();
    // Descriptor names often end in an ellipsis to prompt for a name; the
    // Create menu entry itself should show the plain template name.
    name = stripEllipsis(name);
    if (name.isEmpty())
        name = QFileInfo(source.path).fileName();
    if (name.isEmpty()) {
        g_key_file_free(keyFile);
        return false;
    }
    record->name = name;
    record->comment = keyFileLocalized(keyFile, "Comment", locales);
    record->icon = keyFileString(keyFile, "Icon");
    record->source = source.path;
    record->group = group;
    record->suggestedName = suggestedNameFor(name, source);
    record->originName = QFileInfo(descriptorPath).fileName();
    record->isDir = source.isDir;
    g_key_file_free(keyFile);
    return true;
}

bool addTemplateRecord(const TemplateRecord &record, QVector<QJsonObject> *entries,
                       QSet<QString> *seenSources, QSet<QString> *seenKeys)
{
    const QString sourceKey = canonicalSource(record.source);
    if (seenSources->contains(sourceKey))
        return false;
    const QString fileName = !record.originName.isEmpty()
        ? record.originName : QFileInfo(record.source).fileName();
    const QString entryKey = record.group + QLatin1Char('\n') + fileName;
    if (seenKeys->contains(entryKey))
        return false;
    seenSources->insert(sourceKey);
    seenKeys->insert(entryKey);
    QJsonObject object;
    object.insert(QStringLiteral("name"), record.name);
    object.insert(QStringLiteral("comment"), record.comment);
    object.insert(QStringLiteral("icon"), record.icon);
    object.insert(QStringLiteral("source"), record.source);
    object.insert(QStringLiteral("group"), record.group);
    object.insert(QStringLiteral("suggestedName"), record.suggestedName);
    object.insert(QStringLiteral("isDir"), record.isDir);
    entries->append(object);
    return true;
}

void collectTemplates(const QString &directory, const QString &group, bool descriptors,
                      const QStringList &locales, QVector<QJsonObject> *entries,
                      QSet<QString> *seenSources, QSet<QString> *seenKeys, int depth)
{
    if (depth > 16 || entries->size() >= 512)
        return;
    QVector<DirChild> children;
    if (!listDirectory(directory, &children))
        return;
    for (const DirChild &child : children) {
        if (child.name.startsWith(QLatin1Char('.')))
            continue;
        if (child.isDir) {
            // Do not follow directory symlinks while walking; that avoids
            // cycles and duplicate entries through linked trees.
            if (child.isSymlink)
                continue;
            const QString nextGroup = group.isEmpty()
                ? child.name : group + QLatin1Char('/') + child.name;
            collectTemplates(child.path, nextGroup, descriptors, locales, entries,
                             seenSources, seenKeys, depth + 1);
            continue;
        }
        if (!child.isFile)
            continue;
        const bool isDesktop = child.name.endsWith(QLatin1String(".desktop"),
                                                   Qt::CaseInsensitive);
        if (isDesktop != descriptors)
            continue;
        if (descriptors) {
            TemplateRecord record;
            if (parseDescriptor(child.path, group, locales, &record))
                addTemplateRecord(record, entries, seenSources, seenKeys);
            continue;
        }
        const QString baseName = QFileInfo(child.name).baseName();
        TemplateRecord record;
        record.name = baseName.isEmpty() ? child.name : baseName;
        record.source = cleanPath(child.path);
        record.group = group;
        record.suggestedName = child.name;
        record.originName = child.name;
        record.isDir = false;
        addTemplateRecord(record, entries, seenSources, seenKeys);
    }
}

bool mapDestinationError(GError *error, bool directory,
                         QString *errorCode, QString *errorMessage)
{
    const int code = error != nullptr ? int(error->code) : int(G_IO_ERROR_FAILED);
    if (code == int(G_IO_ERROR_EXISTS) || code == int(G_IO_ERROR_IS_DIRECTORY)) {
        *errorCode = QStringLiteral("exists");
        *errorMessage = QStringLiteral("A file or folder with that name already exists");
        return false;
    }
    if (code == G_IO_ERROR_NOT_FOUND) {
        *errorCode = QStringLiteral("not-found");
        *errorMessage = QStringLiteral("The parent folder does not exist");
        return false;
    }
    *errorCode = QStringLiteral("failed");
    *errorMessage = directory ? QStringLiteral("Could not create the folder")
                              : QStringLiteral("Could not create the file");
    return false;
}

bool copyFileStream(GFile *source, GFile *destination, bool *existed,
                    QString *errorCode, QString *errorMessage)
{
    GError *error = nullptr;
    GFileOutputStream *output = g_file_create(destination, G_FILE_CREATE_NONE,
                                              nullptr, &error);
    if (output == nullptr) {
        if (existed != nullptr)
            *existed = error != nullptr && error->code == G_IO_ERROR_EXISTS;
        mapDestinationError(error, false, errorCode, errorMessage);
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    GFileInputStream *input = g_file_read(source, nullptr, &error);
    if (input == nullptr) {
        g_output_stream_close(G_OUTPUT_STREAM(output), nullptr, nullptr);
        g_object_unref(output);
        g_file_delete(destination, nullptr, nullptr);
        *errorCode = QStringLiteral("failed");
        *errorMessage = QStringLiteral("Could not read the template");
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    gchar buffer[64 * 1024];
    bool ok = true;
    while (true) {
        gssize count = g_input_stream_read(G_INPUT_STREAM(input), buffer,
                                           sizeof(buffer), nullptr, &error);
        if (count < 0) {
            ok = false;
            break;
        }
        if (count == 0)
            break;
        gsize written = 0;
        if (!g_output_stream_write_all(G_OUTPUT_STREAM(output), buffer, gsize(count),
                                       &written, nullptr, &error)
            || written != gsize(count)) {
            ok = false;
            break;
        }
    }
    g_object_unref(input);
    GError *closeError = nullptr;
    const bool closed = g_output_stream_close(G_OUTPUT_STREAM(output), nullptr, &closeError);
    g_object_unref(output);
    if (closeError != nullptr) {
        if (ok) {
            error = closeError;
            closeError = nullptr;
        }
        g_error_free(closeError);
    }
    if (!ok || !closed) {
        g_file_delete(destination, nullptr, nullptr);
        *errorCode = QStringLiteral("failed");
        *errorMessage = QStringLiteral("Could not copy the template");
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    if (error != nullptr)
        g_error_free(error);
    // Preserve the executable bits when the template carries them; this is a
    // best-effort attribute update, never a reason to fail the creation.
    GFileInfo *sourceInfo = g_file_query_info(source, G_FILE_ATTRIBUTE_UNIX_MODE,
                                              G_FILE_QUERY_INFO_NONE, nullptr, nullptr);
    if (sourceInfo != nullptr) {
        if (g_file_info_has_attribute(sourceInfo, G_FILE_ATTRIBUTE_UNIX_MODE)) {
            const quint32 mode = g_file_info_get_attribute_uint32(
                sourceInfo, G_FILE_ATTRIBUTE_UNIX_MODE);
            g_file_set_attribute_uint32(destination, G_FILE_ATTRIBUTE_UNIX_MODE,
                                        mode & 0777u, G_FILE_QUERY_INFO_NONE,
                                        nullptr, nullptr);
        }
        g_object_unref(sourceInfo);
    }
    return true;
}

void removeTree(GFile *file)
{
    GError *error = nullptr;
    GFileInfo *info = g_file_query_info(file, G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                        G_FILE_QUERY_INFO_NONE, nullptr, &error);
    if (info == nullptr) {
        if (error != nullptr)
            g_error_free(error);
        return;
    }
    const GFileType type = g_file_info_get_file_type(info);
    g_object_unref(info);
    if (type == G_FILE_TYPE_DIRECTORY) {
        GError *enumerateError = nullptr;
        GFileEnumerator *enumerator = g_file_enumerate_children(
            file, G_FILE_ATTRIBUTE_STANDARD_NAME, G_FILE_QUERY_INFO_NONE,
            nullptr, &enumerateError);
        if (enumerator != nullptr) {
            while (GFileInfo *childInfo = g_file_enumerator_next_file(
                       enumerator, nullptr, nullptr)) {
                const char *name = g_file_info_get_name(childInfo);
                if (name != nullptr) {
                    GFile *child = g_file_get_child(file, name);
                    removeTree(child);
                    g_object_unref(child);
                }
                g_object_unref(childInfo);
            }
            g_object_unref(enumerator);
        }
        if (enumerateError != nullptr)
            g_error_free(enumerateError);
        g_file_delete(file, nullptr, nullptr);
        return;
    }
    g_file_delete(file, nullptr, nullptr);
}

bool copyDirectoryContents(GFile *source, GFile *destination, int depth,
                           QString *errorCode, QString *errorMessage)
{
    if (depth > 32) {
        *errorCode = QStringLiteral("failed");
        *errorMessage = QStringLiteral("The template folder is too deep");
        return false;
    }
    GError *error = nullptr;
    GFileEnumerator *enumerator = g_file_enumerate_children(
        source, G_FILE_ATTRIBUTE_STANDARD_NAME "," G_FILE_ATTRIBUTE_STANDARD_TYPE,
        G_FILE_QUERY_INFO_NONE, nullptr, &error);
    if (enumerator == nullptr) {
        *errorCode = QStringLiteral("failed");
        *errorMessage = QStringLiteral("Could not read the template folder");
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    bool ok = true;
    GFileInfo *info = nullptr;
    while (ok && (info = g_file_enumerator_next_file(enumerator, nullptr, &error)) != nullptr) {
        const char *rawName = g_file_info_get_name(info);
        GFileType type = g_file_info_get_file_type(info);
        if (type == G_FILE_TYPE_SYMBOLIC_LINK) {
            GFile *child = g_file_get_child(source, rawName);
            GFileInfo *target = g_file_query_info(child, G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                                  G_FILE_QUERY_INFO_NONE, nullptr, nullptr);
            if (target != nullptr) {
                type = g_file_info_get_file_type(target);
                g_object_unref(target);
            }
            g_object_unref(child);
        }
        if (rawName != nullptr
            && (type == G_FILE_TYPE_DIRECTORY || type == G_FILE_TYPE_REGULAR)) {
            GFile *childSource = g_file_get_child(source, rawName);
            GFile *childDestination = g_file_get_child(destination, rawName);
            if (type == G_FILE_TYPE_DIRECTORY) {
                GError *dirError = nullptr;
                if (!g_file_make_directory(childDestination, nullptr, &dirError)) {
                    ok = false;
                    *errorCode = QStringLiteral("failed");
                    *errorMessage = QStringLiteral("Could not copy the template folder");
                    if (dirError != nullptr)
                        g_error_free(dirError);
                } else {
                    ok = copyDirectoryContents(childSource, childDestination, depth + 1,
                                               errorCode, errorMessage);
                }
            } else {
                ok = copyFileStream(childSource, childDestination, nullptr,
                                    errorCode, errorMessage);
            }
            g_object_unref(childSource);
            g_object_unref(childDestination);
        }
        g_object_unref(info);
        info = nullptr;
    }
    if (error != nullptr) {
        if (ok) {
            *errorCode = QStringLiteral("failed");
            *errorMessage = QStringLiteral("Could not read the template folder");
            ok = false;
        }
        g_error_free(error);
    }
    g_object_unref(enumerator);
    return ok;
}

// ---------------------------------------------------------------- monitoring

struct WatchState {
    TemplateService::Emitter emitter;
    GMainContext *context = nullptr;
    GMainLoop *loop = nullptr;
    QVector<GFileMonitor *> monitors;
    GHashTable *watched = nullptr;
    GSource *pendingNotify = nullptr;
};

void clearMonitors(WatchState &state)
{
    for (GFileMonitor *monitor : state.monitors) {
        g_signal_handlers_disconnect_by_data(monitor, &state);
        g_file_monitor_cancel(monitor);
        g_object_unref(monitor);
    }
    state.monitors.clear();
    if (state.watched != nullptr) {
        g_hash_table_remove_all(state.watched);
    }
}

void addDirectoryMonitor(WatchState &state, const QString &path);
void rebuildMonitors(WatchState &state);

void addWatchedDirectories(WatchState &state, const QString &directory, int depth)
{
    if (depth > 16 || directory.isEmpty())
        return;
    addDirectoryMonitor(state, directory);
    QVector<DirChild> children;
    if (!listDirectory(directory, &children))
        return;
    for (const DirChild &child : children) {
        if (!child.isDir || child.isSymlink)
            continue;
        addWatchedDirectories(state, child.path, depth + 1);
    }
}

void addDirectoryMonitor(WatchState &state, const QString &path)
{
    if (path.isEmpty() || state.watched == nullptr)
        return;
    const QByteArray raw = QFile::encodeName(path);
    if (g_hash_table_contains(state.watched, raw.constData()))
        return;
    g_hash_table_add(state.watched, g_strdup(raw.constData()));
    GFile *file = g_file_new_for_path(raw.constData());
    GError *error = nullptr;
    GFileMonitor *monitor = g_file_monitor_directory(file, G_FILE_MONITOR_NONE,
                                                     nullptr, &error);
    g_object_unref(file);
    if (monitor == nullptr) {
        if (error != nullptr)
            g_error_free(error);
        return;
    }
    g_signal_connect(monitor, "changed", G_CALLBACK(+[](GFileMonitor *, GFile *, GFile *,
                                                        GFileMonitorEvent, gpointer data) {
        auto *state = static_cast<WatchState *>(data);
        if (state->pendingNotify != nullptr)
            return;
        GSource *source = g_timeout_source_new(150);
        g_source_set_callback(source, +[](gpointer data) -> gboolean {
            auto *watch = static_cast<WatchState *>(data);
            watch->pendingNotify = nullptr;
            if (watch->emitter)
                watch->emitter(QJsonObject{{QStringLiteral("event"),
                                            QStringLiteral("templatesChanged")}});
            // New nested directories need their own monitors before the next
            // change; rebuilding here also keeps deleted roots from leaving
            // stale watches behind.
            rebuildMonitors(*watch);
            return G_SOURCE_REMOVE;
        }, state, nullptr);
        state->pendingNotify = source;
        g_source_attach(source, state->context);
        g_source_unref(source);
    }), &state);
    state.monitors.append(monitor);
}

void rebuildMonitors(WatchState &state)
{
    clearMonitors(state);
    if (state.watched == nullptr)
        state.watched = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, nullptr);
    g_main_context_push_thread_default(state.context);
    for (const QString &root : TemplateService::templateRootPaths()) {
        if (isDirectoryPath(root)) {
            addWatchedDirectories(state, root, 0);
            continue;
        }
        // Missing roots (including a not-yet-created ~/Templates) are watched
        // through their nearest existing ancestor so creating the directory
        // wakes the monitor too.
        QString parent = QFileInfo(root).absolutePath();
        while (!parent.isEmpty() && parent != QLatin1String("/")
               && !isDirectoryPath(parent)) {
            const QString next = QFileInfo(parent).absolutePath();
            if (next == parent)
                break;
            parent = next;
        }
        if (!parent.isEmpty() && isDirectoryPath(parent))
            addDirectoryMonitor(state, parent);
    }
    const QString configDir = configDirectory();
    if (!configDir.isEmpty() && isDirectoryPath(configDir))
        addDirectoryMonitor(state, configDir);
    g_main_context_pop_thread_default(state.context);
}

void monitorThreadMain(TemplateService::Impl *impl);

} // namespace

struct TemplateService::Impl {
    Emitter emitter;
    std::thread thread;
    std::mutex mutex;
    std::condition_variable readyCondition;
    GMainLoop *loop = nullptr;
    bool started = false;
    bool ready = false;
    bool stopRequested = false;

    explicit Impl(Emitter sink) : emitter(std::move(sink)) {}
};

namespace {

void monitorThreadMain(TemplateService::Impl *impl)
{
    WatchState state;
    {
        std::lock_guard<std::mutex> lock(impl->mutex);
        state.emitter = impl->emitter;
    }
    state.context = g_main_context_new();
    g_main_context_push_thread_default(state.context);
    state.loop = g_main_loop_new(state.context, FALSE);
    rebuildMonitors(state);
    g_main_context_pop_thread_default(state.context);
    {
        std::lock_guard<std::mutex> lock(impl->mutex);
        impl->ready = true;
        impl->readyCondition.notify_all();
        if (impl->stopRequested) {
            clearMonitors(state);
            if (state.pendingNotify != nullptr) {
                g_source_destroy(state.pendingNotify);
                state.pendingNotify = nullptr;
            }
            g_main_loop_unref(state.loop);
            if (state.watched != nullptr)
                g_hash_table_destroy(state.watched);
            g_main_context_unref(state.context);
            return;
        }
        impl->loop = state.loop;
    }
    g_main_loop_run(state.loop);
    {
        std::lock_guard<std::mutex> lock(impl->mutex);
        impl->loop = nullptr;
    }
    g_main_context_push_thread_default(state.context);
    clearMonitors(state);
    if (state.pendingNotify != nullptr) {
        g_source_destroy(state.pendingNotify);
        state.pendingNotify = nullptr;
    }
    g_main_context_pop_thread_default(state.context);
    if (state.watched != nullptr)
        g_hash_table_destroy(state.watched);
    g_main_loop_unref(state.loop);
    g_main_context_unref(state.context);
}

void ensureWatcher(TemplateService::Impl &impl)
{
    std::unique_lock<std::mutex> lock(impl.mutex);
    if (impl.started || impl.stopRequested)
        return;
    impl.started = true;
    impl.thread = std::thread(monitorThreadMain, &impl);
    impl.readyCondition.wait(lock, [&impl] { return impl.ready || impl.stopRequested; });
}

} // namespace

TemplateService::TemplateService(Emitter emitter)
    : _impl(std::make_unique<Impl>(std::move(emitter)))
{
}

TemplateService::~TemplateService()
{
    if (_impl == nullptr)
        return;
    {
        std::lock_guard<std::mutex> lock(_impl->mutex);
        _impl->stopRequested = true;
        if (_impl->loop != nullptr)
            g_main_loop_quit(_impl->loop);
        _impl->readyCondition.notify_all();
    }
    if (_impl->thread.joinable())
        _impl->thread.join();
}

QStringList TemplateService::templateRootPaths()
{
    QStringList roots;
    const QString userTemplates = userTemplateDirectory();
    if (!userTemplates.isEmpty())
        roots.append(userTemplates);
    roots.append(dataTemplateDirectories());
    QStringList unique;
    QSet<QString> seen;
    for (const QString &root : roots) {
        const QString cleaned = cleanPath(root);
        if (cleaned.isEmpty() || seen.contains(cleaned))
            continue;
        seen.insert(cleaned);
        unique.append(cleaned);
    }
    return unique;
}

QJsonObject TemplateService::list()
{
    ensureWatcher(*_impl);
    const QStringList locales = localeCandidates();
    const QStringList roots = templateRootPaths();
    QVector<QJsonObject> entries;
    QSet<QString> seenSources;
    QSet<QString> seenKeys;
    for (const QString &root : roots) {
        if (!isDirectoryPath(root))
            continue;
        // KDE gives .desktop descriptors priority over raw files in the same
        // directory; user roots are visited first so user entries override
        // system templates with the same source identity.
        collectTemplates(root, QString(), true, locales, &entries,
                         &seenSources, &seenKeys, 0);
        collectTemplates(root, QString(), false, locales, &entries,
                         &seenSources, &seenKeys, 0);
    }
    std::sort(entries.begin(), entries.end(), [](const QJsonObject &a, const QJsonObject &b) {
        const QString groupA = a.value(QStringLiteral("group")).toString();
        const QString groupB = b.value(QStringLiteral("group")).toString();
        if (groupA != groupB) {
            if (groupA.isEmpty())
                return true;
            if (groupB.isEmpty())
                return false;
            const int byGroup = QString::compare(groupA, groupB, Qt::CaseInsensitive);
            if (byGroup != 0)
                return byGroup < 0;
        }
        const int byName = QString::compare(a.value(QStringLiteral("name")).toString(),
                                            b.value(QStringLiteral("name")).toString(),
                                            Qt::CaseInsensitive);
        if (byName != 0)
            return byName < 0;
        return a.value(QStringLiteral("source")).toString()
            < b.value(QStringLiteral("source")).toString();
    });
    QJsonArray templates;
    for (const QJsonObject &entry : entries)
        templates.append(entry);
    QJsonArray rootArray;
    for (const QString &root : roots)
        rootArray.append(root);
    return QJsonObject{
        {QStringLiteral("templates"), templates},
        {QStringLiteral("roots"), rootArray},
    };
}

bool TemplateService::createFromTemplate(const QByteArray &destination,
                                         const QString &templateSource,
                                         QString *errorCode,
                                         QString *errorMessage)
{
    const auto fail = [errorCode, errorMessage](const QString &code,
                                               const QString &message) {
        if (errorCode != nullptr)
            *errorCode = code;
        if (errorMessage != nullptr)
            *errorMessage = message;
        return false;
    };
    if (destination.isEmpty() || destination == "/")
        return fail(QStringLiteral("invalid-name"), QStringLiteral("Choose a name"));
    if (templateSource.isEmpty() || !templateSource.startsWith(QLatin1Char('/'))
        || templateSource.contains(QChar::Null))
        return fail(QStringLiteral("invalid-argument"), QStringLiteral("Choose a template"));
    if (QString::fromLocal8Bit(destination).contains(QLatin1Char('\0')))
        return fail(QStringLiteral("invalid-argument"), QStringLiteral("Choose a name"));

    SourceInfo sourceInfo;
    if (!querySource(templateSource, &sourceInfo)) {
        // Distinguish a vanished template from an unusable path.
        GFile *probe = g_file_new_for_path(QFile::encodeName(templateSource).constData());
        GFileInfo *info = g_file_query_info(probe, G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                            G_FILE_QUERY_INFO_NONE, nullptr, nullptr);
        const bool exists = info != nullptr;
        if (info != nullptr)
            g_object_unref(info);
        g_object_unref(probe);
        return fail(exists ? QStringLiteral("failed") : QStringLiteral("not-found"),
                    exists ? QStringLiteral("Could not read the template")
                           : QStringLiteral("The template no longer exists"));
    }

    const QByteArray sourceRaw = QFile::encodeName(sourceInfo.path);
    GFile *source = g_file_new_for_path(sourceRaw.constData());
    GFile *destinationFile = g_file_new_for_path(destination.constData());
    QString code;
    QString message;
    bool ok = false;
    if (sourceInfo.isDir) {
        GError *error = nullptr;
        if (!g_file_make_directory(destinationFile, nullptr, &error)) {
            mapDestinationError(error, true, &code, &message);
            if (error != nullptr)
                g_error_free(error);
        } else {
            ok = copyDirectoryContents(source, destinationFile, 0, &code, &message);
            if (!ok)
                removeTree(destinationFile);
        }
    } else {
        ok = copyFileStream(source, destinationFile, nullptr, &code, &message);
    }
    g_object_unref(destinationFile);
    g_object_unref(source);
    if (!ok)
        return fail(code.isEmpty() ? QStringLiteral("failed") : code,
                    message.isEmpty() ? QStringLiteral("Could not copy the template") : message);
    return true;
}
