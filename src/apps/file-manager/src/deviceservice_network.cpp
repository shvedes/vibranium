#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

// ------------------------------------------------------------- volume monitor
//
// GVolumeMonitor and its volumes and mounts are confined to the main context.
// Workers receive value snapshots and query filesystem capacity.
//
// This handoff used to be a BlockingQueuedConnection. If the main thread was
// joining workers at shutdown, the worker waited on a main loop that was
// waiting on the worker: a deadlock. A queued call with a bounded wait keeps
// both sides independent. A missed handoff returns an empty snapshot instead
// of hanging the lane, and shutdown can use a real join.


bool networkScheme(const QString &scheme) {
  static const QSet<QString> schemes = {
      QStringLiteral("sftp"), QStringLiteral("ssh"),
      QStringLiteral("smb"),  QStringLiteral("ftp"),
      QStringLiteral("ftps"), QStringLiteral("dav"),
      QStringLiteral("davs"), QStringLiteral("webdav"),
      QStringLiteral("dav+sd"), QStringLiteral("davs+sd"),
      QStringLiteral("dns-sd"), QStringLiteral("ftpis"),
      QStringLiteral("afp"),  QStringLiteral("nfs"),
      QStringLiteral("mtp"),  QStringLiteral("gphoto2"),
      QStringLiteral("afc"),  QStringLiteral("s3"),
  };
  return schemes.contains(scheme.toLower());
}

// Portable devices are described by their USB descriptor, not by the display
// name GVfs happens to publish for the mount. An MTP/PTP activation root is
// `mtp://[usb:BUS,DEVICE]/`, so sysfs names the exact node behind the URI,
// and AFC (iOS) devices are identified by the protocol itself.
struct UsbFacts {
  bool found = false;
  int vendorId = 0;
  QString vendor;
  QString product;
  QString manufacturer;
};

static QString usbAttribute(const QString &directory, const char *name) {
  QFile file(directory + QLatin1Char('/') + QLatin1String(name));
  if (!file.open(QIODevice::ReadOnly))
    return QString();
  return QString::fromUtf8(file.read(160)).trimmed();
}

static bool usbNumber(const QString &text, int *out) {
  bool ok = false;
  const int value = text.toInt(&ok);
  if (!ok || value < 0)
    return false;
  *out = value;
  return true;
}

static UsbFacts usbFactsForUri(const QString &uri) {
  UsbFacts facts;
  static const QRegularExpression tag(
      QStringLiteral("\\[usb:(\\d+),(\\d+)\\]"));
  const QRegularExpressionMatch match = tag.match(uri);
  int bus = 0;
  int device = 0;
  if (!match.hasMatch() || !usbNumber(match.captured(1), &bus)
      || !usbNumber(match.captured(2), &device))
    return facts;
  const QDir tree(QStringLiteral("/sys/bus/usb/devices"));
  const QStringList nodes = tree.entryList(QDir::Dirs | QDir::NoDotAndDotDot);
  for (const QString &node : nodes) {
    const QString directory = tree.filePath(node);
    int nodeBus = 0;
    int nodeDevice = 0;
    if (!usbNumber(usbAttribute(directory, "busnum"), &nodeBus)
        || !usbNumber(usbAttribute(directory, "devnum"), &nodeDevice))
      continue;
    if (nodeBus != bus || nodeDevice != device)
      continue;
    facts.found = true;
    bool vendorOk = false;
    const int vendor = usbAttribute(directory, "idVendor").toInt(&vendorOk, 16);
    if (vendorOk)
      facts.vendorId = vendor;
    facts.vendor = usbAttribute(directory, "manufacturer");
    facts.product = usbAttribute(directory, "product");
    facts.manufacturer = facts.vendor;
    break;
  }
  return facts;
}

// GIO publishes the device's own vendor/model strings as volume identifiers,
// independent of the display name GVfs happens to invent and independent of
// whether the mount URI carries a USB tag at all. The MTP backend can address
// a device by serial number, which used to leave the sysfs lookup empty and
// every phone looking like a generic network share.
QString volumeIdentifier(GVolume *volume, const char *kind) {
  if (volume == nullptr)
    return QString();
  char *value = g_volume_get_identifier(volume, kind);
  const QString text = QString::fromUtf8(value != nullptr ? value : "").trimmed();
  g_free(value);
  return text;
}

