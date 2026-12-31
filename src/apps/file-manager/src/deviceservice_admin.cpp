#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

// ------------------------------------------------------------- admin mounts
//
// GVfs admin mounts are MountPerClient. A short-lived helper exits and takes
// its mount with it, and gvfsd-fuse never exposes an admin mount. The backend
// therefore owns the mount for its own lifetime and performs admin I/O through
// GIO, exposing a virtual local path to the window.

constexpr const char *kAdminRootUri = "admin:///";
constexpr const char *kAdminAttributes =
    "standard::name,standard::type,standard::size,standard::content-type,"
    "standard::is-symlink,standard::symlink-target,time::modified,time::"
    "created,"
    "unix::mode,unix::uid,unix::gid,access::can-read,access::can-write,"
    "access::can-execute";

QString adminVirtualRoot() { return QStringLiteral("/run/vibranium/admin"); }

bool adminRelativePath(const QString &raw, QString *relative) {
  if (raw.contains(QChar::Null) || !raw.isValidUtf16() || raw.contains(QChar::ReplacementCharacter))
    return false;
  const QString root = adminVirtualRoot();
  const QString path = QDir::cleanPath(raw);
  if (path == root) {
    *relative = QStringLiteral("/");
    return true;
  }
  if (!path.startsWith(root + QLatin1Char('/')))
    return false;
  *relative = path.mid(root.length());
  return true;
}

QString adminUriForPath(const QString &path) {
  QString relative;
  if (!adminRelativePath(path, &relative))
    return QString();
  // The relative path is a local filename, not URI text. Spaces, '#', '?'
  // and non-ASCII names must survive a create/copy/rename on the mount.
  const QByteArray escaped =
      QUrl::toPercentEncoding(relative, QByteArrayLiteral("/"));
  return QString::fromLatin1(kAdminRootUri) + QString::fromUtf8(escaped);
}

QString adminChildPath(const QString &parent, const QString &name) {
  return parent + QLatin1Char('/') + name;
}

;

struct AdminAsyncState {
  GMainContext *context = g_main_context_new();
  GMainLoop *loop = g_main_loop_new(context, FALSE);
  GCancellable *cancel = g_cancellable_new();
  GSource *interrupt = g_timeout_source_new(100);
  const CancelToken &token;
  bool ok = false;
  QString error;

  explicit AdminAsyncState(const CancelToken &jobToken) : token(jobToken) {
    g_main_context_push_thread_default(context);
    // Poll both cancellation sources: the scheduler's token (a newer
    // request, or shutdown) and the thread's interruption flag (the
    // final backstop when the event loop is already gone).
    g_source_set_callback(
        interrupt,
        [](gpointer data) -> gboolean {
          auto *state = static_cast<AdminAsyncState *>(data);
          if (state->token.cancelled() ||
              QThread::currentThread()->isInterruptionRequested()) {
            g_cancellable_cancel(state->cancel);
            return G_SOURCE_REMOVE;
          }
          return G_SOURCE_CONTINUE;
        },
        this, nullptr);
    g_source_attach(interrupt, context);
  }

  ~AdminAsyncState() {
    g_source_destroy(interrupt);
    g_source_unref(interrupt);
    g_object_unref(cancel);
    g_main_loop_unref(loop);
    g_main_context_pop_thread_default(context);
    g_main_context_unref(context);
  }
};

static void adminMountFinished(GObject *source, GAsyncResult *result, gpointer data) {
  auto *state = static_cast<AdminAsyncState *>(data);
  GError *error = nullptr;
  state->ok =
      g_file_mount_enclosing_volume_finish(G_FILE(source), result, &error);
  // Leaving root unmounts the process-owned mount, but GVfs can still report
  // it as mounted when a tab re-enters immediately. That is the state the
  // window wants, not an error to show.
  if (!state->ok && error != nullptr && error->domain == G_IO_ERROR &&
      error->code == G_IO_ERROR_ALREADY_MOUNTED) {
    state->ok = true;
  }
  if (!state->ok)
    state->error = error != nullptr ? QString::fromUtf8(error->message)
                                    : QStringLiteral("The admin mount failed");
  if (error != nullptr)
    g_error_free(error);
  g_main_loop_quit(state->loop);
}

bool ensureAdminMounted(AdminSession &session, QString *error,
                        const CancelToken &cancel) {
  if (session.file != nullptr)
    return true;
  GFile *file = g_file_new_for_uri(kAdminRootUri);
  GMountOperation *operation = g_mount_operation_new();
  AdminAsyncState state(cancel);
  g_file_mount_enclosing_volume(file, G_MOUNT_MOUNT_NONE, operation,
                                state.cancel, adminMountFinished, &state);
  g_main_loop_run(state.loop);
  g_object_unref(operation);
  if (!state.ok) {
    if (error != nullptr)
      *error = cancel.cancelled()
                   ? QStringLiteral("The admin mount was cancelled")
                   : state.error;
    g_object_unref(file);
    return false;
  }
  // Starting gvfsd-admin through pkexec is only half of the authorization:
  // the backend checks org.gtk.vfs.file-operations on every operation, and a
  // daemon left over from an earlier session mounts without any prompt at
  // all. One query runs that check here, before a caller hands the virtual
  // root to the window, so root mode is revealed after the polkit answer
  // instead of while its dialog is still open.
  GError *authorizeError = nullptr;
  GFileInfo *authorized = g_file_query_info(
      file, G_FILE_ATTRIBUTE_STANDARD_TYPE, G_FILE_QUERY_INFO_NONE,
      cancel.gio(), &authorizeError);
  if (authorized == nullptr) {
    const bool denied =
        authorizeError != nullptr &&
        g_error_matches(authorizeError, G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED);
    const QString reason =
        authorizeError != nullptr ? QString::fromUtf8(authorizeError->message)
                                  : QString();
    if (authorizeError != nullptr)
      g_error_free(authorizeError);
    if (error != nullptr)
      *error = cancel.cancelled()
                   ? QStringLiteral("The admin authorization was cancelled")
                   : denied || reason.isEmpty()
                         ? QStringLiteral("Root browsing was not authorized")
                         : reason;
    g_object_unref(file);
    return false;
  }
  g_object_unref(authorized);

  session.file = file;
  GError *mountError = nullptr;
  session.mount = g_file_find_enclosing_mount(file, nullptr, &mountError);
  if (mountError != nullptr)
    g_error_free(mountError);
  return true;
}

