#include "remoteservice.h"
#include "operationsummary.h"
#include "fileentry.h"
#include "requestidentity.h"
#include "deviceservice.h"

#include <QCryptographicHash>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QSaveFile>
#include <QSet>
#include <QMimeDatabase>
#include <QMimeType>
#include <QRegularExpression>
#include <QUuid>
#include <QUrl>

#include <memory>
#include <utility>

#ifdef HAVE_GIO
// GDBus introspection calls a struct member `signals`; Qt's keyword macro
// would otherwise make the GIO headers unparsable.
#ifdef signals
#undef signals
#endif
#include <gio/gio.h>
#endif

namespace {

#ifdef HAVE_GIO

constexpr const char *kRemoteAttributes =
    "standard::name,standard::type,standard::size,standard::content-type,"
    "standard::is-symlink,standard::symlink-target,time::modified,time::created,"
    "unix::mode,unix::uid,unix::gid,access::can-read,access::can-write,"
    "access::can-execute";

QString gioErrorText(GError *error, const QString &fallback)
{
    const QString text = error != nullptr ? QString::fromUtf8(error->message) : QString();
    if (error != nullptr)
        g_error_free(error);
    return text.isEmpty() ? fallback : text;
}

struct RemoteMountState {
    GMainContext *context = g_main_context_new();
    GMainLoop *loop = g_main_loop_new(context, FALSE);
    GCancellable *cancel;
    QByteArray password;
    QByteArray username;
    bool ok = false;
    bool needsAuth = false;
    QString error;

    explicit RemoteMountState(const CancelToken &jobToken) : cancel(jobToken.gio())
    {
        g_main_context_push_thread_default(context);
    }

    ~RemoteMountState()
    {
        g_main_loop_unref(loop);
        g_main_context_pop_thread_default(context);
        g_main_context_unref(context);
    }
};

void remoteAskPassword(GMountOperation *operation, gchar *, gchar *defaultUser,
                       gchar *defaultDomain, GAskPasswordFlags flags, gpointer data)
{
    auto *state = static_cast<RemoteMountState *>(data);
    if (state->password.isEmpty()) {
        // Abort instead of letting GIO retry with an empty secret. The UI
        // receives auth-required and asks the user once.
        state->needsAuth = true;
        g_mount_operation_reply(operation, G_MOUNT_OPERATION_ABORTED);
        return;
    }
    g_mount_operation_set_password(operation, state->password.constData());
    if ((flags & G_ASK_PASSWORD_NEED_USERNAME) != 0) {
        const char *user = !state->username.isEmpty() ? state->username.constData()
            : (defaultUser != nullptr ? defaultUser : nullptr);
        if (user != nullptr)
            g_mount_operation_set_username(operation, user);
    }
    if ((flags & G_ASK_PASSWORD_NEED_DOMAIN) != 0 && defaultDomain != nullptr)
        g_mount_operation_set_domain(operation, defaultDomain);
    g_mount_operation_reply(operation, G_MOUNT_OPERATION_HANDLED);
}

void remoteMountFinished(GObject *source, GAsyncResult *result, gpointer data)
{
    auto *state = static_cast<RemoteMountState *>(data);
    GError *error = nullptr;
    state->ok = g_file_mount_enclosing_volume_finish(G_FILE(source), result, &error);
    if (!state->ok) {
        if (error != nullptr && g_error_matches(error, G_IO_ERROR, G_IO_ERROR_ALREADY_MOUNTED)) {
            state->ok = true;
            g_error_free(error);
            error = nullptr;
        } else {
            state->error = gioErrorText(error, QStringLiteral("Could not connect to this location"));
        }
    }
    g_main_loop_quit(state->loop);
}

enum class MountStatus { Ready, NeedsAuth, Error, Cancelled };

MountStatus ensureMounted(const QString &uri, const QString &username,
                          const QString &password, const CancelToken &cancel,
                          QString *error, GFileInfo **rootInfo = nullptr)
{
    GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
    GError *queryError = nullptr;
    GFileInfo *probe = g_file_query_info(file,
        rootInfo != nullptr ? kRemoteAttributes : G_FILE_ATTRIBUTE_STANDARD_TYPE,
        G_FILE_QUERY_INFO_NONE, cancel.gio(), &queryError);
    if (probe != nullptr) {
        if (rootInfo != nullptr)
            *rootInfo = probe;
        else
            g_object_unref(probe);
        g_object_unref(file);
        return MountStatus::Ready;
    }

    const bool notMounted = g_error_matches(queryError, G_IO_ERROR, G_IO_ERROR_NOT_MOUNTED);
    if (!notMounted) {
        const bool missing = g_error_matches(queryError, G_IO_ERROR, G_IO_ERROR_NOT_FOUND);
        *error = gioErrorText(queryError, QStringLiteral("Could not reach this network location"));
        g_object_unref(file);
        if (cancel.cancelled())
            return MountStatus::Cancelled;
        // A missing create target still belongs to a mounted volume.
        return missing ? MountStatus::Ready : MountStatus::Error;
    }
    g_clear_error(&queryError);

    RemoteMountState state(cancel);
    state.password = password.toUtf8();
    const QUrl parsed(uri);
    const QString requestedUser = username.trimmed();
    state.username = (requestedUser.isEmpty() ? parsed.userName() : requestedUser).toUtf8();
    GMountOperation *operation = g_mount_operation_new();
    g_signal_connect(operation, "ask-password", G_CALLBACK(remoteAskPassword), &state);
    g_file_mount_enclosing_volume(file, G_MOUNT_MOUNT_NONE, operation, state.cancel,
                                  remoteMountFinished, &state);
    g_main_loop_run(state.loop);
    g_signal_handlers_disconnect_by_func(operation,
        reinterpret_cast<gpointer>(remoteAskPassword), &state);
    g_object_unref(operation);
    state.password.fill('\0');
    g_object_unref(file);

    if (cancel.cancelled()) {
        if (error != nullptr)
            *error = QStringLiteral("The network connection was cancelled");
        return MountStatus::Cancelled;
    }
    if (state.needsAuth) {
        if (error != nullptr)
            *error = QStringLiteral("Authentication is required for this network location");
        return MountStatus::NeedsAuth;
    }
    if (!state.ok) {
        if (error != nullptr)
            *error = state.error.isEmpty()
                ? QStringLiteral("Could not connect to this network location")
                : state.error;
        return MountStatus::Error;
    }
    return MountStatus::Ready;
}

QString uriName(const QString &uri, const QString &fallback)
{
    const QString name = RemoteService::displayName(uri);
    return name.isEmpty() ? fallback : name;
}

bool hasUid(GFileInfo *info)
{
    return g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_UID);
}

// Whether this process may create entries in a directory, derived from
// the two facts GIO already fetched for the listing: the filesystem's
// read-only flag (a mounted read-only share) and the directory's
// access::can-write. The answer is tri-state: Supported is a confirmed
// yes, Denied a confirmed no, and Unknown means the protocol cannot
// say (no access attribute, or FTP's synthesized bits, which report
// can-write=false even though STOR/MKD work). Unknown is never silently
// upgraded to Supported: the wire carries the state, the window keeps
// the action enabled, and the mutation itself arbitrates.
struct RemoteWriteAccess {
    enum class State { Supported, Denied, Unknown };
    State state = State::Unknown;
    bool readOnlyMount = false;
    bool writable() const { return state != State::Denied; }
    QString stateName() const
    {
        return state == State::Supported ? QStringLiteral("supported")
            : state == State::Denied ? QStringLiteral("denied")
            : QStringLiteral("unknown");
    }
};

RemoteWriteAccess writeAccessFor(const QString &uri, GFileInfo *dirInfo, GFileInfo *fsInfo)
{
    RemoteWriteAccess access;
    if (fsInfo != nullptr
        && g_file_info_has_attribute(fsInfo, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY)
        && g_file_info_get_attribute_boolean(fsInfo, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY)) {
        access.state = RemoteWriteAccess::State::Denied;
        access.readOnlyMount = true;
        return access;
    }
    if (dirInfo != nullptr
        && g_file_info_has_attribute(dirInfo, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)) {
        if (g_file_info_get_attribute_boolean(dirInfo, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)) {
            access.state = RemoteWriteAccess::State::Supported;
            return access;
        }
        const QString scheme = QUrl(uri).scheme().toLower();
        if (scheme == QLatin1String("ftp") || scheme == QLatin1String("ftps"))
            return access; // Unknown: synthesized bits, writes may work.
        access.state = RemoteWriteAccess::State::Denied;
    }
    return access;
}

QString writeAccessReason(const RemoteWriteAccess &access)
{
    if (access.state != RemoteWriteAccess::State::Denied)
        return QString();
    return access.readOnlyMount
        ? QStringLiteral("This network folder is on a read-only mount")
        : QStringLiteral("This network folder is read-only for the signed-in account");
}

