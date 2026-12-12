#include "applicationservice.h"
#include "filestat.h"
#include "requestidentity.h"

#include <QDir>
#include <QFileInfo>
#include <QHash>
#include <QJsonArray>
#include <QMimeDatabase>
#include <QSet>
#include <QStandardPaths>
#include <QStringList>
#include <QVector>

#include <algorithm>

#ifdef HAVE_GIO
// GDBus introspection calls a struct member `signals`; Qt's keyword macro
// rewrites it before the header can declare the field.
#ifdef signals
#undef signals
#endif
#include <gio/gdesktopappinfo.h>
#include <gio/gio.h>
#endif

namespace {

Reply unavailable()
{
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("Application discovery requires GIO"));
}

#ifdef HAVE_GIO

struct AppRecord {
    QByteArray id;
    QString name;
    QString icon;
};

// One process-lifetime view of the desktop entry database. GIO keeps its own
// desktop-file index; this catalog only caches the filtered, ordered records
// the two surfaces consume and the per-MIME association lists resolved from
// the system's mimeapps files.
struct Catalog {
    bool initialized = false;
    bool dirty = true;
    GMainContext *context = nullptr;
    QVector<GFileMonitor *> monitors;
    QVector<AppRecord> apps;
    QHash<QByteArray, int> appIndex;
    QHash<QString, QVector<QByteArray>> typeApps;
    QHash<QString, QString> typeDefaults;

    ~Catalog()
    {
        for (GFileMonitor *monitor : monitors) {
            g_signal_handlers_disconnect_by_data(monitor, this);
            g_file_monitor_cancel(monitor);
            g_object_unref(monitor);
        }
        if (context)
            g_main_context_unref(context);
    }
};

void onMonitorChanged(GFileMonitor *, GFile *, GFile *, GFileMonitorEvent, gpointer data)
{
    // The monitor callback runs on the Applications lane. It only raises the
    // dirty flag; the next request pumps the context and rebuilds the caches,
    // so no filesystem work happens inside the signal emission.
    static_cast<Catalog *>(data)->dirty = true;
}

QString desktopName()
{
    const QString current = qEnvironmentVariable("XDG_CURRENT_DESKTOP");
    const QString first = current.split(QLatin1Char(':')).value(0).trimmed();
    return first.toLower();
}

QStringList applicationDirs()
{
    QStringList dirs;
    const QString dataHome = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
    if (!dataHome.isEmpty())
        dirs.append(dataHome + QStringLiteral("/applications"));
    const QStringList dataDirs = QStandardPaths::standardLocations(QStandardPaths::GenericDataLocation);
    for (const QString &dir : dataDirs)
        dirs.append(dir + QStringLiteral("/applications"));
    dirs.removeDuplicates();
    return dirs;
}

// The files that carry association overrides: the user's mimeapps.list, the
// desktop-specific list and the system data directories, in the precedence
// order the specification defines.
QStringList mimeappsFiles()
{
    QStringList files;
    const QString configHome = QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation);
    if (!configHome.isEmpty()) {
        files.append(configHome + QStringLiteral("/mimeapps.list"));
        const QString desktop = desktopName();
        if (!desktop.isEmpty())
            files.append(configHome + QLatin1Char('/') + desktop + QStringLiteral("-mimeapps.list"));
    }
    const QString dataHome = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
    if (!dataHome.isEmpty())
        files.append(dataHome + QStringLiteral("/applications/mimeapps.list"));
    const QStringList dataDirs = QStandardPaths::standardLocations(QStandardPaths::GenericDataLocation);
    for (const QString &dir : dataDirs)
        files.append(dir + QStringLiteral("/applications/mimeapps.list"));
    // MimeType= declarations reach GIO through the cache update-desktop-database
    // writes beside the entries, so a regenerated cache invalidates the
    // association lists the same way an override does.
    for (const QString &dir : applicationDirs())
        files.append(dir + QStringLiteral("/mimeinfo.cache"));
    files.removeDuplicates();
    return files;
}

void watch(Catalog &catalog, const QString &path, bool directory)
{
    GFile *file = g_file_new_for_path(path.toUtf8().constData());
    GError *error = nullptr;
    GFileMonitor *monitor = directory
        ? g_file_monitor_directory(file, G_FILE_MONITOR_NONE, nullptr, &error)
        : g_file_monitor_file(file, G_FILE_MONITOR_NONE, nullptr, &error);
    g_object_unref(file);
    if (monitor == nullptr) {
        if (error != nullptr)
            g_error_free(error);
        return;
    }
    g_signal_connect(monitor, "changed", G_CALLBACK(onMonitorChanged), &catalog);
    catalog.monitors.append(monitor);
}