static bool genericPortableName(const QString &label, const QString &scheme) {
  return label.isEmpty() || label.compare(scheme, Qt::CaseInsensitive) == 0
      || label.compare(QLatin1String("MTP device"), Qt::CaseInsensitive) == 0;
}

// One authority for the portable-device row. Classification is protocol
// based: AFC is iOS, MTP is the phone/tablet media protocol and gphoto2 is
// PTP (cameras). Device and vendor strings only name the row; they never
// decide what it is, so a phone with a serial-addressed mount and a camera
// with an unexpected product name both keep the glyph their backend implies.
void applyPortableFacts(QJsonObject &row, GVolume *volume) {
  const QString scheme = row.value(QStringLiteral("scheme")).toString();
  if (scheme != QLatin1String("mtp") && scheme != QLatin1String("gphoto2")
      && scheme != QLatin1String("afc"))
    return;
  const UsbFacts usb = usbFactsForUri(row.value(QStringLiteral("uri")).toString());
  // GIO's volume label is device metadata, not the mount's display string.
  const QString volumeLabel =
      volumeIdentifier(volume, G_VOLUME_IDENTIFIER_KIND_LABEL);
  QString label = row.value(QStringLiteral("label")).toString().trimmed();
  if (genericPortableName(label, scheme)) {
    if (!volumeLabel.isEmpty() && !genericPortableName(volumeLabel, scheme))
      label = volumeLabel;
    else if (!usb.product.isEmpty())
      label = usb.product;
    else if (!usb.manufacturer.isEmpty())
      label = usb.manufacturer;
  }
  row.insert(QStringLiteral("label"), label);
  const bool smartphone = scheme == QLatin1String("afc")
      || scheme == QLatin1String("mtp");
  row.insert(QStringLiteral("smartphone"), smartphone);
  row.insert(QStringLiteral("icon"), smartphone ? QStringLiteral("smartphone")
      : scheme == QLatin1String("gphoto2") ? QStringLiteral("camera")
                                           : QStringLiteral("file-network"));
  if (!usb.vendor.isEmpty())
    row.insert(QStringLiteral("usbVendor"), usb.vendor);
  if (!usb.product.isEmpty())
    row.insert(QStringLiteral("usbProduct"), usb.product);
}

static QJsonObject networkRow(GFile *root, const char *name, bool mounted) {
  char *uri = g_file_get_uri(root);
  char *path = mounted ? g_file_get_path(root) : nullptr;
  const QString address = QString::fromUtf8(uri);
  const QUrl parsed(address);
  const QString scheme = address.section(QLatin1Char(':'), 0, 0).toLower();
  g_free(uri);
  const QString mountPath = QString::fromUtf8(path);
  g_free(path);
  return {
      {QStringLiteral("label"), name && name[0] ? QString::fromUtf8(name)
           : parsed.host().isEmpty() ? address : parsed.host()},
      {QStringLiteral("path"), address},
      {QStringLiteral("mountPath"), mountPath},
      {QStringLiteral("uri"), address},
      {QStringLiteral("device"), address},
      {QStringLiteral("id"), address},
      {QStringLiteral("fstype"), scheme.toUpper()},
      {QStringLiteral("scheme"), scheme},
      {QStringLiteral("username"), parsed.userName()},
      {QStringLiteral("icon"), QStringLiteral("file-network")},
      {QStringLiteral("mounted"), mounted},
      {QStringLiteral("network"), true},
      {QStringLiteral("gvfs"), true},
  };
}

static QString networkInventoryKey(const QString &uri, const QString &scheme) {
  return scheme == QLatin1String("mtp") && uri.endsWith(QLatin1Char('/'))
      ? uri.chopped(1) : uri;
}