EntryFacts factsFor(const QString &uri, const QString &name, GFile *file,
                    GFileInfo *info, const CancelToken &cancel)
{
    EntryFacts facts;
    facts.name = name;
    facts.path = uri;
    const bool isSymlink = g_file_info_get_is_symlink(info);
    bool isDir = g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY;
    const char *contentTypeText = g_file_info_get_content_type(info);
    const QString contentType = contentTypeText != nullptr
        ? QString::fromUtf8(contentTypeText) : QString();
    QMimeType mime = mimeDatabase().mimeTypeForName(contentType);
    if (!mime.isValid())
        mime = mimeDatabase().mimeTypeForFile(name, QMimeDatabase::MatchExtension);
    facts.mime = mime.name();
    facts.kind = kindOfName(isDir, name, mime);
    facts.typeLabel = typeLabelOfName(isDir, name, mime);
    facts.size = isDir ? 0 : quint64(g_file_info_get_size(info));
    facts.modified = qint64(g_file_info_get_attribute_uint64(
        info, G_FILE_ATTRIBUTE_TIME_MODIFIED)) * 1000;
    facts.created = qint64(g_file_info_get_attribute_uint64(
        info, G_FILE_ATTRIBUTE_TIME_CREATED)) * 1000;
    facts.isDir = isDir;
    facts.isSymlink = isSymlink;
    facts.hidden = name.startsWith(QLatin1Char('.'));
    facts.readable = g_file_info_get_attribute_boolean(
        info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ);
    facts.writable = g_file_info_get_attribute_boolean(
        info, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE);
    facts.executable = g_file_info_get_attribute_boolean(
        info, G_FILE_ATTRIBUTE_ACCESS_CAN_EXECUTE);

    quint32 mode = 0;
    if (g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_MODE)) {
        mode = g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_MODE);
        // A backend that reports POSIX modes accepts a mode write; one that
        // does not has no executable bit to toggle. The write's own reply is
        // still the final word if the server refuses the change.
        facts.executableEditable = !isSymlink && g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR;
        facts.mode = mode & 07777;
        facts.octal = QString::number(facts.mode, 8).rightJustified(4, QLatin1Char('0'));
        facts.permissions = permissionsFromMode(mode, isDir, isSymlink);
    }
    if (hasUid(info)) {
        facts.uid = g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_UID);
        facts.owner = userName(facts.uid);
    }
    if (g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_GID)) {
        facts.gid = g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_GID);
        facts.group = groupName(facts.gid);
    }
    const char *target = g_file_info_get_attribute_byte_string(
        info, G_FILE_ATTRIBUTE_STANDARD_SYMLINK_TARGET);
    if (target != nullptr)
        facts.target = QString::fromUtf8(target);

    if (isSymlink) {
        // A remote link can point at a folder. Follow just this entry's type
        // so opening it navigates instead of handing the link to an app.
        GFileInfo *targetInfo = g_file_query_info(file, G_FILE_ATTRIBUTE_STANDARD_TYPE,
            G_FILE_QUERY_INFO_NONE, cancel.gio(), nullptr);
        if (targetInfo != nullptr) {
            isDir = g_file_info_get_file_type(targetInfo) == G_FILE_TYPE_DIRECTORY;
            facts.isDir = isDir;
            facts.kind = kindOfName(isDir, name, mime);
            facts.typeLabel = typeLabelOfName(isDir, name, mime);
            if (isDir)
                facts.size = 0;
            g_object_unref(targetInfo);
        } else {
            facts.broken = true;
        }
    }
    return facts;
}

struct GObjectDeleter {
    void operator()(gpointer object) const { g_object_unref(object); }
};

using GFilePtr = std::unique_ptr<GFile, GObjectDeleter>;
using GInfoPtr = std::unique_ptr<GFileInfo, GObjectDeleter>;
using GEnumeratorPtr = std::unique_ptr<GFileEnumerator, GObjectDeleter>;

QString uriForFile(GFile *file)
{
    const std::unique_ptr<char, decltype(&g_free)> uri(g_file_get_uri(file), g_free);
    return QString::fromUtf8(uri.get());
}

GFile *fileForLocation(const QString &location)
{
    if (RemoteService::isRemoteUri(location))
        return g_file_new_for_uri(location.toUtf8().constData());
    QByteArray path;
    if (!decodeRequestPath(location, &path) || DeviceService::isAdminPath(location))
        return nullptr;
    return g_file_new_for_path(path.constData());
}

QString leafName(const QString &location)
{
    if (RemoteService::isRemoteUri(location) || location.startsWith(QLatin1String("file://"))) {
        const QUrl url(location);
        QString path = url.path(QUrl::FullyEncoded);
        while (path.endsWith(QLatin1Char('/')))
            path.chop(1);
        if (path.isEmpty() || path == QLatin1String("/"))
            return QString();
        const int slash = path.lastIndexOf(QLatin1Char('/'));
        return QUrl::fromPercentEncoding(path.mid(slash + 1).toUtf8());
    }
    return QFileInfo(location).fileName();
}

QString appendName(const QString &folder, const QString &name)
{
    if (RemoteService::isRemoteUri(folder) || folder.startsWith(QLatin1String("file://"))) {
        QUrl url(folder);
        QString path = url.path(QUrl::FullyEncoded);
        if (!path.endsWith(QLatin1Char('/')))
            path += QLatin1Char('/');
        url.setPath(path + QString::fromLatin1(QUrl::toPercentEncoding(name)), QUrl::StrictMode);
        return url.toString(QUrl::FullyEncoded);
    }
    return QDir(folder).filePath(name);
}

QString replaceLeaf(const QString &location, const QString &name)
{
    if (RemoteService::isRemoteUri(location) || location.startsWith(QLatin1String("file://"))) {
        QUrl url(location);
        QString path = url.path(QUrl::FullyEncoded);
        while (path.endsWith(QLatin1Char('/')))
            path.chop(1);
        const int slash = path.lastIndexOf(QLatin1Char('/'));
        if (slash < 0)
            return QString();
        url.setPath(path.left(slash + 1) + QString::fromLatin1(QUrl::toPercentEncoding(name)),
                    QUrl::StrictMode);
        return url.toString(QUrl::FullyEncoded);
    }
    const QFileInfo info(location);
    if (info.absolutePath().isEmpty())
        return QString();
    return QDir(info.absolutePath()).filePath(name);
}

bool locationExists(GFile *file, const CancelToken &cancel, bool *isDir = nullptr, qint64 *size = nullptr)
{
    if (file == nullptr)
        return false;
    GError *error = nullptr;
    GFileInfo *info = g_file_query_info(file, "standard::type,standard::size",
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), &error);
    if (info == nullptr) {
        if (error != nullptr)
            g_error_free(error);
        return false;
    }
    if (isDir != nullptr)
        *isDir = g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY;
    if (size != nullptr)
        *size = qint64(g_file_info_get_size(info));
    g_object_unref(info);
    return true;
}

bool ioFailure(QString &error, GError *cause, const QString &fallback)
{
    error = gioErrorText(cause, fallback);
    return false;
}

constexpr auto entryAttributes = "standard::name,standard::type,standard::size";
constexpr auto moveFlags = GFileCopyFlags(G_FILE_COPY_NOFOLLOW_SYMLINKS
                                          | G_FILE_COPY_NO_FALLBACK_FOR_MOVE);

bool removeRecursive(GFile *file, int depth, const CancelToken &cancel, QString &error,
                     GFileType type = G_FILE_TYPE_UNKNOWN)
{
    if (cancel.cancelled())
        return ioFailure(error, nullptr, QStringLiteral("The operation was cancelled"));
    if (depth > 64)
        return ioFailure(error, nullptr, QStringLiteral("The folder tree is too deep"));

    auto *io = cancel.gio();
    GError *cause = nullptr;
    if (type == G_FILE_TYPE_UNKNOWN) {
        GInfoPtr info(g_file_query_info(file, G_FILE_ATTRIBUTE_STANDARD_TYPE,
            G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, io, &cause));
        if (!info)
            return ioFailure(error, cause, QStringLiteral("Could not inspect the entry"));
        type = g_file_info_get_file_type(info.get());
    }
    if (type == G_FILE_TYPE_DIRECTORY) {
        GEnumeratorPtr children(g_file_enumerate_children(file, "standard::name,standard::type",
            G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, io, &cause));
        if (!children)
            return ioFailure(error, cause, QStringLiteral("Could not read the folder"));
        bool ok = true;
        while (GInfoPtr info{g_file_enumerator_next_file(children.get(), io, &cause)}) {
            GFilePtr child(g_file_enumerator_get_child(children.get(), info.get()));
            if (!removeRecursive(child.get(), depth + 1, cancel, error,
                                 g_file_info_get_file_type(info.get()))) {
                ok = false;
                break;
            }
        }
        g_file_enumerator_close(children.get(), io, nullptr);
        if (cause != nullptr)
            return ioFailure(error, cause, QStringLiteral("Could not read the folder"));
        if (!ok)
            return false;
    }
    return g_file_delete(file, io, &cause)
        || ioFailure(error, cause, QStringLiteral("Could not delete the entry"));
}

using FileProgress = std::function<void(const QString &path, qint64 bytes)>;

struct CopyCallback {
    const FileProgress *progress = nullptr;
    QString path;
};