void initializeMonitors(Catalog &catalog)
{
    // Desktop entries and association overrides are watched with inotify
    // sources attached to this private main context. Requests drain the
    // context without blocking, so an installation or an override reaches the
    // cache on the next lookup rather than on a timer.
    catalog.context = g_main_context_new();
    g_main_context_push_thread_default(catalog.context);
    for (const QString &dir : applicationDirs())
        watch(catalog, dir, true);
    for (const QString &file : mimeappsFiles())
        watch(catalog, file, false);
    g_main_context_pop_thread_default(catalog.context);
    catalog.initialized = true;
}

void pump(Catalog &catalog)
{
    if (!catalog.initialized)
        initializeMonitors(catalog);
    if (catalog.context != nullptr) {
        g_main_context_push_thread_default(catalog.context);
        while (g_main_context_pending(catalog.context))
            g_main_context_iteration(catalog.context, false);
        g_main_context_pop_thread_default(catalog.context);
    }
    if (!catalog.dirty)
        return;
    catalog.dirty = false;
    catalog.apps.clear();
    catalog.appIndex.clear();
    catalog.typeApps.clear();
    catalog.typeDefaults.clear();
}

QString iconString(GAppInfo *info)
{
    GIcon *icon = g_app_info_get_icon(info);
    if (icon == nullptr)
        return QString();
    if (G_IS_THEMED_ICON(icon)) {
        const gchar *const *names = g_themed_icon_get_names(G_THEMED_ICON(icon));
        if (names != nullptr && names[0] != nullptr)
            return QString::fromUtf8(names[0]);
        return QString();
    }
    if (G_IS_FILE_ICON(icon)) {
        GFile *file = g_file_icon_get_file(G_FILE_ICON(icon));
        if (file == nullptr)
            return QString();
        char *uri = g_file_get_uri(file);
        const QString result = uri != nullptr ? QString::fromUtf8(uri) : QString();
        g_free(uri);
        return result;
    }
    char *serialized = g_icon_to_string(icon);
    const QString result = serialized != nullptr ? QString::fromUtf8(serialized) : QString();
    g_free(serialized);
    return result;
}

// The desktop entry rules that decide whether the entry belongs in a
// user-facing application list: NoDisplay/Hidden/OnlyShowIn through GIO,
// a usable Exec or D-Bus activation, and a TryExec that resolves on PATH.
bool userLaunchable(GDesktopAppInfo *info)
{
    if (g_desktop_app_info_get_is_hidden(info))
        return false;
    if (!g_app_info_should_show(G_APP_INFO(info)))
        return false;
    const bool dbusActivatable = g_desktop_app_info_get_boolean(info, QStringLiteral("DBusActivatable").toUtf8().constData());
    const char *executable = g_app_info_get_executable(G_APP_INFO(info));
    if (!dbusActivatable && (executable == nullptr || *executable == '\0'))
        return false;
    gchar *tryExec = g_desktop_app_info_get_string(info, "TryExec");
    bool present = true;
    if (tryExec != nullptr && *tryExec != '\0') {
        gchar *found = g_find_program_in_path(tryExec);
        present = found != nullptr;
        g_free(found);
    }
    g_free(tryExec);
    return present;
}

void rebuildInventory(Catalog &catalog)
{
    if (!catalog.apps.isEmpty())
        return;
    GList *all = g_app_info_get_all();
    QSet<QByteArray> seen;
    for (GList *item = all; item != nullptr; item = item->next) {
        if (!G_IS_DESKTOP_APP_INFO(item->data))
            continue;
        auto *info = G_DESKTOP_APP_INFO(item->data);
        const char *id = g_app_info_get_id(G_APP_INFO(info));
        if (id == nullptr || *id == '\0' || seen.contains(QByteArray(id)))
            continue;
        if (!userLaunchable(info))
            continue;
        const char *display = g_app_info_get_display_name(G_APP_INFO(info));
        const char *plain = g_app_info_get_name(G_APP_INFO(info));
        AppRecord record;
        record.id = QByteArray(id);
        record.name = QString::fromUtf8(display != nullptr ? display : (plain != nullptr ? plain : ""));
        if (record.name.isEmpty())
            record.name = QString::fromUtf8(id);
        record.icon = iconString(G_APP_INFO(info));
        seen.insert(record.id);
        catalog.apps.append(record);
    }
    g_list_free_full(all, g_object_unref);
    std::sort(catalog.apps.begin(), catalog.apps.end(), [](const AppRecord &a, const AppRecord &b) {
        const int byName = QString::compare(a.name, b.name, Qt::CaseInsensitive);
        return byName != 0 ? byName < 0 : a.id < b.id;
    });
    for (int i = 0; i < catalog.apps.size(); ++i)
        catalog.appIndex.insert(catalog.apps.at(i).id, i);
}