NetworkSnapshot networkSnapshot(GVolumeMonitor *monitor) {
  NetworkSnapshot snapshot;
  GVfs *vfs = g_vfs_get_default();
  const char *const *supported =
      vfs != nullptr ? g_vfs_get_supported_uri_schemes(vfs) : nullptr;
  if (supported != nullptr) {
    for (const char *const *scheme = supported; *scheme != nullptr; ++scheme) {
      const QString name = QString::fromUtf8(*scheme).toLower();
      if (networkScheme(name))
        snapshot.schemes.append(name);
    }
    snapshot.schemes.sort();
    snapshot.available = !snapshot.schemes.isEmpty();
  }

  if (monitor == nullptr)
    return snapshot;

  // GVfs publishes the USB volume name separately from the MTP mount, whose
  // display name can be just "mtp". The activation root links the records
  // without opening the device.
  QHash<QString, QString> mtpNames;
  QJsonArray portableVolumes;
  GList *volumes = g_volume_monitor_get_volumes(monitor);
  for (GList *item = volumes; item != nullptr; item = item->next) {
    GVolume *volume = G_VOLUME(item->data);
    GFile *root = g_volume_get_activation_root(volume);
    if (!root)
      continue;
    GMount *mount = g_volume_get_mount(volume);
    char *name = g_volume_get_name(volume);
    auto row = networkRow(root, name, false);
    applyPortableFacts(row, volume);
    const QString scheme = row.value(QStringLiteral("scheme")).toString();
    if (scheme == QLatin1String("mtp")) {
      QString label = row.value(QStringLiteral("label")).toString();
      const QString uri = row.value(QStringLiteral("uri")).toString();
      if (!genericPortableName(label, scheme))
        mtpNames.insert(networkInventoryKey(uri, scheme), label);
      else
        label = mtpNames.value(networkInventoryKey(uri, scheme));
      row.insert(QStringLiteral("label"),
                 label.isEmpty() ? QStringLiteral("MTP device") : label);
    }
    if (mount == nullptr && (scheme == QLatin1String("mtp") ||
                             scheme == QLatin1String("gphoto2") ||
                             scheme == QLatin1String("afc")))
      portableVolumes.append(row);
    g_clear_object(&mount);
    g_free(name);
    g_object_unref(root);
  }
  g_list_free_full(volumes, g_object_unref);

  QSet<QString> seen;
  GList *mounts = g_volume_monitor_get_mounts(monitor);
  for (GList *item = mounts; item != nullptr; item = item->next) {
    GMount *mount = G_MOUNT(item->data);
    GFile *root = g_mount_get_root(mount);
    if (!root)
      continue;
    char *name = g_mount_get_name(mount);
    auto row = networkRow(root, name, true);
    applyPortableFacts(row, nullptr);
    const QString scheme = row.value(QStringLiteral("scheme")).toString();
    const QString key =
        networkInventoryKey(row.value(QStringLiteral("uri")).toString(), scheme);
    if (networkScheme(scheme) && !seen.contains(key)) {
      if (scheme == QLatin1String("mtp")) {
        QString label = row.value(QStringLiteral("label")).toString();
        if (genericPortableName(label, scheme))
          label = mtpNames.value(key);
        row.insert(QStringLiteral("label"),
                   label.isEmpty() ? QStringLiteral("MTP device") : label);
      }
      seen.insert(key);
      snapshot.connected.append(row);
    }
    g_free(name);
    g_object_unref(root);
  }
  g_list_free_full(mounts, g_object_unref);

  for (const QJsonValue &row : portableVolumes) {
    const auto item = row.toObject();
    const QString key = networkInventoryKey(item.value(QStringLiteral("uri")).toString(),
                                            item.value(QStringLiteral("scheme")).toString());
    if (!seen.contains(key)) {
      seen.insert(key);
      snapshot.discovered.append(row);
    }
  }
  return snapshot;
}