void reportCopyBytes(goffset current, goffset, gpointer data)
{
    const auto *callback = static_cast<const CopyCallback *>(data);
    if (callback->progress != nullptr && *callback->progress)
        (*callback->progress)(callback->path, qint64(current));
}

struct CopyTotals {
    qint64 files = 0;
    qint64 folders = 0;
    qint64 bytes = 0;

    void add(bool folder, qint64 size)
    {
        if (folder)
            ++folders;
        else {
            ++files;
            bytes += size;
        }
    }

    void add(const CopyTotals &other)
    {
        files += other.files;
        folders += other.folders;
        bytes += other.bytes;
    }
};

bool copyRecursive(GFile *source, GFile *target, GFileInfo *info, int depth,
                   const CancelToken &cancel, QString &error, CopyTotals &totals,
                   const FileProgress &progress = {})
{
    if (cancel.cancelled())
        return ioFailure(error, nullptr, QStringLiteral("The operation was cancelled"));
    if (depth > 64)
        return ioFailure(error, nullptr, QStringLiteral("The folder tree is too deep"));

    auto *io = cancel.gio();
    GError *cause = nullptr;
    if (g_file_info_get_file_type(info) != G_FILE_TYPE_DIRECTORY) {
        CopyCallback callback{&progress, uriForFile(source)};
        if (!g_file_copy(source, target, G_FILE_COPY_NOFOLLOW_SYMLINKS, io,
                         progress ? reportCopyBytes : nullptr, &callback, &cause)) {
            return ioFailure(error, cause, QStringLiteral("Could not copy the entry"));
        }
        totals.add(false, g_file_info_get_size(info));
        return true;
    }

    if (!g_file_make_directory(target, io, &cause))
        return ioFailure(error, cause, QStringLiteral("Could not create the destination folder"));
    GEnumeratorPtr children(g_file_enumerate_children(source, entryAttributes,
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, io, &cause));
    if (!children)
        return ioFailure(error, cause, QStringLiteral("Could not read the source folder"));

    bool ok = true;
    while (GInfoPtr childInfo{g_file_enumerator_next_file(children.get(), io, &cause)}) {
        GFilePtr child(g_file_enumerator_get_child(children.get(), childInfo.get()));
        GFilePtr destination(g_file_get_child(target, g_file_info_get_name(childInfo.get())));
        if (!copyRecursive(child.get(), destination.get(), childInfo.get(), depth + 1,
                           cancel, error, totals, progress)) {
            ok = false;
            break;
        }
    }
    g_file_enumerator_close(children.get(), io, nullptr);
    if (cause != nullptr)
        return ioFailure(error, cause, QStringLiteral("Could not read the source folder"));
    if (ok)
        totals.add(true, 0);
    return ok;
}

// Keep the existing entry until the incoming copy is complete. Both moves are
// within the destination filesystem and must be renames to allow recovery.
bool replaceByCopy(GFile *source, GFile *target, GFile *folder, GFileInfo *sourceInfo,
                   const CancelToken &cancel, QString &error, CopyTotals &totals,
                   const FileProgress &progress = {})
{
    const QByteArray name = (QStringLiteral(".vb-copy-")
        + QUuid::createUuid().toString(QUuid::WithoutBraces)).toUtf8();
    GFilePtr staging(g_file_get_child(folder, name.constData()));
    GFilePtr incoming(g_file_get_child(staging.get(), "incoming"));
    GFilePtr previous(g_file_get_child(staging.get(), "previous"));
    auto *io = cancel.gio();
    GError *cause = nullptr;
    if (!g_file_make_directory(staging.get(), io, &cause))
        return ioFailure(error, cause, QStringLiteral("Could not prepare the replacement"));

    const auto recoveryPath = [&] {
        return QUrl(uriForFile(staging.get())).toString(QUrl::RemovePassword);
    };
    const auto cleanup = [&] {
        QString cleanupError;
        if (!removeRecursive(staging.get(), 0, cancel, cleanupError, G_FILE_TYPE_DIRECTORY)) {
            if (!error.isEmpty())
                error += QLatin1Char(' ');
            error += QStringLiteral("Temporary files remain in %1").arg(recoveryPath());
        }
    };
    if (!copyRecursive(source, incoming.get(), sourceInfo, 0, cancel, error, totals, progress)) {
        cleanup();
        return false;
    }
    if (!g_file_move(target, previous.get(), moveFlags, io, nullptr, nullptr, &cause)) {
        // A lost connection can leave the result of a rename uncertain.
        // Leave the staging directory intact so either version can be recovered.
        error = gioErrorText(cause, QStringLiteral("Could not move the existing entry"));
        error += QStringLiteral(" Replacement files remain in %1").arg(recoveryPath());
        return false;
    }
    if (!g_file_move(incoming.get(), target, moveFlags, io, nullptr, nullptr, &cause)) {
        error = gioErrorText(cause, QStringLiteral("Could not publish the replacement"));
        // Once the original name has been moved, attempt to restore it even
        // if the transfer was cancelled. A concurrent new target is preserved.
        if (!g_file_move(previous.get(), target, moveFlags, nullptr, nullptr, nullptr, nullptr))
            error += QStringLiteral(" The original may be in %1").arg(recoveryPath());
        else
            cleanup();
        return false;
    }

    cleanup();
    return true;
}

QString uniqueLocation(const QString &folder, const QString &name, const CancelToken &cancel)
{
    const QFileInfo leaf(name);
    const QString base = leaf.completeBaseName();
    const QString suffix = leaf.suffix().isEmpty() ? QString()
        : QLatin1Char('.') + leaf.suffix();
    for (int i = 2; i < 10000 && !cancel.cancelled(); ++i) {
        const QString candidate = appendName(folder, base + QStringLiteral(" (%1)").arg(i) + suffix);
        GFilePtr next(fileForLocation(candidate));
        if (!locationExists(next.get(), cancel))
            return candidate;
    }
    return QString();
}

QByteArray entryJson(const EntryFacts &facts)
{
    QByteArray result = "{\"entry\":";
    appendEntry(result, facts);
    result += '}';
    return result;
}

GFileInfo *queryInfo(GFile *file, const CancelToken &cancel, QString *error)
{
    GError *gioError = nullptr;
    GFileInfo *info = g_file_query_info(file, kRemoteAttributes, G_FILE_QUERY_INFO_NONE,
                                     cancel.gio(), &gioError);
    if (info == nullptr && error != nullptr)
        *error = gioErrorText(gioError, QStringLiteral("Could not read this network location"));
    else if (gioError != nullptr)
        g_error_free(gioError);
    return info;
}

Reply mountFailure(MountStatus status, const QString &error)
{
    if (status == MountStatus::Cancelled)
        return Reply::fail(QStringLiteral("cancelled"), error);
    if (status == MountStatus::NeedsAuth)
        return Reply::fail(QStringLiteral("auth-required"), error);
    return Reply::fail(QStringLiteral("network-error"), error);
}

Reply createFailure(GError *cause, const CancelToken &cancel, const QString &fallback)
{
    const bool exists = g_error_matches(cause, G_IO_ERROR, G_IO_ERROR_EXISTS)
        || g_error_matches(cause, G_IO_ERROR, G_IO_ERROR_IS_DIRECTORY);
    const QString code = cancel.cancelled() ? QStringLiteral("cancelled")
        : exists ? QStringLiteral("exists") : QStringLiteral("failed");
    return Reply::fail(code, gioErrorText(cause, fallback));
}

#else

Reply noGio()
{
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("This build has no GVfs support"));
}

#endif

} // namespace

namespace RemoteService {

bool isRemoteUri(const QString &value)
{
    const QString text = value.trimmed();
    if (text.startsWith(QLatin1Char('/')) || !text.contains(QLatin1String("://"))
        || text.contains(QChar::Null) || !text.isValidUtf16())
        return false;
    static const QRegularExpression scheme(
        QStringLiteral("^[A-Za-z][A-Za-z0-9+.-]*://"));
    if (!scheme.match(text).hasMatch())
        return false;
    return !text.startsWith(QLatin1String("file://"), Qt::CaseInsensitive)
        && !text.startsWith(QLatin1String("admin://"), Qt::CaseInsensitive)
        && !text.startsWith(QLatin1String("trash:"), Qt::CaseInsensitive);
}

QString parentUri(const QString &uri)
{
    const QUrl url(uri);
    if (!url.isValid() || url.scheme().isEmpty())
        return QString();
    QString path = url.path(QUrl::FullyEncoded);
    if (path.isEmpty() || path == QLatin1String("/"))
        return QString();
    while (path.endsWith(QLatin1Char('/')))
        path.chop(1);
    const int slash = path.lastIndexOf(QLatin1Char('/'));
    QUrl parent = url;
    parent.setPath(slash <= 0 ? QString() : path.left(slash), QUrl::StrictMode);
    return parent.toString(QUrl::FullyEncoded);
}

QString displayName(const QString &uri)
{
    const QUrl url(uri);
    if (!url.isValid())
        return QString();
    QString path = url.path(QUrl::FullyEncoded);
    while (path.endsWith(QLatin1Char('/')))
        path.chop(1);
    if (path.isEmpty() || path == QLatin1String("/")) {
        const QString host = url.host();
        return host.isEmpty() ? url.scheme() : host;
    }
    const int slash = path.lastIndexOf(QLatin1Char('/'));
    return QUrl::fromPercentEncoding(path.mid(slash + 1).toUtf8());
}

#ifdef HAVE_GIO

Reply list(const QString &uri, bool showHidden, const QString &username,
           const QString &password, const CancelToken &cancel, const ChunkSink &stream)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    GFileInfo *probed = nullptr;
    const MountStatus mount = ensureMounted(uri, username, password, cancel, &error, &probed);
    GInfoPtr rootInfo(probed);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    // The mount probe's root info is reused when present so the
    // enumeration does not pay a second round trip, and a
    // cancelled read reports `cancelled` rather than `unreadable`
    // at every stage. Entries stream out in batches once the
    // first batch fills, bounded by the entry and byte budgets.
    const auto interrupted = [] {
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The folder read was cancelled"));
    };
    if (cancel.cancelled())
        return interrupted();