const QVector<AppRecord> &inventory(Catalog &catalog)
{
    pump(catalog);
    rebuildInventory(catalog);
    return catalog.apps;
}

QVector<QByteArray> associatedIds(Catalog &catalog, const QString &mimeType)
{
    const auto cached = catalog.typeApps.constFind(mimeType);
    if (cached != catalog.typeApps.constEnd())
        return cached.value();
    GList *list = g_app_info_get_all_for_type(mimeType.toUtf8().constData());
    QVector<QByteArray> ids;
    QSet<QByteArray> seen;
    rebuildInventory(catalog);
    for (GList *item = list; item != nullptr; item = item->next) {
        if (!G_IS_DESKTOP_APP_INFO(item->data))
            continue;
        auto *info = G_DESKTOP_APP_INFO(item->data);
        const char *id = g_app_info_get_id(G_APP_INFO(info));
        if (id == nullptr || *id == '\0')
            continue;
        const QByteArray key(id);
        if (seen.contains(key))
            continue;
        // The association list may name an entry whose executable has since
        // disappeared; only applications the picker would also show are
        // offered here.
        if (!catalog.appIndex.contains(key))
            continue;
        seen.insert(key);
        ids.append(key);
    }
    g_list_free_full(list, g_object_unref);
    catalog.typeApps.insert(mimeType, ids);
    return ids;
}

QString defaultId(Catalog &catalog, const QString &mimeType)
{
    const auto cached = catalog.typeDefaults.constFind(mimeType);
    if (cached != catalog.typeDefaults.constEnd())
        return cached.value();
    QString id;
    GAppInfo *info = g_app_info_get_default_for_type(mimeType.toUtf8().constData(), false);
    if (info != nullptr) {
        const char *name = g_app_info_get_id(info);
        if (name != nullptr)
            id = QString::fromUtf8(name);
        g_object_unref(info);
    }
    catalog.typeDefaults.insert(mimeType, id);
    return id;
}

QString mimeForPath(const QString &path, bool *missing)
{
    *missing = false;
    const QFileInfo info(path);
    if (!info.exists()) {
        *missing = true;
        return QString();
    }
    if (info.isDir())
        return QStringLiteral("inode/directory");
    static thread_local QMimeDatabase database;
    return database.mimeTypeForFile(path, QMimeDatabase::MatchDefault).name();
}

QJsonObject recordJson(const AppRecord &record, bool isDefault)
{
    return QJsonObject{
        {QStringLiteral("id"), QString::fromUtf8(record.id)},
        {QStringLiteral("name"), record.name},
        {QStringLiteral("icon"), record.icon},
        {QStringLiteral("default"), isDefault},
    };
}

Catalog &catalog()
{
    static thread_local Catalog instance;
    return instance;
}

#endif // HAVE_GIO

} // namespace

bool ApplicationService::available()
{
#ifdef HAVE_GIO
    return true;
#else
    return false;
#endif
}

Reply ApplicationService::applications()
{
    if (!available())
        return unavailable();
#ifdef HAVE_GIO
    Catalog &state = catalog();
    const QVector<AppRecord> &apps = inventory(state);
    QJsonArray list;
    for (const AppRecord &record : apps)
        list.append(recordJson(record, false));
    return Reply::ok(QJsonObject{{QStringLiteral("apps"), list}});
#else
    return unavailable();
#endif
}