QJsonArray volumeSnapshot(GVolumeMonitor *monitor) {
  QJsonArray devices;
  GList *volumes = g_volume_monitor_get_volumes(monitor);
  for (GList *item = volumes; item != nullptr; item = item->next) {
    GVolume *volume = G_VOLUME(item->data);
    char *unixDevice =
        g_volume_get_identifier(volume, G_VOLUME_IDENTIFIER_KIND_UNIX_DEVICE);
    const bool blockBacked = unixDevice != nullptr && unixDevice[0] != '\0';
    g_free(unixDevice);
    if (blockBacked)
      continue;

    GMount *mount = g_volume_get_mount(volume);
    char *uri = nullptr;
    char *path = nullptr;
    if (mount != nullptr) {
      GFile *root = g_mount_get_root(mount);
      uri = g_file_get_uri(root);
      path = g_file_get_path(root);
      g_object_unref(root);
    } else {
      GFile *root = g_volume_get_activation_root(volume);
      if (root != nullptr) {
        uri = g_file_get_uri(root);
        g_object_unref(root);
      }
    }
    if (uri == nullptr || uri[0] == '\0') {
      if (mount != nullptr)
        g_object_unref(mount);
      g_free(uri);
      g_free(path);
      continue;
    }

    char *name = g_volume_get_name(volume);
    const QString uriText = QString::fromUtf8(uri);
    const QString rawScheme = uriText.section(QLatin1Char(':'), 0, 0).toLower();
    // Network and portable-device mounts belong to the Networks section.
    // Keeping them here too made one SFTP share look like a removable
    // disk with a duplicate mount action.
    if (networkScheme(rawScheme)) {
      g_free(name);
      g_free(uri);
      g_free(path);
      if (mount != nullptr)
        g_object_unref(mount);
      continue;
    }
    const QString scheme = rawScheme.toUpper();
    const QString mountedPath =
        path != nullptr ? QString::fromUtf8(path) : QString();
    QJsonObject device{
        {QStringLiteral("label"),
         QString::fromUtf8(name != nullptr ? name : uri)},
        {QStringLiteral("path"), mountedPath},
        {QStringLiteral("mountPath"), mountedPath},
        {QStringLiteral("icon"), QStringLiteral("hard-drive")},
        {QStringLiteral("device"), uriText},
        {QStringLiteral("id"), uriText},
        {QStringLiteral("uri"), uriText},
        {QStringLiteral("fstype"), scheme},
        {QStringLiteral("mounted"), mount != nullptr},
        {QStringLiteral("removable"), true},
        {QStringLiteral("gvfs"), true},
        {QStringLiteral("locked"), false},
        {QStringLiteral("sizeBytes"), 0.0},
        {QStringLiteral("totalBytes"), 0.0},
        {QStringLiteral("freeBytes"), -1.0},
    };
    devices.append(device);
    g_free(name);
    g_free(uri);
    g_free(path);
    if (mount != nullptr)
      g_object_unref(mount);
  }
  g_list_free_full(volumes, g_object_unref);
  return devices;
}

QJsonArray gvfsDevices(QJsonArray devices, const CancelToken &cancel) {
  for (qsizetype i = 0; i < devices.size(); ++i) {
    if (cancel.cancelled())
      break;
    QJsonObject device = devices.at(i).toObject();
    if (!device.value(QStringLiteral("mounted")).toBool())
      continue;
    GFile *root = g_file_new_for_uri(
        device.value(QStringLiteral("uri")).toString().toUtf8().constData());
    GFileInfo *info = g_file_query_filesystem_info(
        root,
        G_FILE_ATTRIBUTE_FILESYSTEM_SIZE "," G_FILE_ATTRIBUTE_FILESYSTEM_FREE,
        cancel.gio(), nullptr);
    if (info != nullptr) {
      const guint64 total = g_file_info_get_attribute_uint64(
          info, G_FILE_ATTRIBUTE_FILESYSTEM_SIZE);
      const guint64 free = g_file_info_get_attribute_uint64(
          info, G_FILE_ATTRIBUTE_FILESYSTEM_FREE);
      if (total > 0) {
        device.insert(QStringLiteral("totalBytes"), double(total));
        device.insert(QStringLiteral("sizeBytes"), double(total));
        device.insert(QStringLiteral("freeBytes"), double(free));
        devices.replace(i, device);
      }
      g_object_unref(info);
    }
    g_object_unref(root);
  }
  return devices;
}

static bool gvfsUriMatches(const QString &rootUri, const QString &uri) {
  QString root = rootUri;
  while (root.endsWith(QLatin1Char('/')))
    root.chop(1);
  QString requested = uri;
  while (requested.endsWith(QLatin1Char('/')))
    requested.chop(1);
  return !requested.isEmpty() &&
         (root == requested || root.startsWith(requested + QLatin1Char('/')));
}