    GFilePtr file(fileForLocation(uri));
    if (!rootInfo)
        rootInfo.reset(queryInfo(file.get(), cancel, &error));
    if (!rootInfo)
        return cancel.cancelled() ? interrupted() : Reply::fail(QStringLiteral("unreadable"), error);
    if (g_file_info_get_file_type(rootInfo.get()) != G_FILE_TYPE_DIRECTORY)
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("This network path is not a folder"));

    auto *io = cancel.gio();
    GError *gioError = nullptr;
    GEnumeratorPtr enumerator(g_file_enumerate_children(file.get(), kRemoteAttributes,
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, io, &gioError));
    if (!enumerator) {
        error = gioErrorText(gioError, QStringLiteral("Could not read this folder"));
        return cancel.cancelled() ? interrupted() : Reply::fail(QStringLiteral("unreadable"), error);
    }

    constexpr int byteBudget = 512 * 1024;
    constexpr int entryLimit = 20000;
    constexpr auto batchPrefix = "\"entries\":[";
    QByteArray entries = batchPrefix;
    entries.reserve(64 * 1024);
    int inBatch = 0;
    int batchSize = 128;
    int folders = 0;
    int files = 0;
    qint64 bytes = 0;
    bool truncated = false;
    const auto emitBatch = [&] {
        entries += ']';
        stream(std::exchange(entries, QByteArray(batchPrefix)));
        inBatch = 0;
        batchSize = 1024;
    };
    while (!cancel.cancelled()) {
        GInfoPtr info(g_file_enumerator_next_file(enumerator.get(), io, &gioError));
        if (!info)
            break;
        const QString name = QString::fromUtf8(g_file_info_get_name(info.get()));
        if (name.isEmpty() || (!showHidden && name.startsWith(QLatin1Char('.'))))
            continue;
        if (folders + files == entryLimit || (!stream && entries.size() >= byteBudget)) {
            truncated = true;
            break;
        }
        GFilePtr child(g_file_enumerator_get_child(enumerator.get(), info.get()));
        const EntryFacts facts = factsFor(uriForFile(child.get()), name, child.get(), info.get(), cancel);
        if (inBatch++ != 0)
            entries += ',';
        appendEntry(entries, facts);
        if (facts.isDir)
            ++folders;
        else {
            ++files;
            bytes += qint64(facts.size);
        }
        if (stream && (inBatch >= batchSize || entries.size() >= byteBudget))
            emitBatch();
    }
    const bool readFailed = gioError != nullptr;
    if (readFailed)
        error = gioErrorText(gioError, QStringLiteral("Could not read this folder"));
    if (!readFailed && stream && inBatch > 0 && !cancel.cancelled())
        emitBatch();
    g_file_enumerator_close(enumerator.get(), io, nullptr);
    if (cancel.cancelled())
        return interrupted();
    if (readFailed)
        return Reply::fail(QStringLiteral("unreadable"), error);

    QString owner;
    if (g_file_info_has_attribute(rootInfo.get(), G_FILE_ATTRIBUTE_UNIX_UID))
        owner = userName(g_file_info_get_attribute_uint32(
            rootInfo.get(), G_FILE_ATTRIBUTE_UNIX_UID));
    const QString group = g_file_info_has_attribute(rootInfo.get(), G_FILE_ATTRIBUTE_UNIX_GID)
        ? groupName(g_file_info_get_attribute_uint32(rootInfo.get(), G_FILE_ATTRIBUTE_UNIX_GID))
        : QString();

    qint64 freeBytes = -1;
    qint64 totalBytes = -1;
    GInfoPtr space(g_file_query_filesystem_info(file.get(),
        G_FILE_ATTRIBUTE_FILESYSTEM_SIZE "," G_FILE_ATTRIBUTE_FILESYSTEM_FREE ","
        G_FILE_ATTRIBUTE_FILESYSTEM_READONLY,
        io, nullptr));
    // The directory's own write capability, not a blanket yes: a read-only
    // share or mount must disable creation here exactly as a local
    // read-only folder does. The FTP exception lives in writeAccessFor.
    const RemoteWriteAccess writeAccess = writeAccessFor(uri, rootInfo.get(), space.get());
    const bool writable = writeAccess.writable();
    if (space && g_file_info_has_attribute(space.get(), G_FILE_ATTRIBUTE_FILESYSTEM_SIZE))
        totalBytes = qint64(g_file_info_get_attribute_uint64(
            space.get(), G_FILE_ATTRIBUTE_FILESYSTEM_SIZE));
    if (space && g_file_info_has_attribute(space.get(), G_FILE_ATTRIBUTE_FILESYSTEM_FREE))
        freeBytes = qint64(g_file_info_get_attribute_uint64(
            space.get(), G_FILE_ATTRIBUTE_FILESYSTEM_FREE));
    if (cancel.cancelled())
        return interrupted();

    QByteArray result = "{";
    if (!stream) {
        result += entries;
        result += "],";
    }
    result += "\"path\":";
    appendJsonString(result, uri);
    result += ",\"name\":";
    appendJsonString(result, uriName(uri, QStringLiteral("/")));
    result += ",\"parent\":";
    appendJsonString(result, parentUri(uri));
    result += ",\"owner\":";
    appendJsonString(result, owner);
    result += ",\"group\":";
    appendJsonString(result, group);
    result += ",\"streamed\":";
    result += stream ? "true" : "false";
    result += ",\"truncated\":";
    result += truncated ? "true" : "false";
    result += ",\"showHidden\":";
    result += showHidden ? "true" : "false";
    result += ",\"writable\":";
    result += writable ? "true" : "false";
    result += ",\"writableReason\":";
    appendJsonString(result, writeAccessReason(writeAccess));
    result += ",\"writableState\":";
    appendJsonString(result, writeAccess.stateName());
    result += ",\"freeBytes\":";
    result += QByteArray::number(freeBytes);
    result += ",\"totalBytes\":";
    result += QByteArray::number(totalBytes);
    result += ",\"remote\":true,\"stats\":{\"folders\":";
    result += QByteArray::number(folders);
    result += ",\"files\":";
    result += QByteArray::number(files);
    result += ",\"bytes\":";
    result += QByteArray::number(qlonglong(bytes));
    result += "}}";
    return Reply::okJson(std::move(result));
}

// The remote walk mirrors the local one: names are matched relative to the
// search root, dotfiles follow the caller's hidden policy, and the same 800
// result / 250k visit budgets bound a server that is much slower than a disk.
struct RemoteSearchWalk {
    QString query;
    bool showHidden = true;
    int limit = 800;
    int visited = 0;
    int count = 0;
    bool truncated = false;
    bool published = false;
    int pendingCount = 0;
    QByteArray pending;
    QElapsedTimer clock;
    const ChunkSink *sink = nullptr;
    const CancelToken *cancel = nullptr;

    void flush()
    {
        if (sink == nullptr || *sink == nullptr || pending.isEmpty())
            return;
        QByteArray body = "\"entries\":[";
        body += pending;
        body += ']';
        (*sink)(std::move(body));
        pending.clear();
        pendingCount = 0;
        published = true;
        clock.restart();
    }

    void add(const EntryFacts &facts)
    {
        if (!pending.isEmpty())
            pending += ',';
        appendEntry(pending, facts);
        ++count;
        ++pendingCount;
        if (sink != nullptr && *sink != nullptr
            && (!published || pendingCount >= 160 || clock.elapsed() >= 60))
            flush();
    }
};