Reply ApplicationService::candidates(const QJsonObject &request)
{
    if (!available())
        return unavailable();
#ifdef HAVE_GIO
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A file or folder is required"));
    Catalog &state = catalog();
    // Drain the monitors before any cache is read: an installed entry or a
    // changed mimeapps list must be visible to this request, not the next one.
    pump(state);
    QStringList types;
    bool unknown = false;
    const QJsonArray requestedMimes = request.value(QStringLiteral("mimes")).toArray();
    for (int index = 0; index < paths.size(); ++index) {
        QByteArray raw;
        QString display;
        if (!decodeRequestPath(paths.at(index), &raw, &display)) {
            return Reply::fail(QStringLiteral("invalid-path"),
                               QStringLiteral("The path identity is malformed"));
        }
        FileStat facts;
        if (!statPath(raw, false, &facts, nullptr)) {
            return Reply::fail(QStringLiteral("not-found"),
                               QStringLiteral("This path does not exist"));
        }
        QString mime = requestPathMime(paths.at(index));
        if (mime.isEmpty() && index < requestedMimes.size())
            mime = requestedMimes.at(index).toString();
        // A directory always resolves. A file resolves through the
        // shared-mime-info database; when that database cannot type it, no
        // association list is truthful and the picker remains the answer.
        if (mime.isEmpty()) {
            if (facts.isDir()) {
                mime = QStringLiteral("inode/directory");
            } else {
                bool missing = false;
                mime = mimeForPath(display, &missing);
                if (missing)
                    mime.clear();
            }
        }
        if (mime.isEmpty()) {
            unknown = true;
            continue;
        }
        if (!types.contains(mime))
            types.append(mime);
    }

    QJsonArray mimeArray;
    for (const QString &type : types)
        mimeArray.append(type);

    if (unknown) {
        // A selection containing a path this system cannot type has no
        // truthful association list; the picker stays the way to choose an
        // application for it.
        return Reply::ok(QJsonObject{
            {QStringLiteral("mimeTypes"), mimeArray},
            {QStringLiteral("unknown"), true},
            {QStringLiteral("mixed"), types.size() > 1},
            {QStringLiteral("apps"), QJsonArray()},
            {QStringLiteral("recentApps"), QJsonArray()},
            {QStringLiteral("defaultId"), QString()},
            {QStringLiteral("sharedDefaultId"), QString()},
        });
    }

    // Multi-selection semantics: an application is offered only when it is
    // registered for every selected type, matching the spec's "can open all
    // of these" question. A mixed selection can therefore legitimately have
    // no compatible application, and the picker entry stays available.
    QVector<QByteArray> common;
    bool first = true;
    for (const QString &type : types) {
        const QVector<QByteArray> ids = associatedIds(state, type);
        if (first) {
            common = ids;
            first = false;
            continue;
        }
        QSet<QByteArray> keep;
        for (const QByteArray &id : ids)
            keep.insert(id);
        common.erase(std::remove_if(common.begin(), common.end(),
                                    [&](const QByteArray &id) { return !keep.contains(id); }),
                     common.end());
    }

    // History is owned by the shell (it is a UI preference), but resolving the
    // ids here keeps a second application inventory out of the window. The ids
    // are matched against the same catalog the picker lists, so an entry that
    // is gone or no longer user-launchable is dropped instead of offered.
    QJsonArray recentApps;
    if (!types.isEmpty()) {
        const QJsonArray requested = request.value(QStringLiteral("recent"))
                                         .toObject()
                                         .value(types.first())
                                         .toArray();
        QSet<QString> seenRecent;
        for (const QJsonValue &value : requested) {
            const QString id = value.toString();
            if (id.isEmpty() || seenRecent.contains(id))
                continue;
            const int index = state.appIndex.value(id.toUtf8(), -1);
            if (index < 0)
                continue;
            seenRecent.insert(id);
            recentApps.append(recordJson(state.apps.at(index), false));
            if (recentApps.size() >= 3)
                break;
        }
    }

    // The "Open" entry wears the default application's icon only when every
    // selected type resolves to that same application. A folder or a mixed
    // selection cannot name one, so it stays with the generic glyph.
    QString sharedDefault;
    for (const QString &type : types) {
        const QString id = defaultId(state, type);
        if (id.isEmpty() || (!sharedDefault.isEmpty() && sharedDefault != id)) {
            sharedDefault.clear();
            break;
        }
        sharedDefault = id;
    }

    const QString preferred = types.isEmpty() ? QString() : defaultId(state, types.first());
    QVector<QByteArray> ordered = common;
    std::sort(ordered.begin(), ordered.end(), [&](const QByteArray &a, const QByteArray &b) {
        const QString idA = QString::fromUtf8(a);
        const QString idB = QString::fromUtf8(b);
        if (idA == preferred && idB != preferred)
            return true;
        if (idB == preferred && idA != preferred)
            return false;
        const AppRecord &recordA = state.apps.at(state.appIndex.value(a));
        const AppRecord &recordB = state.apps.at(state.appIndex.value(b));
        const int byName = QString::compare(recordA.name, recordB.name, Qt::CaseInsensitive);
        return byName != 0 ? byName < 0 : a < b;
    });

    QJsonArray apps;
    for (const QByteArray &id : ordered) {
        const int index = state.appIndex.value(id, -1);
        if (index < 0)
            continue;
        apps.append(recordJson(state.apps.at(index), QString::fromUtf8(id) == preferred));
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("mimeTypes"), mimeArray},
        {QStringLiteral("unknown"), false},
        {QStringLiteral("mixed"), types.size() > 1},
        {QStringLiteral("apps"), apps},
        {QStringLiteral("recentApps"), recentApps},
        {QStringLiteral("defaultId"), preferred},
        {QStringLiteral("sharedDefaultId"), sharedDefault},
    });
