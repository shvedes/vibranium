#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

vb::Result<EntryOperationResult> adminMkdirResult(AdminSession &session,
                                                   const QString &path,
                                                   const CancelToken &cancel) {
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-argument"),
        QStringLiteral("Choose a folder inside the root view"));
  const QString name = QFileInfo(path).fileName();
  if (!validAdminName(name))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-name"), QStringLiteral("Choose a folder name"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-argument"), QStringLiteral("Not an admin path"));
  if (g_file_query_exists(file, cancel.gio())) {
    g_object_unref(file);
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  }
  GError *gioError = nullptr;
  if (!g_file_make_directory(file, cancel.gio(), &gioError)) {
    g_object_unref(file);
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not create the folder")));
  }
  g_object_unref(file);
  ListingEntry entry;
  if (!adminEntryAt(session, path, &entry, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"), error);
  EntryOperationResult result;
  result.entry = entry;
  return result;
}

vb::Result<EntryOperationResult> adminNewFileResult(AdminSession &session,
                                                     const QString &path,
                                                     const CancelToken &cancel) {
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-argument"),
        QStringLiteral("Choose a file inside the root view"));
  const QString name = QFileInfo(path).fileName();
  if (!validAdminName(name))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-name"), QStringLiteral("Choose a file name"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-argument"), QStringLiteral("Not an admin path"));
  if (g_file_query_exists(file, cancel.gio())) {
    g_object_unref(file);
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  }
  GError *gioError = nullptr;
  GFileOutputStream *stream =
      g_file_create(file, G_FILE_CREATE_NONE, cancel.gio(), &gioError);
  if (stream == nullptr) {
    g_object_unref(file);
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not create the file")));
  }
  const bool closed = g_output_stream_close(G_OUTPUT_STREAM(stream), cancel.gio(), &gioError);
  g_object_unref(stream);
  g_object_unref(file);
  if (!closed)
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not finish creating the file")));
  ListingEntry entry;
  if (!adminEntryAt(session, path, &entry, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"), error);
  EntryOperationResult result;
  result.entry = entry;
  return result;
}

vb::Result<EntryOperationResult> adminRenameResult(AdminSession &session,
                                                   const QString &path,
                                                   const QString &nameValue,
                                                   const CancelToken &cancel) {
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("refused"),
        QStringLiteral("The root view itself cannot be renamed"));
  const QString name = nameValue.trimmed();
  if (!validAdminName(name))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-name"),
        QStringLiteral("Choose a name without a slash"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("mount-failed"), error);
  const QString target =
      QFileInfo(path).absolutePath() + QLatin1Char('/') + name;
  if (target == path) {
    ListingEntry entry;
    if (!adminEntryAt(session, path, &entry, &error, cancel))
      return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"), error);
    EntryOperationResult result;
    result.entry = entry;
    return result;
  }
  if (adminPathExists(target, cancel))
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("invalid-argument"), QStringLiteral("Not an admin path"));
  GError *gioError = nullptr;
  GFile *renamed = g_file_set_display_name(file, name.toUtf8().constData(),
                                           cancel.gio(), &gioError);
  g_object_unref(file);
  if (renamed == nullptr)
    return vb::Result<EntryOperationResult>::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not rename the entry")));
  g_object_unref(renamed);
  ListingEntry entry;
  if (!adminEntryAt(session, target, &entry, &error, cancel))
    return vb::Result<EntryOperationResult>::fail(QStringLiteral("failed"), error);
  EntryOperationResult result;
  result.entry = entry;
  return result;
}