void searchRemoteDirectory(GFile *directory, const QString &relative, int depth,
                           RemoteSearchWalk &walk)
{
    if (walk.cancel->cancelled() || walk.truncated || walk.count >= walk.limit)
        return;
    GError *gioError = nullptr;
    GEnumeratorPtr enumerator(g_file_enumerate_children(directory, kRemoteAttributes,
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, walk.cancel->gio(), &gioError));
    if (!enumerator) {
        // An unreadable subtree is skipped, exactly like a directory the local
        // walk cannot open; the roots that can be read still produce matches.
        g_clear_error(&gioError);
        return;
    }
    while (!walk.cancel->cancelled() && !walk.truncated) {
        GInfoPtr info(g_file_enumerator_next_file(enumerator.get(), walk.cancel->gio(),
                                                   &gioError));
        if (!info)
            break;
        if (walk.visited >= 250000) {
            walk.truncated = true;
            break;
        }
        const QString name = QString::fromUtf8(g_file_info_get_name(info.get()));
        if (name.isEmpty() || (!walk.showHidden && name.startsWith(QLatin1Char('.'))))
            continue;
        if (walk.count >= walk.limit) {
            walk.truncated = true;
            break;
        }
        ++walk.visited;
        const QString entryRelative = relative.isEmpty()
            ? name : relative + QLatin1Char('/') + name;
        GFilePtr child(g_file_enumerator_get_child(enumerator.get(), info.get()));
        if (entryRelative.contains(walk.query, Qt::CaseInsensitive)) {
            const EntryFacts facts = factsFor(uriForFile(child.get()), name, child.get(),
                                              info.get(), *walk.cancel);
            walk.add(facts);
            if (walk.count >= walk.limit) {
                walk.truncated = true;
                break;
            }
        }
        const bool isDirectory =
            g_file_info_get_file_type(info.get()) == G_FILE_TYPE_DIRECTORY;
        if (!isDirectory || name == QLatin1String(".git")
            || name == QLatin1String("node_modules"))
            continue;
        if (depth >= 48) {
            walk.truncated = true;
            continue;
        }
        GFilePtr next(g_file_enumerator_get_child(enumerator.get(), info.get()));
        searchRemoteDirectory(next.get(), entryRelative, depth + 1, walk);
    }
    if (gioError != nullptr) {
        // A failed next_file usually means the connection dropped. Keep the
        // matches already published and stop the branch rather than turning a
        // partial result into a total failure.
        g_clear_error(&gioError);
        walk.truncated = true;
    }
    g_file_enumerator_close(enumerator.get(), walk.cancel->gio(), nullptr);
}

Reply search(const QString &uri, const QString &query, bool showHidden, int limit,
             const CancelToken &cancel, const ChunkSink &stream)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    const QString needle = query.trimmed();
    if (needle.isEmpty()) {
        QByteArray empty = "{\"root\":";
        appendJsonString(empty, uri);
        empty += ",\"query\":\"\",\"entries\":[],\"truncated\":false,"
                 "\"visited\":0,\"count\":0}";
        return Reply::okJson(std::move(empty));
    }
    const int boundedLimit = qBound(1, limit, 2000);
    QString error;
    const MountStatus mount = ensureMounted(uri, QString(), QString(), cancel, &error);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The search was cancelled"));
    GFilePtr root(fileForLocation(uri));
    if (!root)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    RemoteSearchWalk walk;
    walk.query = needle;
    walk.showHidden = showHidden;
    walk.limit = boundedLimit;
    walk.sink = &stream;
    walk.cancel = &cancel;
    walk.clock.start();
    searchRemoteDirectory(root.get(), QString(), 0, walk);
    if (walk.sink != nullptr && *walk.sink != nullptr && !cancel.cancelled())
        walk.flush();
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The search was cancelled"));

    QByteArray result = "{\"root\":";
    appendJsonString(result, uri);
    result += ",\"query\":";
    appendJsonString(result, needle);
    result += ",\"entries\":[";
    if (walk.sink == nullptr || *walk.sink == nullptr)
        result += walk.pending;
    result += "],\"truncated\":";
    result += walk.truncated ? "true" : "false";
    result += ",\"visited\":";
    result += QByteArray::number(walk.visited);
    result += ",\"count\":";
    result += QByteArray::number(walk.count);
    if (walk.sink != nullptr && *walk.sink != nullptr)
        result += ",\"streamed\":true";
    result += '}';
    return Reply::okJson(std::move(result));
}

Reply stat(const QString &uri, bool countChildren, const QString &username,
           const QString &password, const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    GFileInfo *probed = nullptr;
    const MountStatus mount = ensureMounted(uri, username, password, cancel, &error, &probed);
    GInfoPtr info(probed);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    const auto interrupted = [] {
        return Reply::fail(QStringLiteral("cancelled"), QStringLiteral("The read was cancelled"));
    };
    if (cancel.cancelled())
        return interrupted();

    GFilePtr file(fileForLocation(uri));
    if (!info)
        info.reset(queryInfo(file.get(), cancel, &error));
    if (!info)
        return cancel.cancelled() ? interrupted() : Reply::fail(QStringLiteral("not-found"), error);
    const EntryFacts facts = factsFor(uri, uriName(uri, QStringLiteral("/")), file.get(), info.get(), cancel);

    QByteArray result;
    result.reserve(640);
    result += '{';
    appendEntryBody(result, facts);
    result += ",\"parent\":";
    appendJsonString(result, parentUri(uri));
    result += ",\"canonical\":";
    appendJsonString(result, uri);
    result += ",\"inode\":0,\"links\":0,\"accessed\":0,\"remote\":true";
    if (facts.isDir && countChildren) {
        GError *gioError = nullptr;
        GFileEnumerator *children = g_file_enumerate_children(file.get(),
            "standard::name,standard::type", G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
            cancel.gio(), &gioError);
        qint64 count = 0;
        if (children != nullptr) {
            GFileInfo *child = nullptr;
            while ((child = g_file_enumerator_next_file(children, cancel.gio(), &gioError)) != nullptr) {
                ++count;
                g_object_unref(child);
                if (cancel.cancelled() || count >= 20000)
                    break;
            }
            g_file_enumerator_close(children, cancel.gio(), nullptr);
            g_object_unref(children);
        }
        if (gioError != nullptr)
            g_error_free(gioError);
        result += ",\"childCount\":";
        result += QByteArray::number(qlonglong(count));
    }
    result += '}';
    if (cancel.cancelled())
        return interrupted();
    return Reply::okJson(std::move(result));
}

Reply capabilities(const QString &uri, const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    GFileInfo *probed = nullptr;
    const MountStatus mount = ensureMounted(uri, QString(), QString(), cancel, &error, &probed);
    GInfoPtr info(probed);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    const auto interrupted = [] {
        return Reply::fail(QStringLiteral("cancelled"), QStringLiteral("The read was cancelled"));
    };
    if (cancel.cancelled())
        return interrupted();

    GFilePtr file(fileForLocation(uri));
    if (!info)
        info.reset(queryInfo(file.get(), cancel, &error));
    if (!info)
        return cancel.cancelled() ? interrupted() : Reply::fail(QStringLiteral("not-found"), error);

    bool isDir = g_file_info_get_file_type(info.get()) == G_FILE_TYPE_DIRECTORY;
    if (g_file_info_get_is_symlink(info.get())) {
        if (GFileInfo *target = g_file_query_info(file.get(), G_FILE_ATTRIBUTE_STANDARD_TYPE,
                                                  G_FILE_QUERY_INFO_NONE, cancel.gio(), nullptr)) {
            isDir = g_file_info_get_file_type(target) == G_FILE_TYPE_DIRECTORY;
            g_object_unref(target);
        }
    }

    GInfoPtr space(g_file_query_filesystem_info(file.get(),
        G_FILE_ATTRIBUTE_FILESYSTEM_READONLY, cancel.gio(), nullptr));
    const RemoteWriteAccess own = writeAccessFor(uri, info.get(), space.get());

    // Rename and removal are operations on the parent, so they ask the
    // parent's write access. A missing parent answer (the authority root)
    // falls back to this location's own facts.
    RemoteWriteAccess parentAccess = own;
    const QString parent = parentUri(uri);
    if (!parent.isEmpty() && parent != uri) {
        GFile *parentFile = g_file_new_for_uri(parent.toUtf8().constData());
        GInfoPtr parentInfo(g_file_query_info(parentFile, kRemoteAttributes,
                                              G_FILE_QUERY_INFO_NONE, cancel.gio(), nullptr));
        if (parentInfo)
            parentAccess = writeAccessFor(parent, parentInfo.get(), space.get());
        g_object_unref(parentFile);
    }

    const bool readable = !g_file_info_has_attribute(info.get(), G_FILE_ATTRIBUTE_ACCESS_CAN_READ)
        || g_file_info_get_attribute_boolean(info.get(), G_FILE_ATTRIBUTE_ACCESS_CAN_READ);
    const bool entryWritable = g_file_info_has_attribute(info.get(), G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)
        ? g_file_info_get_attribute_boolean(info.get(), G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)
        : own.writable();

    QJsonObject result{
        {QStringLiteral("path"), uri},
        {QStringLiteral("isDir"), isDir},
        {QStringLiteral("readable"), readable},
        {QStringLiteral("traversable"), readable},
        {QStringLiteral("create"), own.writable()},
        {QStringLiteral("createState"), own.stateName()},
        {QStringLiteral("createReason"), writeAccessReason(own)},
        {QStringLiteral("rename"), parentAccess.writable()},
        {QStringLiteral("renameState"), parentAccess.stateName()},
        {QStringLiteral("renameReason"), writeAccessReason(parentAccess)},
        {QStringLiteral("remove"), parentAccess.writable()},
        {QStringLiteral("removeState"), parentAccess.stateName()},
        {QStringLiteral("removeReason"), writeAccessReason(parentAccess)},
        {QStringLiteral("writable"), entryWritable},
    };
    return cancel.cancelled() ? interrupted() : Reply::ok(result);
}

