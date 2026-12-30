#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

vb::Result<ListingResult> adminListResult(AdminSession &session, const QString &path,
                                          bool showHidden, const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<ListingResult>::fail(QStringLiteral("mount-failed"), error);
  const QString uri = adminUriForPath(path);
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  GError *gioError = nullptr;
  GFileEnumerator *enumerator = g_file_enumerate_children(
      file, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), &gioError);
  if (enumerator == nullptr) {
    const QString message = gioError != nullptr
                                ? QString::fromUtf8(gioError->message)
                                : QStringLiteral("Could not read this folder");
    if (gioError != nullptr)
      g_error_free(gioError);
    g_object_unref(file);
    return vb::Result<ListingResult>::fail(QStringLiteral("unreadable"), message);
  }

  QVector<ListingEntry> entries;
  int folders = 0;
  int files = 0;
  qint64 bytes = 0;
  constexpr int limit = 20000;
  bool truncated = false;
  GFileInfo *info = nullptr;
  while ((info = g_file_enumerator_next_file(enumerator, cancel.gio(), &gioError)) !=
         nullptr) {
    if (entries.size() >= limit || cancel.cancelled()) {
      truncated = true;
      g_object_unref(info);
      break;
    }
    const QString name = QString::fromUtf8(g_file_info_get_name(info));
    if (!name.isEmpty() && (showHidden || !name.startsWith(QLatin1Char('.')))) {
      ListingEntry entry;
      entry.standard = false;
      entry.facts = adminEntryFacts(adminChildPath(path, name), name, info, cancel);
      if (entry.facts.isDir)
        folders++;
      else {
        files++;
        bytes += qint64(entry.facts.size);
      }
      entries.append(std::move(entry));
    }
    g_object_unref(info);
  }
  if (gioError != nullptr) {
    const QString message = QString::fromUtf8(gioError->message);
    g_error_free(gioError);
    g_file_enumerator_close(enumerator, nullptr, nullptr);
    g_object_unref(enumerator);
    g_object_unref(file);
    return vb::Result<ListingResult>::fail(QStringLiteral("unreadable"), message);
  }
  g_file_enumerator_close(enumerator, nullptr, nullptr);
  g_object_unref(enumerator);
  g_object_unref(file);
  // Root Mode listed without a writable flag, which left the window's
  // directory capability reading the admin folder as read-only. Ask the
  // folder itself: root writes unless the mount is read-only.
  bool writable = true;
  QString writableReason;
  QString writableState = QStringLiteral("unknown");
  {
    GFile *rootFile = g_file_new_for_uri(uri.toUtf8().constData());
    GFileInfo *rootInfo = g_file_query_info(
        rootFile, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), nullptr);
    GFileInfo *space = g_file_query_filesystem_info(
        rootFile, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY, cancel.gio(), nullptr);
    const bool readOnlyMount = space != nullptr
        && g_file_info_has_attribute(space, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY)
        && g_file_info_get_attribute_boolean(space, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY);
    if (space != nullptr)
      g_object_unref(space);
    if (readOnlyMount) {
      writable = false;
      writableState = QStringLiteral("denied");
      writableReason = QStringLiteral("This folder is on a read-only mount");
    } else if (rootInfo != nullptr
               && g_file_info_has_attribute(rootInfo, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)) {
      writableState = g_file_info_get_attribute_boolean(
                          rootInfo, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)
          ? QStringLiteral("supported") : QStringLiteral("denied");
      if (writableState == QLatin1String("denied")) {
        writable = false;
        writableReason = QStringLiteral("This folder is read-only");
      }
    }
    if (rootInfo != nullptr)
      g_object_unref(rootInfo);
    g_object_unref(rootFile);
  }
  ListingResult result;
  result.source = ListingSource::Admin;
  result.path = path;
  result.writable = writable;
  result.writableReason = writableReason;
  result.writableState = writableState;
  result.entries = std::move(entries);
  result.stats = ListingStats{folders, files, bytes};
  result.freeBytes = -1;
  result.truncated = truncated;
  return result;
}