#else
    Q_UNUSED(request)
    return unavailable();
#endif
}

Reply ApplicationService::launch(const QJsonObject &request)
{
    if (!available())
        return unavailable();
#ifdef HAVE_GIO
    const QString appId = request.value(QStringLiteral("appId")).toString();
    const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
    // The caller may send file URIs built from raw path bytes. GIO hands the
    // decoded bytes to the application, so a name that is not valid UTF-8
    // still reaches the intended file.
    const QJsonArray uris = request.value(QStringLiteral("uris")).toArray();
    if (appId.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("An application is required"));
    if (paths.isEmpty() && uris.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A file or folder is required"));

    QVector<QByteArray> rawPaths;
    if (uris.isEmpty()) {
        rawPaths.reserve(paths.size());
        for (const QJsonValue &value : paths) {
            QByteArray raw;
            if (!decodeRequestPath(value, &raw))
                return Reply::fail(QStringLiteral("invalid-path"),
                                   QStringLiteral("The path identity is malformed"));
            FileStat facts;
            if (!statPath(raw, false, &facts, nullptr))
                return Reply::fail(QStringLiteral("not-found"),
                                   QStringLiteral("This path does not exist"));
            rawPaths.append(std::move(raw));
        }
    }

    auto *info = g_desktop_app_info_new(appId.toUtf8().constData());
    if (info == nullptr)
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("The application is no longer installed"));
    if (!userLaunchable(info)) {
        g_object_unref(info);
        return Reply::fail(QStringLiteral("unavailable"),
                           QStringLiteral("The application is no longer available"));
    }

    GList *files = nullptr;
    if (!uris.isEmpty()) {
        for (const QJsonValue &value : uris) {
            const QString uri = value.toString();
            if (uri.isEmpty()) {
                g_list_free_full(files, g_object_unref);
                g_object_unref(info);
                return Reply::fail(QStringLiteral("invalid-argument"),
                                   QStringLiteral("A file URI is required"));
            }
            files = g_list_append(files, g_file_new_for_uri(uri.toUtf8().constData()));
        }
    } else {
        // Pass the raw bytes, not QFileInfo's display text, so a filename
        // that is not valid UTF-8 still reaches the intended file.
        for (const QByteArray &raw : rawPaths)
            files = g_list_append(files, g_file_new_for_path(raw.constData()));
    }
    GAppLaunchContext *context = g_app_launch_context_new();
    GError *error = nullptr;
    // GIO expands the desktop entry's Exec field codes, spawns argv directly
    // (no shell), honours Terminal=true and routes DBusActivatable entries
    // through D-Bus activation.
    const gboolean launched = g_app_info_launch(G_APP_INFO(info), files, context, &error);
    const int count = int(uris.isEmpty() ? rawPaths.size() : uris.size());
    g_object_unref(context);
    g_list_free_full(files, g_object_unref);
    g_object_unref(info);
    if (!launched) {
        QString message = QStringLiteral("Could not launch the application");
        if (error != nullptr) {
            message = QString::fromUtf8(error->message);
            g_error_free(error);
        }
        return Reply::fail(QStringLiteral("failed"), message);
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("appId"), appId},
        {QStringLiteral("launched"), true},
        {QStringLiteral("count"), count},
    });
#else
    Q_UNUSED(request)
    return unavailable();
#endif
}
