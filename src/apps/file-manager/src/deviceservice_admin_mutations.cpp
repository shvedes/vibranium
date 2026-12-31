#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

// --------------------------------------------------------- admin mutations
//
// The admin:/// mount is process-owned and read/write. These helpers are the
// write half of the session: create, rename, recursive copy/move and recursive
// delete. They deliberately use the same virtual /run/vibranium/admin paths the
// window already browses, so QML does not need a second protocol.

QString takeGError(GError **error, const QString &fallback) {
  GError *value = *error;
  *error = nullptr;
  const QString text =
      value != nullptr ? QString::fromUtf8(value->message) : QString();
  if (value != nullptr)
    g_error_free(value);
  return text.isEmpty() ? fallback : text;
}

GFile *adminGFile(const QString &path) {
  const QString uri = adminUriForPath(path);
  return uri.isEmpty() ? nullptr : g_file_new_for_uri(uri.toUtf8().constData());
}

GFile *mutationGFile(const QString &path) {
  QString relative;
  if (adminRelativePath(path, &relative))
    return adminGFile(path);
  QByteArray raw;
  if (!decodeRequestPath(path, &raw))
    return nullptr;
  return g_file_new_for_path(raw.constData());
}

bool validAdminName(const QString &name) {
  return !name.isEmpty() && name != QLatin1String(".") &&
         name != QLatin1String("..") && !name.contains(QLatin1Char('/')) &&
         !name.contains(QChar::Null);
}

GFileInfo *queryAdminFile(GFile *file, bool follow, const CancelToken &cancel, QString *error) {
  GError *gioError = nullptr;
  GFileInfo *info = g_file_query_info(
      file, "standard::name,standard::type,standard::is-symlink,standard::size",
      follow ? G_FILE_QUERY_INFO_NONE : G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
      cancel.gio(), &gioError);
  if (info == nullptr && error != nullptr)
    *error = takeGError(&gioError, QStringLiteral("Could not read the entry"));
  else if (gioError != nullptr)
    g_error_free(gioError);
  return info;
}

bool adminEntryAt(AdminSession &session, const QString &path,
                  ListingEntry *entry, QString *error,
                  const CancelToken &cancel) {
  if (!ensureAdminMounted(session, error, cancel))
    return false;
  GFile *file = adminGFile(path);
  if (file == nullptr) {
    *error = QStringLiteral("Not an admin path");
    return false;
  }
  GFileInfo *info =
      g_file_query_info(file, kAdminAttributes,
                        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), nullptr);
  if (info == nullptr) {
    g_object_unref(file);
    *error = QStringLiteral("Could not read the entry");
    return false;
  }
  QString relative;
  adminRelativePath(path, &relative);
  const QString name = relative == QLatin1String("/")
                           ? QStringLiteral("/")
                           : QFileInfo(path).fileName();
  *entry = adminListingEntry(path, name, info, cancel);
  g_object_unref(info);
  g_object_unref(file);
  return true;
}

bool deleteAdminTree(GFile *file, const CancelToken &cancel, qint64 *files,
                     qint64 *folders, QString *error, int depth) {
  if (depth > 64) {
    *error = QStringLiteral("The folder tree is too deep");
    return false;
  }
  if (cancel.cancelled()) {
    *error = QStringLiteral("Cancelled");
    return false;
  }
  GFileInfo *info = queryAdminFile(file, false, cancel, error);
  if (info == nullptr)
    return false;
  const bool directory =
      g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY &&
      !g_file_info_get_is_symlink(info);
  g_object_unref(info);

  if (directory) {
    GError *gioError = nullptr;
    GFileEnumerator *children = g_file_enumerate_children(
        file, "standard::name,standard::type,standard::is-symlink",
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), &gioError);
    if (children == nullptr) {
      *error =
          takeGError(&gioError, QStringLiteral("Could not read the folder"));
      return false;
    }
    while (true) {
      GFileInfo *childInfo =
          g_file_enumerator_next_file(children, cancel.gio(), &gioError);
      if (childInfo == nullptr)
        break;
      GFile *child = g_file_enumerator_get_child(children, childInfo);
      const bool ok = deleteAdminTree(child, cancel, files, folders, error, depth + 1);
      g_object_unref(child);
      g_object_unref(childInfo);
      if (!ok) {
        g_file_enumerator_close(children, nullptr, nullptr);
        g_object_unref(children);
        return false;
      }
    }
    g_file_enumerator_close(children, nullptr, nullptr);
    g_object_unref(children);
    if (gioError != nullptr) {
      *error =
          takeGError(&gioError, QStringLiteral("Could not read the folder"));
      return false;
    }
  }

  GError *deleteError = nullptr;
  if (!g_file_delete(file, cancel.gio(), &deleteError)) {
    *error =
        takeGError(&deleteError, QStringLiteral("Could not delete the entry"));
    return false;
  }
  if (directory)
    ++*folders;
  else
    ++*files;
  return true;
}