vb::Result<StatResult> adminStatResult(AdminSession &session, const QString &path,
                                        const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<StatResult>::fail(QStringLiteral("mount-failed"), error);
  const QString uri = adminUriForPath(path);
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  GError *gioError = nullptr;
  GFileInfo *info = g_file_query_info(
      file, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), &gioError);
  if (info == nullptr) {
    const QString message = gioError != nullptr
                                ? QString::fromUtf8(gioError->message)
                                : QStringLiteral("Could not read this path");
    if (gioError != nullptr)
      g_error_free(gioError);
    g_object_unref(file);
    return vb::Result<StatResult>::fail(QStringLiteral("not-found"), message);
  }
  QString relative;
  adminRelativePath(path, &relative);
  const QString name = relative == QLatin1String("/")
                           ? QStringLiteral("/")
                           : QFileInfo(path).fileName();
  ListingEntry entry = adminListingEntry(path, name, info, cancel);
  g_object_unref(info);
  g_object_unref(file);
  StatResult result;
  result.source = StatSource::Admin;
  result.entry = entry;
  result.parent = path == adminVirtualRoot()
                      ? adminVirtualRoot()
                      : QFileInfo(path).absolutePath();
  return result;
}

vb::Result<CapabilitiesResult> adminCapabilitiesResult(AdminSession &session,
                                                       const QString &path,
                                                       const CancelToken &cancel) {
  // Capabilities are probed, not inferred from the path: mount
  // first, then read the entry and its filesystem readonly flag,
  // and ask the parent for rename/remove. A read-only mount
  // denies creation even if the entry reports itself writable.
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<CapabilitiesResult>::fail(QStringLiteral("mount-failed"), error);
  const QString uri = adminUriForPath(path);
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  GError *gioError = nullptr;
  GFileInfo *info = g_file_query_info(
      file, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), &gioError);
  if (info == nullptr) {
    const QString message = gioError != nullptr
                                ? QString::fromUtf8(gioError->message)
                                : QStringLiteral("Could not read this path");
    if (gioError != nullptr)
      g_error_free(gioError);
    g_object_unref(file);
    return vb::Result<CapabilitiesResult>::fail(QStringLiteral("not-found"), message);
  }
  const bool isDir = g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY;
  GFileInfo *space = g_file_query_filesystem_info(
      file, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY, cancel.gio(), nullptr);
  const bool readOnlyMount = space != nullptr
      && g_file_info_has_attribute(space, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY)
      && g_file_info_get_attribute_boolean(space, G_FILE_ATTRIBUTE_FILESYSTEM_READONLY);
  if (space != nullptr)
    g_object_unref(space);
  struct AdminAccess {
    bool writable = true;
    QString state = QStringLiteral("unknown");
    QString reason;
  };
  const auto writeAccess = [&](GFileInfo *target) {
    AdminAccess access;
    if (readOnlyMount) {
      access.writable = false;
      access.state = QStringLiteral("denied");
      access.reason = QStringLiteral("This folder is on a read-only mount");
      return access;
    }
    if (target != nullptr
        && g_file_info_has_attribute(target, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)) {
      if (g_file_info_get_attribute_boolean(target, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)) {
        access.state = QStringLiteral("supported");
      } else {
        access.writable = false;
        access.state = QStringLiteral("denied");
        access.reason = QStringLiteral("This folder is read-only");
      }
    }
    return access;
  };
  const AdminAccess own = writeAccess(info);
  const bool ownWritable = own.writable;
  const QString ownReason = own.reason;
  // Rename and removal act on the parent, so they ask the parent.
  bool parentWritable = ownWritable;
  QString parentReason = ownReason;
  QString parentState = own.state;
  {
    const QString parentPath = QFileInfo(path).absolutePath();
    if (parentPath != path && DeviceService::isAdminPath(parentPath)) {
      GFile *parentFile =
          g_file_new_for_uri(adminUriForPath(parentPath).toUtf8().constData());
      GFileInfo *parentInfo = g_file_query_info(
          parentFile, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), nullptr);
      if (parentInfo != nullptr) {
        const AdminAccess parentAccess = writeAccess(parentInfo);
        parentWritable = parentAccess.writable;
        parentState = parentAccess.state;
        parentReason = parentAccess.reason;
        g_object_unref(parentInfo);
      }
      g_object_unref(parentFile);
    }
  }
  const bool readable = !g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ)
      || g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ);
  const bool entryWritable =
      g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)
          ? g_file_info_get_attribute_boolean(info, G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)
          : ownWritable;
  CapabilitiesResult result;
  result.path = path;
  result.isDir = isDir;
  result.readable = readable;
  result.traversable = readable;
  result.create = ownWritable;
  result.createState = own.state;
  result.createReason = ownReason;
  result.rename = parentWritable;
  result.renameState = parentState;
  result.renameReason = parentReason;
  result.remove = parentWritable;
  result.removeState = parentState;
  result.removeReason = parentReason;
  result.writable = entryWritable;
  g_object_unref(info);
  g_object_unref(file);
  if (cancel.cancelled())
    return vb::Result<CapabilitiesResult>::fail(
        QStringLiteral("cancelled"), QStringLiteral("The read was cancelled"));
  return result;
}