// The x bit of an elevated file. Folders are refused for the same reason the
// local mutation refuses them: clearing x removes traversal access to the
// subtree.
vb::Result<SetExecutableResult> adminSetExecutableResult(AdminSession &session,
                                                         const QString &path,
                                                         bool executable,
                                                         const CancelToken &cancel) {
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return vb::Result<SetExecutableResult>::fail(
        QStringLiteral("refused"), QStringLiteral("This location cannot be changed"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<SetExecutableResult>::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return vb::Result<SetExecutableResult>::fail(
        QStringLiteral("invalid-argument"), QStringLiteral("Not an admin path"));
  GError *gioError = nullptr;
  GFileInfo *info = g_file_query_info(file, kAdminAttributes, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
                                      cancel.gio(), &gioError);
  if (info == nullptr) {
    g_object_unref(file);
    return vb::Result<SetExecutableResult>::fail(
        QStringLiteral("unreadable"),
        takeGError(&gioError, QStringLiteral("Could not read the permissions")));
  }
  const bool editable = g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR &&
                        !g_file_info_get_is_symlink(info) &&
                        g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  const quint32 mode = g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  g_object_unref(info);
  if (!editable) {
    g_object_unref(file);
    return vb::Result<SetExecutableResult>::fail(
        QStringLiteral("unsupported"),
        QStringLiteral("Only regular files with POSIX permissions can be changed"));
  }
  const quint32 next = executable ? (mode | 0111u) : (mode & ~0111u);
  const bool ok = next == mode || g_file_set_attribute_uint32(
      file, G_FILE_ATTRIBUTE_UNIX_MODE, next, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
      cancel.gio(), &gioError);
  g_object_unref(file);
  if (!ok)
    return vb::Result<SetExecutableResult>::fail(
        QStringLiteral("permission-denied"),
        takeGError(&gioError, QStringLiteral("Could not change the executable bit")));
  SetExecutableResult result;
  result.path = path;
  result.hasPathKey = false;
  result.mode = next;
  result.octal = QString::number(next, 8).rightJustified(4, QLatin1Char('0'));
  result.permissions = permissionsFromMode(next);
  result.executable = (next & 0111u) != 0;
  return result;
}

vb::Result<DeleteResult> adminRemoveResult(AdminSession &session,
                                            const DeleteRequest &request,
                                            const QJsonValue &id,
                                            const CancelToken &cancel) {
  const QVector<OperationPathValue> &paths = request.paths;
  if (paths.isEmpty())
    return vb::Result<DeleteResult>::fail(QStringLiteral("invalid-argument"),
                                           QStringLiteral("Choose at least one entry"));
  OperationProgress progress(session.events, id, QStringLiteral("delete"));
  progress.publish(paths.first().display, 0, paths.size());
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<DeleteResult>::fail(QStringLiteral("mount-failed"), error);

  QElapsedTimer clock;
  clock.start();
  QStringList deleted;
  QVector<OperationFailure> failed;
  const auto appendFailure = [&failed](const QString &path, const QString &message) {
    OperationFailure failure;
    failure.path = path;
    failure.message = message;
    failed.append(failure);
  };
  qint64 files = 0;
  qint64 folders = 0;
  const qint64 total = paths.size();
  for (const OperationPathValue &value : paths) {
    if (cancel.cancelled())
      break;
    const QString path = value.display;
    QString relative;
    const bool admin = adminRelativePath(path, &relative);
    if (admin && relative == QLatin1String("/")) {
      appendFailure(path, QStringLiteral("This location is protected"));
      continue;
    }
    if (!admin && (!path.startsWith(QLatin1Char('/')) ||
                   path == QLatin1String("/") || path == QDir::homePath())) {
      appendFailure(path, QStringLiteral("This location is protected"));
      continue;
    }
    GFile *file = mutationGFile(path);
    if (file == nullptr) {
      appendFailure(path, QStringLiteral("Not an absolute path"));
      continue;
    }
    qint64 sourceFiles = 0;
    qint64 sourceFolders = 0;
    if (!deleteAdminTree(file, cancel, &sourceFiles, &sourceFolders, &error)) {
      g_object_unref(file);
      if (cancel.cancelled())
        break;
      appendFailure(path, error);
      continue;
    }
    g_object_unref(file);
    files += sourceFiles;
    folders += sourceFolders;
    deleted.append(path);
    progress.publish(path, deleted.size(), total, 0, 0, files, 0, folders, 0);
  }
  DeleteResult result;
  result.deleted = deleted;
  result.failed = failed;
  result.cancelled = cancel.cancelled();
  result.summary = operationSummaryTyped(files, folders, 0, clock.elapsed());
  result.hasNotice = true;
  result.notice = progress.settle();
  return result;
}

vb::Result<TransferResult> adminCopyResult(AdminSession &session,
                                            const TransferRequest &request,
                                            const QJsonValue &id,
                                            const CancelToken &cancel) {
  const QVector<OperationPathValue> &sources = request.sources;
  if (sources.isEmpty())
    return vb::Result<TransferResult>::fail(QStringLiteral("invalid-argument"),
                                             QStringLiteral("Choose at least one entry"));
  const QString destination = request.destination.requested;
  QString relative;
  // The admin root is the real filesystem root, and pasting into / while
  // browsing as root is legitimate. Only the root itself may not be renamed
  // or deleted (checked by those handlers).
  if (!adminRelativePath(destination, &relative))
    return vb::Result<TransferResult>::fail(
        QStringLiteral("invalid-argument"),
        QStringLiteral("The destination is not in the root view"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return vb::Result<TransferResult>::fail(QStringLiteral("mount-failed"), error);
  GFile *destinationFile = adminGFile(destination);
  GFileInfo *destinationInfo =
      destinationFile != nullptr ? queryAdminFile(destinationFile, true, cancel, &error)
                                 : nullptr;
  if (destinationInfo == nullptr) {
    if (destinationFile != nullptr)
      g_object_unref(destinationFile);
    return vb::Result<TransferResult>::fail(QStringLiteral("not-directory"), error);
  }
  const bool destinationIsDir =
      g_file_info_get_file_type(destinationInfo) == G_FILE_TYPE_DIRECTORY;
  g_object_unref(destinationInfo);
  g_object_unref(destinationFile);
  if (!destinationIsDir)
    return vb::Result<TransferResult>::fail(QStringLiteral("not-directory"),
                                             QStringLiteral("The destination is not a folder"));

  const bool cut = request.cut();
  OperationProgress progress(session.events, id,
      cut ? QStringLiteral("move") : QStringLiteral("copy"));
  progress.publish(sources.first().display, 0, sources.size());
  QElapsedTimer clock;
  clock.start();
  QStringList targets;
  QVector<OperationFailure> failed;
  QStringList skipped;
  const auto appendFailure = [&failed](const QString &path, const QString &message) {
    OperationFailure failure;
    failure.path = path;
    failure.message = message;
    failed.append(failure);
  };
  qint64 files = 0;
  qint64 folders = 0;
  const qint64 total = sources.size();

  for (const OperationPathValue &value : sources) {
    if (cancel.cancelled())
      break;
    const QString source = value.display;
    QString sourceRelative;
    const bool sourceAdmin = adminRelativePath(source, &sourceRelative);
    if ((sourceAdmin && sourceRelative == QLatin1String("/")) ||
        (!sourceAdmin && !source.startsWith(QLatin1Char('/')))) {
      appendFailure(source, QStringLiteral("Not an absolute path"));
      continue;
    }
    // A local source and the mounted root can address the same tree.
    const QString realSource = sourceAdmin ? sourceRelative : source;
    if (cut && QFileInfo(realSource).absolutePath() == relative) {
      skipped.append(source);
      continue;
    }
    if (realSource == QLatin1String("/") || relative == realSource ||
        relative.startsWith(realSource + QLatin1Char('/'))) {
      appendFailure(source, QStringLiteral("A folder cannot be copied into itself"));
      continue;
    }
    const QString name = QFileInfo(source).fileName();
    if (!validAdminName(name)) {
      appendFailure(source, QStringLiteral("Could not choose a target name"));
      continue;
    }
    const QString target = uniqueAdminTarget(destination, name, !cut, cancel);
    if (target.isEmpty()) {
      appendFailure(source, QStringLiteral("Could not choose a target name"));
      continue;
    }
    GFile *sourceFile = mutationGFile(source);
    GFile *targetFile = adminGFile(target);
    if (sourceFile == nullptr || targetFile == nullptr) {
      if (sourceFile != nullptr)
        g_object_unref(sourceFile);
      if (targetFile != nullptr)
        g_object_unref(targetFile);
      appendFailure(source, QStringLiteral("Could not resolve the entry"));
      continue;
    }
    qint64 sourceFiles = 0;
    qint64 sourceFolders = 0;
    const bool copied = copyAdminTree(sourceFile, targetFile, cancel,
                                      &sourceFiles, &sourceFolders, &error);
    g_object_unref(targetFile);
    if (!copied) {
      g_object_unref(sourceFile);
      if (cancel.cancelled())
        break;
      appendFailure(source, error);
      continue;
    }
    files += sourceFiles;
    folders += sourceFolders;
    targets.append(target);
    if (cut) {
      qint64 ignoredFiles = 0;
      qint64 ignoredFolders = 0;
      QString removeError;
      if (!deleteAdminTree(sourceFile, cancel, &ignoredFiles, &ignoredFolders,
                           &removeError)) {
        if (!cancel.cancelled())
          appendFailure(source,
                        QStringLiteral("Copied, but could not remove the original: %1")
                            .arg(removeError));
      }
    }
    g_object_unref(sourceFile);
    progress.publish(source, targets.size(), total, 0, 0, files, 0, folders, 0);
  }

  TransferResult result;
  result.targets = targets;
  result.hasTargetKeys = false;
  result.failed = failed;
  result.skipped = skipped;
  result.moved = false;
  result.hasMoved = false;
  result.cancelled = cancel.cancelled();
  result.bytes = 0;
  result.hasBytes = false;
  result.summary = operationSummaryTyped(files, folders, 0, clock.elapsed());
  result.hasSummary = true;
  result.hasNotice = true;
  result.notice = progress.settle();
  return result;
}

} // namespace vb::filemanager::deviceinternal