bool copyAdminTree(GFile *source, GFile *target, const CancelToken &cancel,
                   qint64 *files, qint64 *folders, QString *error, int depth) {
  if (depth > 64) {
    *error = QStringLiteral("The folder tree is too deep");
    return false;
  }
  if (cancel.cancelled()) {
    *error = QStringLiteral("Cancelled");
    return false;
  }
  GFileInfo *info = queryAdminFile(source, false, cancel, error);
  if (info == nullptr)
    return false;
  const bool symlink = g_file_info_get_is_symlink(info);
  const bool directory =
      g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY && !symlink;
  g_object_unref(info);

  GError *gioError = nullptr;
  if (directory) {
    if (!g_file_make_directory(target, cancel.gio(), &gioError)) {
      *error = takeGError(
          &gioError, QStringLiteral("Could not create the destination folder"));
      return false;
    }
    GFileEnumerator *children = g_file_enumerate_children(
        source, "standard::name,standard::type,standard::is-symlink",
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), &gioError);
    if (children == nullptr) {
      *error = takeGError(&gioError,
                          QStringLiteral("Could not read the source folder"));
      return false;
    }
    while (true) {
      GFileInfo *childInfo =
          g_file_enumerator_next_file(children, cancel.gio(), &gioError);
      if (childInfo == nullptr)
        break;
      const char *name = g_file_info_get_name(childInfo);
      GFile *childSource = g_file_enumerator_get_child(children, childInfo);
      GFile *childTarget = g_file_get_child(target, name);
      const bool ok = copyAdminTree(childSource, childTarget, cancel, files,
                                    folders, error, depth + 1);
      g_object_unref(childTarget);
      g_object_unref(childSource);
      g_object_unref(childInfo);
      if (!ok) {
        g_file_enumerator_close(children, nullptr, nullptr);
        g_object_unref(children);
        return false;
      }
    }
    g_file_enumerator_close(children, nullptr, nullptr);
    g_object_unref(children);
    if (gioError != nullptr) {
      *error = takeGError(&gioError,
                          QStringLiteral("Could not read the source folder"));
      return false;
    }
    // Directory mode and timestamps are best effort; the tree is already
    // copied and a metadata failure must not turn that into a false error.
    g_file_copy_attributes(source, target, G_FILE_COPY_ALL_METADATA, cancel.gio(),
                           nullptr);
    ++*folders;
  } else {
    // Metadata is best effort. A backend that cannot copy every xattr must
    // not turn a successful file copy into a failure.
    if (!g_file_copy(source, target, G_FILE_COPY_NOFOLLOW_SYMLINKS, cancel.gio(),
                     nullptr, nullptr, &gioError)) {
      *error =
          takeGError(&gioError, QStringLiteral("Could not copy the entry"));
      return false;
    }
    // Never follow a copied link while applying metadata: that could
    // rewrite the link target instead of the link entry.
    if (!symlink)
      g_file_copy_attributes(source, target, G_FILE_COPY_ALL_METADATA, cancel.gio(),
                             nullptr);
    ++*files;
  }
  return true;
}

bool adminPathExists(const QString &path, const CancelToken &cancel) {
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return false;
  // NOFOLLOW: a dangling symlink still occupies the name and must not be
  // overwritten by a copy's chosen target.
  GFileInfo *info =
      g_file_query_info(file, "standard::type",
                        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, cancel.gio(), nullptr);
  const bool exists = info != nullptr;
  if (info != nullptr)
    g_object_unref(info);
  g_object_unref(file);
  return exists;
}

QString uniqueAdminTarget(const QString &directory, const QString &name,
                          bool copyTag, const CancelToken &cancel) {
  const QFileInfo leaf(name);
  const QString base = leaf.completeBaseName();
  const QString suffix =
      leaf.suffix().isEmpty() ? QString() : QLatin1Char('.') + leaf.suffix();
  QString candidate = directory + QLatin1Char('/') + name;
  if (!adminPathExists(candidate, cancel))
    return candidate;
  for (int i = 1; i < 10000 && !cancel.cancelled(); ++i) {
    const QString tag = copyTag
                            ? (i == 1 ? QStringLiteral(" (copy)")
                                      : QStringLiteral(" (copy %1)").arg(i))
                            : QStringLiteral(" (%1)").arg(i == 1 ? 2 : i + 1);
    candidate = directory + QLatin1Char('/') + base + tag + suffix;
    if (!adminPathExists(candidate, cancel))
      return candidate;
  }
  return QString();
}

} // namespace vb::filemanager::deviceinternal