bool adminOpenPath(AdminSession &session, const QString &path, QString *error,
                   const CancelToken &cancel) {
  if (!ensureAdminMounted(session, error, cancel))
    return false;
  const QString uri = adminUriForPath(path);
  GError *gioError = nullptr;
  if (!g_app_info_launch_default_for_uri(uri.toUtf8().constData(), nullptr,
                                         &gioError)) {
    if (error != nullptr)
      *error = gioError != nullptr
                   ? QString::fromUtf8(gioError->message)
                   : QStringLiteral("Could not launch the default application");
    if (gioError != nullptr)
      g_error_free(gioError);
    return false;
  }
  return true;
}

void walkAdminUsage(AdminSession &session, const QString &path,
                    AdminUsage &usage, const CancelToken &cancel,
                    int depth) {
  if (cancel.cancelled() || usage.visited >= 50000 || depth > 48) {
    usage.truncated = true;
    return;
  }
  const QString uri = adminUriForPath(path);
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  GError *error = nullptr;
  GFileInfo *info = g_file_query_info(
      file, "standard::type,standard::is-symlink,standard::size",
      G_FILE_QUERY_INFO_NONE, cancel.gio(), &error);
  if (info == nullptr) {
    if (error != nullptr)
      g_error_free(error);
    g_object_unref(file);
    return;
  }
  const bool isDir = g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY &&
                     !g_file_info_get_is_symlink(info);
  const goffset size = g_file_info_get_size(info);
  g_object_unref(info);
  if (!isDir) {
    usage.files++;
    usage.bytes += size;
    usage.visited++;
    g_object_unref(file);
    return;
  }
  GFileEnumerator *enumerator = g_file_enumerate_children(
      file, "standard::name,standard::type,standard::is-symlink,standard::size",
      G_FILE_QUERY_INFO_NONE, cancel.gio(), &error);
  if (enumerator == nullptr) {
    if (error != nullptr)
      g_error_free(error);
    g_object_unref(file);
    return;
  }
  GFileInfo *child = nullptr;
  while ((child = g_file_enumerator_next_file(enumerator, cancel.gio(), &error)) !=
         nullptr) {
    if (cancel.cancelled() || usage.visited >= 50000) {
      usage.truncated = true;
      g_object_unref(child);
      break;
    }
    const QString name = QString::fromUtf8(g_file_info_get_name(child));
    const bool childDir =
        g_file_info_get_file_type(child) == G_FILE_TYPE_DIRECTORY &&
        !g_file_info_get_is_symlink(child);
    const qint64 childSize = g_file_info_get_size(child);
    g_object_unref(child);
    ++usage.visited;
    if (childDir) {
      ++usage.folders;
      walkAdminUsage(session, adminChildPath(path, name), usage, cancel,
                     depth + 1);
    } else {
      ++usage.files;
      usage.bytes += childSize;
    }
  }
  if (error != nullptr)
    g_error_free(error);
  g_file_enumerator_close(enumerator, nullptr, nullptr);
  g_object_unref(enumerator);
  g_object_unref(file);
}