static QString gvfsMountPathNow(GVolumeMonitor *monitor, const QString &uri) {
  if (monitor != nullptr) {
    GList *mounts = g_volume_monitor_get_mounts(monitor);
    QString found;
    for (GList *item = mounts; item != nullptr && found.isEmpty();
         item = item->next) {
      GMount *mount = G_MOUNT(item->data);
      GFile *root = g_mount_get_root(mount);
      char *rootUri = g_file_get_uri(root);
      char *path = g_file_get_path(root);
      if (rootUri != nullptr && path != nullptr && *path != '\0' &&
          gvfsUriMatches(QString::fromUtf8(rootUri), uri))
        found = QString::fromUtf8(path);
      g_free(rootUri);
      g_free(path);
      g_object_unref(root);
    }
    g_list_free_full(mounts, g_object_unref);
    if (!found.isEmpty())
      return found;
  }
  GFile *file = g_file_new_for_uri(uri.toUtf8().constData());
  if (file != nullptr) {
    char *direct = g_file_get_path(file);
    const QString directPath =
        direct != nullptr ? QString::fromUtf8(direct) : QString();
    g_free(direct);
    g_object_unref(file);
    if (!directPath.isEmpty())
      return directPath;
  }
  return QString();
}

struct GvfsMountWait {
  GMainContext *context = nullptr;
  GMainLoop *loop = nullptr;
  GVolumeMonitor *monitor = nullptr;
  GFile *file = nullptr;
  GSource *interrupt = nullptr;
  const CancelToken *token = nullptr;
  QElapsedTimer timer;
  QString uri;
  QString mountPath;
  QString error;
  QByteArray username;
  QByteArray password;
  bool finished = false;
  bool failed = false;
  bool cancelled = false;
  int timeoutMs = 180000;
};

static void gvfsMountReady(GVolumeMonitor *, GMount *mount, gpointer data) {
  auto *wait = static_cast<GvfsMountWait *>(data);
  if (wait == nullptr || mount == nullptr)
    return;
  GFile *root = g_mount_get_root(mount);
  if (root == nullptr)
    return;
  char *rootUri = g_file_get_uri(root);
  if (rootUri != nullptr &&
      gvfsUriMatches(QString::fromUtf8(rootUri), wait->uri)) {
    char *path = g_file_get_path(root);
    QString found = path != nullptr ? QString::fromUtf8(path) : QString();
    g_free(path);
    if (found.isEmpty() && wait->file != nullptr) {
      char *direct = g_file_get_path(wait->file);
      if (direct != nullptr)
        found = QString::fromUtf8(direct);
      g_free(direct);
    }
    if (!found.isEmpty()) {
      wait->mountPath = found;
      if (wait->finished)
        g_main_loop_quit(wait->loop);
    }
  }
  g_free(rootUri);
  g_object_unref(root);
}

static void gvfsAskPassword(GMountOperation *operation, gchar *, gchar *defaultUser,
                     gchar *, GAskPasswordFlags flags, gpointer data) {
  auto *wait = static_cast<GvfsMountWait *>(data);
  if (wait == nullptr) {
    g_mount_operation_reply(operation, G_MOUNT_OPERATION_ABORTED);
    return;
  }
  if (wait->password.isEmpty() && (flags & G_ASK_PASSWORD_NEED_PASSWORD) != 0) {
    wait->error = QStringLiteral("Authentication is required for this location");
    g_mount_operation_reply(operation, G_MOUNT_OPERATION_ABORTED);
    return;
  }
  if (!wait->password.isEmpty())
    g_mount_operation_set_password(operation, wait->password.constData());
  if ((flags & G_ASK_PASSWORD_NEED_USERNAME) != 0) {
    const char *user = !wait->username.isEmpty()
        ? wait->username.constData()
        : (defaultUser != nullptr ? defaultUser : nullptr);
    if (user != nullptr)
      g_mount_operation_set_username(operation, user);
  }
  g_mount_operation_reply(operation, G_MOUNT_OPERATION_HANDLED);
}