static void adminUnmountFinished(GObject *source, GAsyncResult *result,
                          gpointer data) {
  auto *state = static_cast<AdminAsyncState *>(data);
  GError *error = nullptr;
  state->ok =
      g_mount_unmount_with_operation_finish(G_MOUNT(source), result, &error);
  if (!state->ok)
    state->error = error != nullptr
                       ? QString::fromUtf8(error->message)
                       : QStringLiteral("The admin unmount failed");
  if (error != nullptr)
    g_error_free(error);
  g_main_loop_quit(state->loop);
}

void unmountAdmin(AdminSession &session) {
  bool unmounted = true;
  if (session.mount != nullptr) {
    const CancelToken never;
    AdminAsyncState state(never);
    // The mount is exclusive to this backend process and no tab is browsing
    // it, so a busy volume should be released rather than leave the session
    // half-cleared for the next root entry.
    g_mount_unmount_with_operation(session.mount, G_MOUNT_UNMOUNT_FORCE, nullptr,
                                   state.cancel, adminUnmountFinished, &state);
    g_main_loop_run(state.loop);
    unmounted = state.ok;
    if (unmounted) {
      g_object_unref(session.mount);
      session.mount = nullptr;
    }
  }
  if (unmounted && session.file != nullptr) {
    g_object_unref(session.file);
    session.file = nullptr;
  }
}

EntryFacts adminEntryFacts(const QString &path, const QString &name,
                           GFileInfo *info, const CancelToken &cancel) {
  const bool isDir = g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY;
  const bool isSymlink = g_file_info_get_is_symlink(info);
  const char *contentTypeText = g_file_info_get_content_type(info);
  const QString contentType = contentTypeText != nullptr
                                  ? QString::fromUtf8(contentTypeText)
                                  : QString();
  QMimeType mime = mimeDatabase().mimeTypeForName(contentType);
  if (!mime.isValid())
    mime = mimeDatabase().mimeTypeForFile(name, QMimeDatabase::MatchExtension);
  const quint32 mode =
      g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  const guint64 modified =
      g_file_info_get_attribute_uint64(info, G_FILE_ATTRIBUTE_TIME_MODIFIED);
  const guint64 created =
      g_file_info_get_attribute_uint64(info, G_FILE_ATTRIBUTE_TIME_CREATED);
  const quint32 uid =
      g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_UID);
  const guint32 gid =
      g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_GID);
  const char *targetText = g_file_info_get_attribute_byte_string(
      info, G_FILE_ATTRIBUTE_STANDARD_SYMLINK_TARGET);
  bool broken = false;
  if (isSymlink) {
    const QString uri = adminUriForPath(path);
    if (!uri.isEmpty()) {
      GFile *link = g_file_new_for_uri(uri.toUtf8().constData());
      GError *linkError = nullptr;
      GFileInfo *target = g_file_query_info(
          link, "standard::type", G_FILE_QUERY_INFO_NONE, cancel.gio(), &linkError);
      broken = target == nullptr;
      if (target != nullptr)
        g_object_unref(target);
      if (linkError != nullptr)
        g_error_free(linkError);
      g_object_unref(link);
    }
  }
  EntryFacts facts;
  facts.name = name;
  facts.path = path;
  facts.isDir = isDir;
  facts.isSymlink = isSymlink;
  facts.broken = broken;
  facts.size = isDir ? 0 : quint64(g_file_info_get_size(info));
  facts.modified = qint64(modified) * 1000;
  facts.created = qint64(created) * 1000;
  facts.hidden = name.startsWith(QLatin1Char('.'));
  facts.mime = mime.name();
  facts.kind = kindOfName(isDir, name, mime);
  facts.typeLabel = typeLabelOfName(isDir, name, mime);
  facts.permissions = permissionsFromMode(mode, isDir, isSymlink);
  facts.octal = QString::number(mode & 07777, 8).rightJustified(4, QLatin1Char('0'));
  facts.owner = userName(uid);
  facts.group = groupName(gid);
  facts.uid = uid;
  facts.gid = gid;
  facts.mode = mode;
  facts.readable =
      g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ);
  facts.writable =
      g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE);
  facts.executable =
      g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_EXECUTE);
  facts.executableEditable =
      !isSymlink && g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR &&
      g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  facts.target = targetText != nullptr ? QString::fromUtf8(targetText) : QString();
  return facts;
}

ListingEntry adminListingEntry(const QString &path, const QString &name,
                               GFileInfo *info, const CancelToken &cancel) {
  ListingEntry entry;
  entry.standard = false;
  entry.facts = adminEntryFacts(path, name, info, cancel);
  return entry;
}

QJsonObject adminEntry(const QString &path, const QString &name,
                       GFileInfo *info, const CancelToken &cancel) {
  return listingEntryToJsonObject(adminListingEntry(path, name, info, cancel));
}

} // namespace vb::filemanager::deviceinternal