Reply mkdir(const QString &uri, const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    const MountStatus mount = ensureMounted(uri, QString(), QString(), cancel, &error);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The folder creation was cancelled"));

    GFilePtr file(fileForLocation(uri));
    if (file == nullptr)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("This location is not a valid URI"));
    GError *gioError = nullptr;
    if (!g_file_make_directory(file.get(), cancel.gio(), &gioError))
        return createFailure(gioError, cancel, QStringLiteral("Could not create the folder"));
    GFileInfo *info = queryInfo(file.get(), cancel, &error);
    if (info == nullptr)
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not read the new folder"));
    const EntryFacts facts = factsFor(uri, uriName(uri, QStringLiteral("/")), file.get(), info, cancel);
    g_object_unref(info);
    return Reply::okJson(entryJson(facts));
}

Reply newFile(const QString &uri, const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    const MountStatus mount = ensureMounted(uri, QString(), QString(), cancel, &error);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The file creation was cancelled"));

    GFilePtr file(fileForLocation(uri));
    if (file == nullptr)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("This location is not a valid URI"));
    GError *gioError = nullptr;
    GFileOutputStream *stream = g_file_create(file.get(), G_FILE_CREATE_NONE,
                                              cancel.gio(), &gioError);
    if (stream == nullptr)
        return createFailure(gioError, cancel, QStringLiteral("Could not create the file"));
    const bool closed = g_output_stream_close(G_OUTPUT_STREAM(stream), cancel.gio(), &gioError);
    g_object_unref(stream);
    if (!closed)
        return Reply::fail(QStringLiteral("failed"),
                           gioErrorText(gioError, QStringLiteral("Could not finish creating the file")));
    GFileInfo *info = queryInfo(file.get(), cancel, &error);
    if (info == nullptr)
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not read the new file"));
    const EntryFacts facts = factsFor(uri, uriName(uri, QStringLiteral("/")), file.get(), info, cancel);
    g_object_unref(info);
    return Reply::okJson(entryJson(facts));
}

Reply rename(const QString &uri, const QString &name, const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    const MountStatus mount = ensureMounted(uri, QString(), QString(), cancel, &error);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    const QString clean = name.trimmed();
    if (clean.isEmpty() || clean == QLatin1String(".") || clean == QLatin1String("..")
        || clean.contains(QLatin1Char('/')) || clean.contains(QChar::Null))
        return Reply::fail(QStringLiteral("invalid-name"),
                           QStringLiteral("Choose a name without a slash"));
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The rename was cancelled"));

    GFilePtr file(fileForLocation(uri));
    if (file == nullptr)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("This location is not a valid URI"));
    const QString targetUri = replaceLeaf(uri, clean);
    if (targetUri.isEmpty())
        return Reply::fail(QStringLiteral("refused"),
                           QStringLiteral("This location cannot be renamed"));
    if (targetUri == uri) {
        GFileInfo *same = queryInfo(file.get(), cancel, &error);
        if (same == nullptr)
            return Reply::fail(QStringLiteral("not-found"), error);
        const EntryFacts facts = factsFor(uri, uriName(uri, QStringLiteral("/")), file.get(), same, cancel);
        g_object_unref(same);
        return Reply::okJson(entryJson(facts));
    }
    GFilePtr target(fileForLocation(targetUri));
    if (target == nullptr)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Could not build the new name"));
    if (locationExists(target.get(), cancel))
        return Reply::fail(QStringLiteral("exists"),
                           QStringLiteral("A file or folder with that name already exists"));
    GError *gioError = nullptr;
    if (!g_file_move(file.get(), target.get(), G_FILE_COPY_NOFOLLOW_SYMLINKS,
                     cancel.gio(), nullptr, nullptr, &gioError))
        return Reply::fail(QStringLiteral("failed"),
                           gioErrorText(gioError, QStringLiteral("Could not rename the entry")));
    GFileInfo *info = queryInfo(target.get(), cancel, &error);
    if (info == nullptr)
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not read the new name"));
    const EntryFacts facts = factsFor(targetUri,
        uriName(targetUri, clean), target.get(), info, cancel);
    g_object_unref(info);
    return Reply::okJson(entryJson(facts));
}

Reply conflicts(const QJsonArray &sources, const QString &destination,
                const CancelToken &cancel)
{
    if (sources.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    GFilePtr folder(fileForLocation(destination));
    bool isDir = false;
    if (folder == nullptr || !locationExists(folder.get(), cancel, &isDir) || !isDir)
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("The destination is not a folder"));

    QJsonArray conflicts;
    for (const QJsonValue &value : sources) {
        if (cancel.cancelled())
            break;
        const QString source = requestPathText(value);
        const QString name = leafName(source);
        if (name.isEmpty())
            continue;
        GFilePtr sourceFile(fileForLocation(source));
        if (sourceFile == nullptr || !locationExists(sourceFile.get(), cancel))
            continue;
        const QString target = appendName(destination, name);
        GFilePtr targetFile(fileForLocation(target));
        bool targetIsDir = false;
        qint64 size = 0;
        if (!locationExists(targetFile.get(), cancel, &targetIsDir, &size))
            continue;
        conflicts.append(QJsonObject{
            {QStringLiteral("path"), source},
            {QStringLiteral("name"), name},
            {QStringLiteral("target"), target},
            {QStringLiteral("isDir"), targetIsDir},
            {QStringLiteral("size"), double(size)},
        });
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("destination"), destination},
        {QStringLiteral("conflicts"), conflicts},
        {QStringLiteral("cancelled"), cancel.cancelled()},
    });
}