static void gvfsMountFinished(GObject *source, GAsyncResult *result, gpointer data) {
  auto *wait = static_cast<GvfsMountWait *>(data);
  GError *error = nullptr;
  gboolean ok = g_file_mount_enclosing_volume_finish(G_FILE(source), result,
                                                     &error);
  if (!ok && error != nullptr &&
      g_error_matches(error, G_IO_ERROR, G_IO_ERROR_ALREADY_MOUNTED)) {
    g_error_free(error);
    error = nullptr;
    ok = TRUE;
  }
  if (!ok) {
    wait->failed = true;
    wait->error = error != nullptr ? QString::fromUtf8(error->message)
                                   : QStringLiteral("Could not mount the location");
    if (wait->mountPath.isEmpty() && wait->error.isEmpty())
      wait->error = QStringLiteral("Could not mount the location");
    if (error != nullptr)
      g_error_free(error);
    g_main_loop_quit(wait->loop);
    return;
  }
  wait->finished = true;
  if (wait->mountPath.isEmpty())
    wait->mountPath = gvfsMountPathNow(wait->monitor, wait->uri);
  if (!wait->mountPath.isEmpty())
    g_main_loop_quit(wait->loop);
}

QString gvfsMountUri(const QString &uri, const QString &username,
                     const QString &password, const CancelToken &cancel,
                     QString *error) {
  if (cancel.cancelled()) {
    if (error != nullptr)
      *error = QStringLiteral("The mount request was cancelled");
    return QString();
  }
  GvfsMountWait wait;
  wait.token = &cancel;
  wait.uri = uri;
  wait.username = username.toUtf8();
  wait.password = password.toUtf8();
  wait.context = g_main_context_new();
  wait.loop = g_main_loop_new(wait.context, FALSE);
  g_main_context_push_thread_default(wait.context);
  wait.monitor = g_volume_monitor_get();
  wait.file = g_file_new_for_uri(uri.toUtf8().constData());

  QString existing = gvfsMountPathNow(wait.monitor, uri);
  if (!existing.isEmpty()) {
    g_object_unref(wait.file);
    g_object_unref(wait.monitor);
    g_main_context_pop_thread_default(wait.context);
    g_main_loop_unref(wait.loop);
    g_main_context_unref(wait.context);
    wait.password.fill('\0');
    return existing;
  }

  g_signal_connect(wait.monitor, "mount-added", G_CALLBACK(gvfsMountReady),
                   &wait);
  GMountOperation *operation = g_mount_operation_new();
  g_signal_connect(operation, "ask-password", G_CALLBACK(gvfsAskPassword),
                   &wait);
  wait.timer.start();
  wait.interrupt = g_timeout_source_new(100);
  g_source_set_callback(
      wait.interrupt,
      [](gpointer data) -> gboolean {
        auto *state = static_cast<GvfsMountWait *>(data);
        if (state->token->cancelled() ||
            QThread::currentThread()->isInterruptionRequested()) {
          state->cancelled = true;
          state->error = QStringLiteral("The mount request was cancelled");
          g_main_loop_quit(state->loop);
          return G_SOURCE_REMOVE;
        }
        if (state->timer.elapsed() >= state->timeoutMs) {
          state->failed = true;
          state->error = QStringLiteral("The mount request timed out");
          g_main_loop_quit(state->loop);
          return G_SOURCE_REMOVE;
        }
        return G_SOURCE_CONTINUE;
      },
      &wait, nullptr);
  g_source_attach(wait.interrupt, wait.context);

  g_file_mount_enclosing_volume(wait.file, G_MOUNT_MOUNT_NONE, operation,
                                cancel.gio(), gvfsMountFinished, &wait);
  g_main_loop_run(wait.loop);
  g_signal_handlers_disconnect_by_func(wait.monitor,
      reinterpret_cast<gpointer>(gvfsMountReady), &wait);
  g_source_destroy(wait.interrupt);
  g_source_unref(wait.interrupt);
  g_signal_handlers_disconnect_by_func(operation,
      reinterpret_cast<gpointer>(gvfsAskPassword), &wait);
  g_object_unref(operation);
  wait.password.fill('\0');
  g_object_unref(wait.file);
  g_object_unref(wait.monitor);
  g_main_context_pop_thread_default(wait.context);
  g_main_loop_unref(wait.loop);
  g_main_context_unref(wait.context);

  if (wait.cancelled || cancel.cancelled()) {
    if (error != nullptr)
      *error = QStringLiteral("The mount request was cancelled");
    return QString();
  }
  if (wait.mountPath.isEmpty()) {
    if (error != nullptr)
      *error = wait.error.isEmpty() ? QStringLiteral("Mounted, but the GVfs mount path is unavailable")
                                    : wait.error;
    return QString();
  }
  return wait.mountPath;
}