vb::Result<UsageResult> adminUsageResult(AdminSession &session, const QString &path,
                                          const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<UsageResult>::fail(QStringLiteral("mount-failed"), error);
  AdminUsage usage;
  walkAdminUsage(session, path, usage, cancel);
  UsageResult result;
  result.path = path;
  result.bytes = usage.bytes;
  result.files = usage.files;
  result.folders = usage.folders;
  result.truncated = usage.truncated;
  return result;
}

struct AdminSearch {
  QJsonArray rows;
  int visited = 0;
  bool truncated = false;
};

void walkAdminSearch(AdminSession &session, const QString &path,
                     const QString &query, bool showHidden, int limit,
                     AdminSearch &search, const CancelToken &cancel,
                     int depth = 0, const QString &relative = QString()) {
  if (cancel.cancelled() || search.truncated || search.rows.size() >= limit)
    return;
  if (depth > 48 || search.visited >= 250000) {
    search.truncated = true;
    return;
  }
  const QString uri = adminUriForPath(path);
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  GError *error = nullptr;
  GFileEnumerator *enumerator = g_file_enumerate_children(
      file, kAdminAttributes, G_FILE_QUERY_INFO_NONE, cancel.gio(), &error);
  if (enumerator == nullptr) {
    if (error != nullptr)
      g_error_free(error);
    g_object_unref(file);
    return;
  }
  GFileInfo *info = nullptr;
  while ((info = g_file_enumerator_next_file(enumerator, cancel.gio(), &error)) !=
         nullptr) {
    search.visited++;
    if (cancel.cancelled() || search.truncated || search.visited >= 250000 ||
        search.rows.size() >= limit) {
      search.truncated = true;
      g_object_unref(info);
      break;
    }
    const QString name = QString::fromUtf8(g_file_info_get_name(info));
    if (showHidden || !name.startsWith(QLatin1Char('.'))) {
      // The same relative-path match the local walker applies, so the
      // elevated view reports hits inside a matching folder too.
      const QString entryRelative = relative.isEmpty()
          ? name : relative + QLatin1Char('/') + name;
      if (entryRelative.contains(query, Qt::CaseInsensitive)) {
        QJsonObject row = adminEntry(adminChildPath(path, name), name, info, cancel);
        if (hiddenPath(entryRelative))
          row.insert(QStringLiteral("hidden"), true);
        search.rows.append(row);
      }
      const bool isDir =
          g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY &&
          !g_file_info_get_is_symlink(info);
      if (isDir && name != QLatin1String(".git") &&
          name != QLatin1String("node_modules"))
        walkAdminSearch(session, adminChildPath(path, name), query, showHidden,
                        limit, search, cancel, depth + 1, entryRelative);
    }
    g_object_unref(info);
  }
  if (error != nullptr)
    g_error_free(error);
  g_file_enumerator_close(enumerator, nullptr, nullptr);
  g_object_unref(enumerator);
  g_object_unref(file);
}

Reply adminSearchResult(AdminSession &session, const QString &root,
                        const QString &query, bool showHidden, int limit,
                        const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  AdminSearch search;
  walkAdminSearch(session, root, query, showHidden, limit, search, cancel);
  return Reply::ok(QJsonObject{
      {QStringLiteral("root"), root},
      {QStringLiteral("query"), query},
      {QStringLiteral("entries"), search.rows},
      {QStringLiteral("truncated"), search.truncated},
      {QStringLiteral("visited"), search.visited},
  });
}

} // namespace vb::filemanager::deviceinternal