Reply copy(const QJsonArray &sources, const QString &destination, bool cut,
           bool overwrite, const QJsonObject &renames, const CancelToken &cancel,
           const Report &report)
{
    if (sources.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    GFilePtr folder(fileForLocation(destination));
    bool isDir = false;
    if (folder == nullptr || !locationExists(folder.get(), cancel, &isDir) || !isDir)
        return Reply::fail(QStringLiteral("not-directory"),
                           QStringLiteral("The destination is not a folder"));

    // Sources are handled one at a time with per-source failure
    // collection, so one unreadable or conflicting item does not
    // abandon the rest of the transfer. A source that is its own
    // target (or an ancestor of it) is skipped or refused before
    // any overwrite is considered.
    QJsonArray targets;
    QJsonArray failed;
    QJsonArray skipped;
    CopyTotals totals;
    QElapsedTimer clock;
    clock.start();
    qint64 completedSources = 0;
    const FileProgress fileProgress = report ? [&](const QString &path, qint64 bytes) {
        report(path, completedSources, sources.size(), totals.bytes + bytes, 0,
               totals.files, 0, totals.folders, 0);
    } : FileProgress();
    if (report)
        report(sources.first().toString(), 0, sources.size(), 0, 0, 0, 0, 0, 0);

    for (const QJsonValue &value : sources) {
        if (cancel.cancelled())
            break;
        const QString source = requestPathText(value);
        GFilePtr sourceFile(fileForLocation(source));
        GError *cause = nullptr;
        GInfoPtr sourceInfo(sourceFile ? g_file_query_info(sourceFile.get(), entryAttributes,
            G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), &cause) : nullptr);
        if (!sourceInfo) {
            const QString error = gioErrorText(cause, sourceFile
                ? QStringLiteral("No such file or directory") : QStringLiteral("Not an absolute path"));
            if (cancel.cancelled())
                break;
            failed.append(QJsonObject{{QStringLiteral("path"), source},
                                      {QStringLiteral("message"), error}});
            continue;
        }
        QString name = leafName(source);
        const QString renamed = renames.value(source).toString().trimmed();
        if (!renamed.isEmpty()) {
            const QFileInfo leaf(renamed);
            name = leaf.fileName();
        }
        if (name.isEmpty() || name == QLatin1String(".") || name == QLatin1String("..")
            || name.contains(QLatin1Char('/')) || name.contains(QChar::Null)
            || !name.isValidUtf16() || name.contains(QChar::ReplacementCharacter)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), source},
                {QStringLiteral("message"), QStringLiteral("Could not choose a target name")},
            });
            continue;
        }
        QString target = appendName(destination, name);
        GFilePtr targetFile(fileForLocation(target));
        if (targetFile == nullptr) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), source},
                {QStringLiteral("message"), QStringLiteral("Could not build the target path")},
            });
            continue;
        }
        if (g_file_equal(sourceFile.get(), targetFile.get())) {
            skipped.append(source);
            continue;
        }
        if (g_file_has_prefix(targetFile.get(), sourceFile.get())) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), source},
                {QStringLiteral("message"), QStringLiteral("A folder cannot be copied into itself")},
            });
            continue;
        }
        const bool exists = locationExists(targetFile.get(), cancel);
        const bool replace = overwrite && exists;
        if (replace && g_file_has_prefix(sourceFile.get(), targetFile.get())) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), source},
                {QStringLiteral("message"), QStringLiteral("Cannot replace a folder containing the source")},
            });
            continue;
        }
        if (exists && !overwrite) {
            target = uniqueLocation(destination, name, cancel);
            if (target.isEmpty()) {
                if (cancel.cancelled())
                    break;
                failed.append(QJsonObject{
                    {QStringLiteral("path"), source},
                    {QStringLiteral("message"), QStringLiteral("Could not choose a target name")},
                });
                continue;
            }
            targetFile.reset(fileForLocation(target));
        }

        // A cut tries a native move first and falls back to
        // copy-then-remove where GIO cannot move it; a copied cut
        // whose source removal fails still reports its target
        // alongside the error.
        QString error;
        CopyTotals transferred;
        bool moved = false;
        if (cut && !replace) {
            moved = g_file_move(sourceFile.get(), targetFile.get(), moveFlags,
                                cancel.gio(), nullptr, nullptr, &cause);
            if (moved) {
                transferred.add(g_file_info_get_file_type(sourceInfo.get()) == G_FILE_TYPE_DIRECTORY,
                                g_file_info_get_size(sourceInfo.get()));
            } else if (!g_error_matches(cause, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED)
                       && !g_error_matches(cause, G_IO_ERROR, G_IO_ERROR_WOULD_RECURSE)) {
                error = gioErrorText(cause, QStringLiteral("Could not move the entry"));
                if (cancel.cancelled())
                    break;
                failed.append(QJsonObject{{QStringLiteral("path"), source},
                                          {QStringLiteral("message"), error}});
                continue;
            }
            g_clear_error(&cause);
        }
        if (!moved) {
            const bool copied = replace
                ? replaceByCopy(sourceFile.get(), targetFile.get(), folder.get(), sourceInfo.get(),
                                cancel, error, transferred, fileProgress)
                : copyRecursive(sourceFile.get(), targetFile.get(), sourceInfo.get(), 0,
                                cancel, error, transferred, fileProgress);
            if (!copied) {
                if (replace || !cancel.cancelled())
                    failed.append(QJsonObject{{QStringLiteral("path"), source},
                                              {QStringLiteral("message"), error}});
                continue;
            }
            if (cut) {
                QString removeError;
                if (!removeRecursive(sourceFile.get(), 0, cancel, removeError,
                                     g_file_info_get_file_type(sourceInfo.get()))) {
                    if (!error.isEmpty())
                        error += QLatin1Char(' ');
                    error += QStringLiteral("Copied, but could not remove the original: %1")
                        .arg(removeError);
                }
            }
        }
        if (!error.isEmpty())
            failed.append(QJsonObject{{QStringLiteral("path"), source},
                                      {QStringLiteral("message"), error}});
        totals.add(transferred);
        targets.append(target);
        ++completedSources;
        if (report)
            report(target, completedSources, sources.size(), totals.bytes, 0,
                   totals.files, 0, totals.folders, 0);
    }

    const qint64 elapsed = clock.elapsed();
    const auto summary = operationSummary(totals.files, totals.folders, totals.bytes, elapsed);
    return Reply::ok(QJsonObject{
        {QStringLiteral("targets"), targets},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("skipped"), skipped},
        {QStringLiteral("moved"), cut},
        {QStringLiteral("cancelled"), cancel.cancelled()},
        {QStringLiteral("bytes"), double(totals.bytes)},
        {QStringLiteral("summary"), summary},
    });
}

Reply trash(const QJsonArray &paths, const CancelToken &cancel,
            const Report &report)
{
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    QJsonArray trashed;
    QJsonArray failed;
    if (report)
        report(paths.first().toString(), 0, paths.size(), 0, 0, 0, 0, 0, 0);
    for (const QJsonValue &value : paths) {
        if (cancel.cancelled())
            break;
        const QString path = requestPathText(value);
        if (path == QLatin1String("/") || path == QDir::homePath()
            || (isRemoteUri(path) && leafName(path).isEmpty())) {
            failed.append(QJsonObject{{QStringLiteral("path"), path},
                                      {QStringLiteral("message"), QStringLiteral("This location is protected")}});
            continue;
        }
        GFilePtr file(fileForLocation(path));
        if (file == nullptr) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), path},
                {QStringLiteral("message"), QStringLiteral("Not an absolute path")},
            });
            continue;
        }
        GError *gioError = nullptr;
        if (!g_file_trash(file.get(), cancel.gio(), &gioError)) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), path},
                {QStringLiteral("message"),
                 gioErrorText(gioError, QStringLiteral("This location cannot be moved to the trash"))},
            });
            continue;
        }
        trashed.append(path);
        if (report)
            report(path, trashed.size(), paths.size(), 0, 0, 0, 0, 0, 0);
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("trashed"), trashed},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("cancelled"), cancel.cancelled()},
        {QStringLiteral("summary"), operationSummary(trashed.size())},
    });
}

Reply remove(const QJsonArray &paths, const CancelToken &cancel,
            const Report &report)
{
    if (paths.isEmpty())
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("Choose at least one entry"));
    QJsonArray deleted;
    QJsonArray failed;
    if (report)
        report(paths.first().toString(), 0, paths.size(), 0, 0, 0, 0, 0, 0);
    for (const QJsonValue &value : paths) {
        if (cancel.cancelled())
            break;
        const QString path = requestPathText(value);
        if (path == QLatin1String("/") || path == QDir::homePath()
            || (isRemoteUri(path) && leafName(path).isEmpty())) {
            failed.append(QJsonObject{{QStringLiteral("path"), path},
                                      {QStringLiteral("message"), QStringLiteral("This location is protected")}});
            continue;
        }
        GFilePtr file(fileForLocation(path));
        if (file == nullptr) {
            failed.append(QJsonObject{
                {QStringLiteral("path"), path},
                {QStringLiteral("message"), QStringLiteral("Not an absolute path")},
            });
            continue;
        }
        QString error;
        if (!removeRecursive(file.get(), 0, cancel, error)) {
            if (cancel.cancelled())
                break;
            failed.append(QJsonObject{{QStringLiteral("path"), path},
                                      {QStringLiteral("message"), error}});
            continue;
        }
        deleted.append(path);
        if (report)
            report(path, deleted.size(), paths.size(), 0, 0, 0, 0, 0, 0);
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("deleted"), deleted},
        {QStringLiteral("failed"), failed},
        {QStringLiteral("cancelled"), cancel.cancelled()},
        {QStringLiteral("summary"), operationSummary(deleted.size())},
    });
}

Reply networkUsage(const QJsonArray &uris, const CancelToken &cancel)
{
    QJsonArray usage;
    QSet<QString> seen;
    for (const QJsonValue &value : uris) {
        if (cancel.cancelled())
            break;
        const QString uri = value.toString();
        if (!isRemoteUri(uri) || seen.contains(uri))
            continue;
        seen.insert(uri);
        GFilePtr file(fileForLocation(uri));
        if (file == nullptr)
            continue;
        GError *gioError = nullptr;
        GFileInfo *raw = g_file_query_filesystem_info(
            file.get(),
            G_FILE_ATTRIBUTE_FILESYSTEM_SIZE "," G_FILE_ATTRIBUTE_FILESYSTEM_FREE,
            nullptr, &gioError);
        if (raw == nullptr) {
            if (gioError != nullptr)
                g_error_free(gioError);
            continue;
        }
        GInfoPtr info(raw);
        const bool hasTotal =
            g_file_info_has_attribute(info.get(), G_FILE_ATTRIBUTE_FILESYSTEM_SIZE);
        const bool hasFree =
            g_file_info_has_attribute(info.get(), G_FILE_ATTRIBUTE_FILESYSTEM_FREE);
        const qint64 total = hasTotal
            ? qint64(g_file_info_get_attribute_uint64(info.get(),
                                                      G_FILE_ATTRIBUTE_FILESYSTEM_SIZE))
            : -1;
        const qint64 free = hasFree
            ? qint64(g_file_info_get_attribute_uint64(info.get(),
                                                      G_FILE_ATTRIBUTE_FILESYSTEM_FREE))
            : -1;
        // Servers without capacity support report nothing or zeros; neither
        // is a real meter, so the row keeps its normal height instead.
        if (total <= 0 || free < 0 || free > total)
            continue;
        usage.append(QJsonObject{{QStringLiteral("uri"), uri},
                                 {QStringLiteral("totalBytes"), double(total)},
                                 {QStringLiteral("freeBytes"), double(free)}});
    }
    return Reply::ok(QJsonObject{{QStringLiteral("usage"), usage}});
}