struct GvfsUnmountWait {
  GMainLoop *loop = nullptr;
  GSource *interrupt = nullptr;
  const CancelToken *token = nullptr;
  QElapsedTimer timer;
  QString error;
  bool ok = false;
  bool failed = false;
  bool cancelled = false;
  int timeoutMs = 180000;
};

static void gvfsUnmountFinished(GObject *source, GAsyncResult *result, gpointer data) {
  auto *wait = static_cast<GvfsUnmountWait *>(data);
  GError *error = nullptr;
  wait->ok = g_mount_unmount_with_operation_finish(G_MOUNT(source), result,
                                                    &error);
  if (!wait->ok && error != nullptr &&
      g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_MOUNTED)) {
    g_error_free(error);
    error = nullptr;
    wait->ok = TRUE;
  }
  if (!wait->ok) {
    wait->failed = true;
    wait->error = error != nullptr ? QString::fromUtf8(error->message)
                                   : QStringLiteral("Could not unmount the location");
  }
  if (error != nullptr)
    g_error_free(error);
  g_main_loop_quit(wait->loop);
}

bool gvfsUnmountUri(const QString &uri, const CancelToken &cancel,
                    QString *error) {
  if (cancel.cancelled()) {
    if (error != nullptr)
      *error = QStringLiteral("The unmount request was cancelled");
    return false;
  }
  GMainContext *context = g_main_context_new();
  GMainLoop *loop = g_main_loop_new(context, FALSE);
  g_main_context_push_thread_default(context);
  GVolumeMonitor *monitor = g_volume_monitor_get();
  GMount *target = nullptr;
  GList *mounts = g_volume_monitor_get_mounts(monitor);
  for (GList *item = mounts; item != nullptr; item = item->next) {
    GMount *mount = G_MOUNT(item->data);
    GFile *root = g_mount_get_root(mount);
    char *rootUri = g_file_get_uri(root);
    const bool match = rootUri != nullptr &&
        gvfsUriMatches(QString::fromUtf8(rootUri), uri);
    g_free(rootUri);
    g_object_unref(root);
    if (match) {
      target = static_cast<GMount *>(g_object_ref(mount));
      break;
    }
  }
  g_list_free_full(mounts, g_object_unref);
  g_object_unref(monitor);
  if (target == nullptr) {
    g_main_context_pop_thread_default(context);
    g_main_loop_unref(loop);
    g_main_context_unref(context);
    return true;
  }

  GvfsUnmountWait wait;
  wait.loop = loop;
  wait.token = &cancel;
  wait.timer.start();
  wait.interrupt = g_timeout_source_new(100);
  g_source_set_callback(
      wait.interrupt,
      [](gpointer data) -> gboolean {
        auto *state = static_cast<GvfsUnmountWait *>(data);
        if (state->token->cancelled() ||
            QThread::currentThread()->isInterruptionRequested()) {
          state->cancelled = true;
          state->error = QStringLiteral("The unmount request was cancelled");
          g_main_loop_quit(state->loop);
          return G_SOURCE_REMOVE;
        }
        if (state->timer.elapsed() >= state->timeoutMs) {
          state->failed = true;
          state->error = QStringLiteral("The unmount request timed out");
          g_main_loop_quit(state->loop);
          return G_SOURCE_REMOVE;
        }
        return G_SOURCE_CONTINUE;
      },
      &wait, nullptr);
  g_source_attach(wait.interrupt, context);

  g_mount_unmount_with_operation(target, G_MOUNT_UNMOUNT_NONE, nullptr,
                                 cancel.gio(), gvfsUnmountFinished, &wait);
  g_main_loop_run(loop);
  g_source_destroy(wait.interrupt);
  g_source_unref(wait.interrupt);
  g_object_unref(target);
  g_main_context_pop_thread_default(context);
  g_main_loop_unref(loop);
  g_main_context_unref(context);

  if (wait.cancelled || cancel.cancelled()) {
    if (error != nullptr)
      *error = QStringLiteral("The unmount request was cancelled");
    return false;
  }
  if (!wait.ok) {
    if (error != nullptr)
      *error = wait.error.isEmpty() ? QStringLiteral("Could not unmount the location")
                                    : wait.error;
    return false;
  }
  return true;
}

} // namespace vb::filemanager::deviceinternal