Reply setExecutable(const QString &uri, bool executable, const CancelToken &cancel)
{
    GFilePtr file(fileForLocation(uri));
    if (file == nullptr)
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    GError *gioError = nullptr;
    GInfoPtr info(g_file_query_info(file.get(), "standard::type,standard::is-symlink,unix::mode",
                                    G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), &gioError));
    if (info == nullptr)
        return Reply::fail(QStringLiteral("unreadable"),
                           gioErrorText(gioError,
                                        QStringLiteral("Could not read the permissions")));
    if (g_file_info_get_file_type(info.get()) != G_FILE_TYPE_REGULAR || g_file_info_get_is_symlink(info.get()))
        return Reply::fail(QStringLiteral("unsupported"),
                           QStringLiteral("Only regular files can change executable permissions"));
    if (!g_file_info_has_attribute(info.get(), G_FILE_ATTRIBUTE_UNIX_MODE))
        return Reply::fail(QStringLiteral("unsupported"),
                           QStringLiteral("This location does not support POSIX permissions"));
    const quint32 mode = g_file_info_get_attribute_uint32(info.get(),
                                                          G_FILE_ATTRIBUTE_UNIX_MODE);
    const quint32 next = executable ? (mode | 0111u) : (mode & ~0111u);
    if (next != mode && !g_file_set_attribute_uint32(
            file.get(), G_FILE_ATTRIBUTE_UNIX_MODE, next, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
            cancel.gio(), &gioError))
        return Reply::fail(QStringLiteral("permission-denied"),
                           gioErrorText(gioError,
                                        QStringLiteral("Could not change the executable bit")));
    if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The permission change was cancelled"));
    return Reply::ok(QJsonObject{
        {QStringLiteral("path"), uri},
        {QStringLiteral("mode"), double(next)},
        {QStringLiteral("octal"),
         QString::number(next & 07777u, 8).rightJustified(4, QLatin1Char('0'))},
        {QStringLiteral("permissions"), permissionsFromMode(next)},
        {QStringLiteral("executable"), (next & 0111u) != 0},
    });
}

QString thumbnailSource(const QString &uri, const QString &root, qint64 maxBytes,
                        const CancelToken &cancel, const PublishDownload &publish,
                        QString *errorCode)
{
    const auto fail = [errorCode]() -> QString {
        return QString();
    };
    if (errorCode != nullptr)
        errorCode->clear();
    // The setting's finite range ends at 100 MiB. A larger value is the
    // explicit unlimited choice, never a larger download budget.
    if (maxBytes > remoteThumbnailCeilingBytes)
        maxBytes = -1;
    // Zero means the feature is off; a negative budget is the caller's
    // "no limit" request and relies on the transfer watchdog instead.
    if (maxBytes == 0) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("disabled");
        return fail();
    }
    GFilePtr file(fileForLocation(uri));
    if (file == nullptr) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("invalid-argument");
        return fail();
    }

    GError *gioError = nullptr;
    GInfoPtr info(g_file_query_info(
        file.get(),
        G_FILE_ATTRIBUTE_STANDARD_SIZE "," G_FILE_ATTRIBUTE_STANDARD_TYPE ","
        G_FILE_ATTRIBUTE_TIME_MODIFIED,
        G_FILE_QUERY_INFO_NONE, cancel.gio(), &gioError));
    if (info == nullptr) {
        if (gioError != nullptr)
            g_error_free(gioError);
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("unreadable");
        return fail();
    }
    if (g_file_info_get_file_type(info.get()) != G_FILE_TYPE_REGULAR) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("unsupported");
        return fail();
    }
    const qint64 announced = qint64(g_file_info_get_size(info.get()));
    if (maxBytes > 0 && announced > maxBytes) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("too-large");
        return fail();
    }
    const qint64 modified = qint64(g_file_info_get_attribute_uint64(
        info.get(), G_FILE_ATTRIBUTE_TIME_MODIFIED));

    const QByteArray digest = QCryptographicHash::hash(
        uri.toUtf8() + '\0' + QByteArray::number(announced) + '\0'
            + QByteArray::number(modified),
        QCryptographicHash::Sha256).toHex();
    QString suffix = QFileInfo(QUrl(uri).path()).suffix().toLower();
    if (suffix.isEmpty() || suffix.size() > 8)
        suffix = QStringLiteral("bin");
    const QString directory = root + QStringLiteral("/remote/")
        + QString::fromLatin1(digest.left(2));
    const QString target = directory + QLatin1Char('/')
        + QString::fromLatin1(digest) + QLatin1Char('.') + suffix;
    const QFileInfo existing(target);
    if (existing.isFile() && !existing.isSymLink() && existing.size() > 0) {
        if (maxBytes > 0 && existing.size() > maxBytes) {
            if (errorCode)
                *errorCode = QStringLiteral("too-large");
            return fail();
        }
        return target;
    }

    GFileInputStream *rawStream = g_file_read(file.get(), cancel.gio(), &gioError);
    if (rawStream == nullptr) {
        if (gioError != nullptr)
            g_error_free(gioError);
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("unreadable");
        return fail();
    }
    const auto stream = std::unique_ptr<GFileInputStream, decltype(&g_object_unref)>(
        rawStream, &g_object_unref);
    if (!QDir().mkpath(directory)) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("failed");
        return fail();
    }

    QSaveFile output(target);
    if (!output.open(QIODevice::WriteOnly)
        || !output.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner)) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("failed");
        return fail();
    }
    QByteArray buffer(64 * 1024, Qt::Uninitialized);
    qint64 written = 0;
    for (;;) {
        if (cancel.cancelled()) {
            output.cancelWriting();
            if (errorCode != nullptr)
                *errorCode = QStringLiteral("cancelled");
            return fail();
        }
        const gssize read = g_input_stream_read(
            G_INPUT_STREAM(stream.get()), buffer.data(), gsize(buffer.size()),
            cancel.gio(), &gioError);
        if (read == 0)
            break;
        if (read < 0) {
            if (gioError != nullptr)
                g_error_free(gioError);
            output.cancelWriting();
            if (errorCode != nullptr)
                *errorCode = QStringLiteral("unreadable");
            return fail();
        }
        written += read;
        if (maxBytes > 0 && written > maxBytes) {
            output.cancelWriting();
            if (errorCode != nullptr)
                *errorCode = QStringLiteral("too-large");
            return fail();
        }
        if (output.write(buffer.constData(), read) != read) {
            output.cancelWriting();
            if (errorCode != nullptr)
                *errorCode = QStringLiteral("failed");
            return fail();
        }
    }
    if (cancel.cancelled() || !publish(output)) {
        if (errorCode != nullptr)
            *errorCode = QStringLiteral("failed");
        return fail();
    }
    return target;
}

Reply open(const QString &uri, const QString &username, const QString &password,
           const CancelToken &cancel)
{
    if (!isRemoteUri(uri))
        return Reply::fail(QStringLiteral("invalid-argument"),
                           QStringLiteral("A network URI is required"));
    QString error;
    const MountStatus mount = ensureMounted(uri, username, password, cancel, &error);
    if (mount != MountStatus::Ready)
        return mountFailure(mount, error);
    if (cancel.cancelled())
        return mountFailure(MountStatus::Cancelled, QStringLiteral("The open was cancelled"));
    GError *gioError = nullptr;
    if (!g_app_info_launch_default_for_uri(uri.toUtf8().constData(), nullptr, &gioError)) {
        const QString message = gioErrorText(
            gioError, QStringLiteral("No application can open this location"));
        return Reply::fail(QStringLiteral("failed"), message);
    }
    QByteArray result = "{\"path\":";
    appendJsonString(result, uri);
    result += ",\"remote\":true}";
    return Reply::okJson(std::move(result));
}

#else

Reply list(const QString &, bool, const QString &, const QString &,
           const CancelToken &, const ChunkSink &) { return noGio(); }
Reply search(const QString &, const QString &, bool, int, const CancelToken &,
             const ChunkSink &) { return noGio(); }

Reply stat(const QString &, bool, const QString &, const QString &,
           const CancelToken &)
{
    return noGio();
}

Reply open(const QString &, const QString &, const QString &,
           const CancelToken &)
{
    return noGio();
}

Reply capabilities(const QString &, const CancelToken &) { return noGio(); }
Reply mkdir(const QString &, const CancelToken &) { return noGio(); }
Reply newFile(const QString &, const CancelToken &) { return noGio(); }
Reply rename(const QString &, const QString &, const CancelToken &) { return noGio(); }
Reply conflicts(const QJsonArray &, const QString &, const CancelToken &) { return noGio(); }
Reply copy(const QJsonArray &, const QString &, bool, bool, const QJsonObject &,
           const CancelToken &, const Report &) { return noGio(); }
Reply trash(const QJsonArray &, const CancelToken &, const Report &) { return noGio(); }
Reply remove(const QJsonArray &, const CancelToken &, const Report &) { return noGio(); }
Reply networkUsage(const QJsonArray &, const CancelToken &) { return noGio(); }
Reply setExecutable(const QString &, bool, const CancelToken &) { return noGio(); }
QString thumbnailSource(const QString &, const QString &, qint64,
                        const CancelToken &, const PublishDownload &, QString *errorCode)
{
    if (errorCode != nullptr)
        *errorCode = QStringLiteral("unavailable");
    return QString();
}

#endif

} // namespace RemoteService
