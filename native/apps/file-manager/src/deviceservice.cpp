#include "deviceservice.h"
#include "requestidentity.h"
#include "cupservice.h"
#include "diagnostics.h"
#include "operationsummary.h"
#include "operationprogress.h"
#include "archiveservice.h"
#include "fileentry.h"
#include <vb/mediainfo/mediainfo.h>
#include "thumbnails.h"

#include <QCoreApplication>
#include <QDeadlineTimer>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonParseError>
#include <QLocale>
#include <QMimeDatabase>
#include <QMimeType>
#include <QProcess>
#include <QRegularExpression>
#include <QSet>
#include <QStandardPaths>
#include <QStorageInfo>
#include <QTemporaryFile>
#include <QThread>
#include <QUrl>

#ifdef HAVE_GIO
// GDBus introspection calls a struct member `signals`; Qt's keyword macro
// would turn that field into a syntax error while parsing the GIO headers.
#ifdef signals
#undef signals
#endif
#include <gio/gio.h>
#endif

#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mntent.h>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>

namespace {

// ---------------------------------------------------------------- processes

QString toolPath(const QString &name) {
  const QString found = QStandardPaths::findExecutable(name);
  if (!found.isEmpty())
    return found;
  const QStringList fallbacks = {
      QStringLiteral("/usr/bin/") + name,
      QStringLiteral("/usr/sbin/") + name,
      QStringLiteral("/bin/") + name,
      QStringLiteral("/sbin/") + name,
  };
  for (const QString &candidate : fallbacks) {
    if (QFileInfo(candidate).isExecutable())
      return candidate;
  }
  return QString();
}

// Bounded external command. The loop is intentionally cooperative: shutdown
// and a cancelled job kill the child instead of waiting out a 180 s polkit
// prompt, and the deadline keeps a broken helper from pinning a lane forever.
bool runTool(const QString &program, const QStringList &arguments,
             int timeoutMs, QString *output, QString *error,
             const CancelToken *cancel = nullptr) {
  if (program.isEmpty())
    return false;
  QProcess process;
  process.start(program, arguments);
  if (!process.waitForStarted(3000)) {
    *error =
        QStringLiteral("Could not start %1").arg(QFileInfo(program).fileName());
    return false;
  }
  QDeadlineTimer deadline(timeoutMs);
  while (process.state() != QProcess::NotRunning) {
    const bool cancelled = cancel != nullptr && cancel->cancelled();
    if (cancelled || QThread::currentThread()->isInterruptionRequested() ||
        deadline.hasExpired()) {
      process.kill();
      process.waitForFinished(1000);
      *error = QStringLiteral("%1 interrupted or timed out")
                   .arg(QFileInfo(program).fileName());
      return false;
    }
    process.waitForFinished(int(qMin<qint64>(100, deadline.remainingTime())));
  }
  *output = QString::fromLocal8Bit(process.readAllStandardOutput()).trimmed();
  *error = QString::fromLocal8Bit(process.readAllStandardError()).trimmed();
  return process.exitStatus() == QProcess::NormalExit &&
         process.exitCode() == 0;
}

// ------------------------------------------------------------ block devices

bool blockDeviceRemovable(const QString &name, int depth) {
  if (name.isEmpty() || depth > 8)
    return false;
  QFile flag(QStringLiteral("/sys/class/block/") + name +
             QStringLiteral("/removable"));
  if (flag.open(QIODevice::ReadOnly) &&
      flag.readAll().trimmed() == QByteArrayLiteral("1"))
    return true;

  // A dm-crypt mapper has no removable bit of its own; its slave chain still
  // ends at the physical USB disk. Walk it before falling back to the
  // partition's parent disk below.
  const QDir slaves(QStringLiteral("/sys/class/block/") + name +
                    QStringLiteral("/slaves"));
  const QStringList slaveNames =
      slaves.entryList(QDir::Dirs | QDir::NoDotAndDotDot, QDir::Name);
  for (const QString &slave : slaveNames) {
    if (blockDeviceRemovable(slave, depth + 1))
      return true;
  }

  // Partitions inherit the removable bit from their parent disk. Resolve
  // /sys/class/block/sda1 through its canonical device path, then read the
  // disk directory (the component after "block") rather than the partition.
  const QString sysPath = QStringLiteral("/sys/class/block/") + name;
  const QString canonical = QFileInfo(sysPath).canonicalFilePath();
  const QStringList parts =
      canonical.split(QLatin1Char('/'), Qt::SkipEmptyParts);
  const int block = parts.lastIndexOf(QStringLiteral("block"));
  const QString disk =
      block >= 0 && block + 1 < parts.size() ? parts[block + 1] : name;
  if (disk != name && blockDeviceRemovable(disk, depth + 1))
    return true;
  return false;
}

bool removableBlockDevice(const QString &devicePath) {
  if (devicePath.isEmpty())
    return false;
  const QString canonical = QFileInfo(devicePath).canonicalFilePath();
  const QString name =
      QFileInfo(canonical.isEmpty() ? devicePath : canonical).fileName();
  return blockDeviceRemovable(name, 0);
}

// Everything lsblk knows about a block device, keyed by its canonical path.
// The inventory is shared by mounted and unmounted rows so a device keeps the
// same removable flag and stable identity across mount and reboot. Without
// this, a mounted USB stick is rebuilt from QStorageInfo, which only carries a
// device path, and can lose the removable bit that lsblk still reports.
struct BlockInfo {
  bool removable = false;
  QString label;
  QString uuid;
  QString partUuid;
};

QString canonicalBlockPath(const QString &device) {
  if (device.isEmpty())
    return {};
  const QString canonical = QFileInfo(device).canonicalFilePath();
  return canonical.isEmpty() ? device : canonical;
}

// Every leaf filesystem lsblk knows about that is not currently mounted, plus
// metadata for every leaf (including the mounted ones) in `all`. The UDisks2
// mount verb below is what actually asks polkit for permission; this list only
// decides which rows the sidebar offers.
QJsonArray unmountedDevices(const CancelToken &cancel,
                            QHash<QString, BlockInfo> *all = nullptr) {
  const QString lsblk = toolPath(QStringLiteral("lsblk"));
  if (lsblk.isEmpty())
    return {};
  QString output;
  QString error;
  if (!runTool(
          lsblk,
          {QStringLiteral("--json"), QStringLiteral("--bytes"),
           QStringLiteral("-o"),
           QStringLiteral("NAME,PATH,TYPE,FSTYPE,LABEL,PARTLABEL,SIZE,"
                          "MOUNTPOINTS,RM,HOTPLUG,TRAN,MODEL,UUID,PARTUUID")},
          5000, &output, &error, &cancel))
    return {};
  QJsonParseError parseError;
  const QJsonDocument document =
      QJsonDocument::fromJson(output.toUtf8(), &parseError);
  if (parseError.error != QJsonParseError::NoError || !document.isObject())
    return {};

  static const QSet<QString> unsupported = {
      QStringLiteral("swap"),
      QStringLiteral("linux_raid_member"),
      QStringLiteral("LVM2_member"),
      QStringLiteral("zfs_member"),
      QStringLiteral("bcache"),
      QStringLiteral("isw_raid_member"),
      QStringLiteral("ddf_raid_member"),
  };
  QJsonArray devices;
  const std::function<void(const QJsonArray &, bool)> visit =
      [&](const QJsonArray &nodes, bool inheritedRemovable) {
        for (const QJsonValue &value : nodes) {
          if (cancel.cancelled())
            return;
          const QJsonObject node = value.toObject();
          const QString transport =
              node.value(QStringLiteral("tran")).toString();
          const bool nodeRemovable =
              node.value(QStringLiteral("rm")).toBool() ||
              node.value(QStringLiteral("hotplug")).toBool() ||
              transport == QLatin1String("usb");
          const bool removable = nodeRemovable || inheritedRemovable;
          const QJsonArray children =
              node.value(QStringLiteral("children")).toArray();
          if (!children.isEmpty()) {
            visit(children, removable);
            continue;
          }
          const QString type = node.value(QStringLiteral("type")).toString();
          // `crypt` is the dm-crypt child of an unlocked LUKS partition. Its
          // filesystem is ordinary, and it inherits the USB bit from the
          // encrypted parent that lsblk nests it under.
          if (type != QLatin1String("disk") && type != QLatin1String("part") &&
              type != QLatin1String("crypt"))
            continue;
          const QString fsType =
              node.value(QStringLiteral("fstype")).toString().trimmed();
          if (fsType.isEmpty() || unsupported.contains(fsType))
            continue;
          QString device =
              node.value(QStringLiteral("path")).toString().trimmed();
          if (device.isEmpty())
            device = QStringLiteral("/dev/") +
                     node.value(QStringLiteral("name")).toString();
          if (!device.startsWith(QLatin1String("/dev/")))
            continue;
          QString label =
              node.value(QStringLiteral("label")).toString().trimmed();
          if (label.isEmpty())
            label =
                node.value(QStringLiteral("partlabel")).toString().trimmed();
          const QString uuid =
              node.value(QStringLiteral("uuid")).toString().trimmed();
          const QString partUuid =
              node.value(QStringLiteral("partuuid")).toString().trimmed();
          if (all != nullptr) {
            BlockInfo info;
            info.removable = removable;
            info.label = label;
            info.uuid = uuid;
            info.partUuid = partUuid;
            all->insert(canonicalBlockPath(device), info);
          }
          bool mounted = false;
          for (const QJsonValue &mount :
               node.value(QStringLiteral("mountpoints")).toArray()) {
            if (mount.toString().startsWith(QLatin1Char('/'))) {
              mounted = true;
              break;
            }
          }
          if (mounted)
            continue;
          if (label.isEmpty())
            label = node.value(QStringLiteral("model")).toString().trimmed();
          if (label.isEmpty())
            label = node.value(QStringLiteral("name")).toString().trimmed();
          const double size = node.value(QStringLiteral("size")).toDouble();
          devices.append(QJsonObject{
              {QStringLiteral("label"), label},
              {QStringLiteral("path"), QString()},
              {QStringLiteral("mountPath"), QString()},
              {QStringLiteral("icon"), fsType == QLatin1String("crypto_LUKS")
                                           ? QStringLiteral("lock")
                                           : QStringLiteral("hard-drive")},
              {QStringLiteral("device"), device},
              {QStringLiteral("id"), !uuid.isEmpty()       ? uuid
                                     : !partUuid.isEmpty() ? partUuid
                                                           : device},
              {QStringLiteral("name"),
               node.value(QStringLiteral("name")).toString()},
              {QStringLiteral("fstype"), fsType},
              {QStringLiteral("locked"),
               fsType == QLatin1String("crypto_LUKS")},
              {QStringLiteral("mounted"), false},
              {QStringLiteral("removable"), removable},
              {QStringLiteral("sizeBytes"), size},
              {QStringLiteral("totalBytes"), size},
              {QStringLiteral("freeBytes"), 0.0},
          });
        }
      };
  visit(document.object().value(QStringLiteral("blockdevices")).toArray(),
        false);
  return devices;
}

QString mountPointForDevice(const QString &device) {
  const QString findmnt = toolPath(QStringLiteral("findmnt"));
  if (!findmnt.isEmpty()) {
    QString output;
    QString error;
    if (runTool(findmnt,
                {QStringLiteral("-n"), QStringLiteral("-o"),
                 QStringLiteral("TARGET"), QStringLiteral("--source"), device},
                3000, &output, &error)) {
      const QString target = output.split(QLatin1Char('\n')).value(0).trimmed();
      if (target.startsWith(QLatin1Char('/')))
        return target;
    }
  }
  return QString();
}

bool systemMount(const QString &path, const QByteArray &fsType) {
  if (path == QLatin1String("/"))
    return true;
  if (path.startsWith(QLatin1String("/run/media/")))
    return false;
  static const QStringList roots = {
      QStringLiteral("/proc"),     QStringLiteral("/sys"),
      QStringLiteral("/dev"),      QStringLiteral("/run"),
      QStringLiteral("/snap"),     QStringLiteral("/var/lib"),
      QStringLiteral("/var/snap"), QStringLiteral("/boot"),
      QStringLiteral("/efi"),      QStringLiteral("/tmp"),
  };
  for (const QString &root : roots) {
    if (path == root || path.startsWith(root + QLatin1Char('/')))
      return true;
  }
  static const QSet<QByteArray> pseudo = {
      "proc",       "sysfs",  "devtmpfs",  "devpts",     "tmpfs",
      "ramfs",      "cgroup", "cgroup2",   "securityfs", "pstore",
      "efivarfs",   "bpf",    "autofs",    "debugfs",    "tracefs",
      "configfs",   "mqueue", "hugetlbfs", "fusectl",    "binfmt_misc",
      "rpc_pipefs", "nsfs",   "selinuxfs", "nfsd",       "overlay",
      "squashfs",   "none",
  };
  return pseudo.contains(fsType);
}

bool networkFilesystem(const QByteArray &type) {
  static const QSet<QByteArray> types = {
      "nfs", "nfs4", "cifs", "smb3", "smbfs", "ceph", "9p", "afs", "coda",
      "davfs", "fuse.davfs", "fuse.sshfs", "fuse.rclone", "fuse.s3fs",
      "fuse.glusterfs", "glusterfs",
  };
  return types.contains(type);
}

#ifdef HAVE_GIO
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
template <typename F>
auto onMonitorThread(F read, QObject *context = QCoreApplication::instance()) {
  using Result = decltype(read());
  struct State {
    std::mutex mutex;
    std::condition_variable ready;
    bool done = false;
    Result value{};
  };
  auto state = std::make_shared<State>();
  if (context == nullptr)
    return Result{};

  QMetaObject::invokeMethod(
      context,
      [state, read] {
        Result result = read();
        std::lock_guard lock(state->mutex);
        state->value = std::move(result);
        state->done = true;
        state->ready.notify_all();
      },
      Qt::QueuedConnection);

  std::unique_lock lock(state->mutex);
  if (!state->ready.wait_for(lock, std::chrono::seconds(1),
                             [&] { return state->done; }))
    return Result{};
  return std::move(state->value);
}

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

QString usbAttribute(const QString &directory, const char *name) {
  QFile file(directory + QLatin1Char('/') + QLatin1String(name));
  if (!file.open(QIODevice::ReadOnly))
    return QString();
  return QString::fromUtf8(file.read(160)).trimmed();
}

bool usbNumber(const QString &text, int *out) {
  bool ok = false;
  const int value = text.toInt(&ok);
  if (!ok || value < 0)
    return false;
  *out = value;
  return true;
}

UsbFacts usbFactsForUri(const QString &uri) {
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

bool genericPortableName(const QString &label, const QString &scheme) {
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

QJsonObject networkRow(GFile *root, const char *name, bool mounted) {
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

struct NetworkSnapshot {
  bool available = false;
  QStringList schemes;
  QJsonArray connected;
  QJsonArray discovered;
};

QString networkInventoryKey(const QString &uri, const QString &scheme) {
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

QString gvfsMountPathForUri(const QString &uri) {
  // Ask GIO directly first: g_file_get_path maps a mounted daemon URI to
  // its gvfsd-fuse path. The volume monitor can be a step behind a just
  // completed mount. Admin URIs never come here; they are served by the
  // backend's own GIO mount, which gvfsd-fuse does not expose.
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

  // Copy the uri: the handoff is asynchronous and may outlive this call.
  return onMonitorThread([uri] {
    GVolumeMonitor *monitor = g_volume_monitor_get();
    GList *mounts = g_volume_monitor_get_mounts(monitor);
    QString found;
    for (GList *item = mounts; item != nullptr && found.isEmpty();
         item = item->next) {
      GMount *mount = G_MOUNT(item->data);
      GFile *root = g_mount_get_root(mount);
      char *rootUri = g_file_get_uri(root);
      char *path = g_file_get_path(root);
      if (rootUri != nullptr && path != nullptr &&
          QString::fromUtf8(rootUri).startsWith(uri))
        found = QString::fromUtf8(path);
      g_free(rootUri);
      g_free(path);
      g_object_unref(root);
    }
    g_list_free_full(mounts, g_object_unref);
    g_object_unref(monitor);
    return found;
  });
}

// ------------------------------------------------------------- admin mounts
//
// GVfs admin mounts are MountPerClient. A `gio mount` child exits and takes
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

struct AdminSession {
  GFile *file = nullptr;
  GMount *mount = nullptr;
  // Diagnostic progress for the window's operation toast. Session state is
  // otherwise only the mount; the sink belongs to the backend.
  std::function<void(const QJsonObject &)> events;

  ~AdminSession() {
    g_clear_object(&mount);
    g_clear_object(&file);
  }
};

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

void adminMountFinished(GObject *source, GAsyncResult *result, gpointer data) {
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

void adminUnmountFinished(GObject *source, GAsyncResult *result,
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

QJsonObject adminEntry(const QString &path, const QString &name,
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
  return QJsonObject{
      {QStringLiteral("name"), name},
      {QStringLiteral("path"), path},
      {QStringLiteral("isDir"), isDir},
      {QStringLiteral("isSymlink"), isSymlink},
      {QStringLiteral("broken"), broken},
      {QStringLiteral("size"),
       isDir ? 0.0 : double(g_file_info_get_size(info))},
      {QStringLiteral("modified"), double(modified) * 1000.0},
      {QStringLiteral("created"), double(created) * 1000.0},
      {QStringLiteral("hidden"), name.startsWith(QLatin1Char('.'))},
      {QStringLiteral("mime"), mime.name()},
      {QStringLiteral("kind"), kindOfName(isDir, name, mime)},
      {QStringLiteral("typeLabel"), typeLabelOfName(isDir, name, mime)},
      {QStringLiteral("permissions"),
       permissionsFromMode(mode, isDir, isSymlink)},
      {QStringLiteral("octal"),
       QString::number(mode & 07777, 8).rightJustified(4, QLatin1Char('0'))},
      {QStringLiteral("owner"), userName(uid)},
      {QStringLiteral("group"), groupName(gid)},
      {QStringLiteral("uid"), double(uid)},
      {QStringLiteral("gid"), double(gid)},
      {QStringLiteral("mode"), int(mode)},
      {QStringLiteral("readable"), g_file_info_get_attribute_boolean(
                                       info, G_FILE_ATTRIBUTE_ACCESS_CAN_READ)},
      {QStringLiteral("writable"),
       g_file_info_get_attribute_boolean(info,
                                         G_FILE_ATTRIBUTE_ACCESS_CAN_WRITE)},
      {QStringLiteral("executable"),
       g_file_info_get_attribute_boolean(info,
                                         G_FILE_ATTRIBUTE_ACCESS_CAN_EXECUTE)},
      {QStringLiteral("executableEditable"),
       !isSymlink && g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR &&
           g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_MODE)},
      {QStringLiteral("target"),
       targetText != nullptr ? QString::fromUtf8(targetText) : QString()},
  };
}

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
                  QJsonObject *entry, QString *error,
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
  *entry = adminEntry(path, name, info, cancel);
  g_object_unref(info);
  g_object_unref(file);
  return true;
}

bool deleteAdminTree(GFile *file, const CancelToken &cancel, qint64 *files,
                     qint64 *folders, QString *error, int depth = 0) {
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
                   qint64 *files, qint64 *folders, QString *error, int depth = 0) {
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

Reply adminMkdirResult(AdminSession &session, const QJsonObject &request,
                       const CancelToken &cancel) {
  const QString path =
      requestFieldText(request, QStringLiteral("path"));
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Choose a folder inside the root view"));
  const QString name = QFileInfo(path).fileName();
  if (!validAdminName(name))
    return Reply::fail(QStringLiteral("invalid-name"),
                       QStringLiteral("Choose a folder name"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Not an admin path"));
  if (g_file_query_exists(file, cancel.gio())) {
    g_object_unref(file);
    return Reply::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  }
  GError *gioError = nullptr;
  if (!g_file_make_directory(file, cancel.gio(), &gioError)) {
    g_object_unref(file);
    return Reply::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not create the folder")));
  }
  g_object_unref(file);
  QJsonObject entry;
  if (!adminEntryAt(session, path, &entry, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("entry"), entry}});
}

Reply adminNewFileResult(AdminSession &session, const QJsonObject &request,
                         const CancelToken &cancel) {
  const QString path =
      requestFieldText(request, QStringLiteral("path"));
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Choose a file inside the root view"));
  const QString name = QFileInfo(path).fileName();
  if (!validAdminName(name))
    return Reply::fail(QStringLiteral("invalid-name"),
                       QStringLiteral("Choose a file name"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Not an admin path"));
  if (g_file_query_exists(file, cancel.gio())) {
    g_object_unref(file);
    return Reply::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  }
  GError *gioError = nullptr;
  GFileOutputStream *stream =
      g_file_create(file, G_FILE_CREATE_NONE, cancel.gio(), &gioError);
  if (stream == nullptr) {
    g_object_unref(file);
    return Reply::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not create the file")));
  }
  const bool closed = g_output_stream_close(G_OUTPUT_STREAM(stream), cancel.gio(), &gioError);
  g_object_unref(stream);
  g_object_unref(file);
  if (!closed)
    return Reply::fail(QStringLiteral("failed"),
                       takeGError(&gioError, QStringLiteral("Could not finish creating the file")));
  QJsonObject entry;
  if (!adminEntryAt(session, path, &entry, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("entry"), entry}});
}

Reply adminRenameResult(AdminSession &session, const QJsonObject &request,
                        const CancelToken &cancel) {
  const QString path =
      requestFieldText(request, QStringLiteral("path"));
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return Reply::fail(
        QStringLiteral("refused"),
        QStringLiteral("The root view itself cannot be renamed"));
  const QString name =
      request.value(QStringLiteral("name")).toString().trimmed();
  if (!validAdminName(name))
    return Reply::fail(QStringLiteral("invalid-name"),
                       QStringLiteral("Choose a name without a slash"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  const QString target =
      QFileInfo(path).absolutePath() + QLatin1Char('/') + name;
  if (target == path) {
    QJsonObject entry;
    if (!adminEntryAt(session, path, &entry, &error, cancel))
      return Reply::fail(QStringLiteral("failed"), error);
    return Reply::ok(QJsonObject{{QStringLiteral("entry"), entry}});
  }
  if (adminPathExists(target, cancel))
    return Reply::fail(
        QStringLiteral("exists"),
        QStringLiteral("A file or folder with that name already exists"));
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Not an admin path"));
  GError *gioError = nullptr;
  GFile *renamed = g_file_set_display_name(file, name.toUtf8().constData(),
                                           cancel.gio(), &gioError);
  g_object_unref(file);
  if (renamed == nullptr)
    return Reply::fail(
        QStringLiteral("failed"),
        takeGError(&gioError, QStringLiteral("Could not rename the entry")));
  g_object_unref(renamed);
  QJsonObject entry;
  if (!adminEntryAt(session, target, &entry, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("entry"), entry}});
}

// The x bit of an elevated file. Folders are refused for the same reason the
// local mutation refuses them: clearing x removes traversal access to the
// subtree.
Reply adminSetExecutableResult(AdminSession &session, const QJsonObject &request,
                               const CancelToken &cancel) {
  const QString path = requestFieldText(request, QStringLiteral("path"));
  QString relative;
  if (!adminRelativePath(path, &relative) || relative == QLatin1String("/"))
    return Reply::fail(QStringLiteral("refused"),
                       QStringLiteral("This location cannot be changed"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  GFile *file = adminGFile(path);
  if (file == nullptr)
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Not an admin path"));
  GError *gioError = nullptr;
  GFileInfo *info = g_file_query_info(file, kAdminAttributes, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
                                      cancel.gio(), &gioError);
  if (info == nullptr) {
    g_object_unref(file);
    return Reply::fail(QStringLiteral("unreadable"),
                       takeGError(&gioError,
                                  QStringLiteral("Could not read the permissions")));
  }
  const bool editable = g_file_info_get_file_type(info) == G_FILE_TYPE_REGULAR &&
                        !g_file_info_get_is_symlink(info) &&
                        g_file_info_has_attribute(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  const quint32 mode = g_file_info_get_attribute_uint32(info, G_FILE_ATTRIBUTE_UNIX_MODE);
  g_object_unref(info);
  if (!editable) {
    g_object_unref(file);
    return Reply::fail(QStringLiteral("unsupported"),
                       QStringLiteral("Only regular files with POSIX permissions can be changed"));
  }
  const quint32 next = request.value(QStringLiteral("executable")).toBool()
                           ? (mode | 0111u) : (mode & ~0111u);
  const bool ok = next == mode || g_file_set_attribute_uint32(
      file, G_FILE_ATTRIBUTE_UNIX_MODE, next, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
      cancel.gio(), &gioError);
  g_object_unref(file);
  if (!ok)
    return Reply::fail(QStringLiteral("permission-denied"),
                       takeGError(&gioError, QStringLiteral(
                          "Could not change the executable bit")));
  return Reply::ok(QJsonObject{
      {QStringLiteral("path"), path},
      {QStringLiteral("mode"), double(next)},
      {QStringLiteral("octal"),
       QString::number(next, 8).rightJustified(4, QLatin1Char('0'))},
      {QStringLiteral("permissions"), permissionsFromMode(next)},
      {QStringLiteral("executable"), (next & 0111u) != 0},
  });
}

Reply adminRemoveResult(AdminSession &session, const QJsonObject &request,
                        const CancelToken &cancel) {
  const QJsonArray paths = request.value(QStringLiteral("paths")).toArray();
  if (paths.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Choose at least one entry"));
  OperationProgress progress(session.events, request, QStringLiteral("delete"));
  progress.publish(paths.first().toString(), 0, paths.size());
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);

  QElapsedTimer clock;
  clock.start();
  QJsonArray deleted;
  QJsonArray failed;
  qint64 files = 0;
  qint64 folders = 0;
  const qint64 total = paths.size();
  for (const QJsonValue &value : paths) {
    if (cancel.cancelled())
      break;
    const QString path = requestPathText(value);
    QString relative;
    const bool admin = adminRelativePath(path, &relative);
    if (admin && relative == QLatin1String("/")) {
      failed.append(
          QJsonObject{{QStringLiteral("path"), path},
                      {QStringLiteral("message"),
                       QStringLiteral("This location is protected")}});
      continue;
    }
    if (!admin && (!path.startsWith(QLatin1Char('/')) ||
                   path == QLatin1String("/") || path == QDir::homePath())) {
      failed.append(
          QJsonObject{{QStringLiteral("path"), path},
                      {QStringLiteral("message"),
                       QStringLiteral("This location is protected")}});
      continue;
    }
    GFile *file = mutationGFile(path);
    if (file == nullptr) {
      failed.append(QJsonObject{
          {QStringLiteral("path"), path},
          {QStringLiteral("message"), QStringLiteral("Not an absolute path")}});
      continue;
    }
    qint64 sourceFiles = 0;
    qint64 sourceFolders = 0;
    if (!deleteAdminTree(file, cancel, &sourceFiles, &sourceFolders, &error)) {
      g_object_unref(file);
      if (cancel.cancelled())
        break;
      failed.append(QJsonObject{{QStringLiteral("path"), path},
                                {QStringLiteral("message"), error}});
      continue;
    }
    g_object_unref(file);
    files += sourceFiles;
    folders += sourceFolders;
    deleted.append(path);
    progress.publish(path, deleted.size(), total, 0, 0, files, 0, folders, 0);
  }
  return withNotice(Reply::ok(QJsonObject{
      {QStringLiteral("deleted"), deleted},
      {QStringLiteral("failed"), failed},
      {QStringLiteral("cancelled"), cancel.cancelled()},
      {QStringLiteral("summary"),
       operationSummary(files, folders, 0, clock.elapsed())},
  }), progress.settle());
}

Reply adminCopyResult(AdminSession &session, const QJsonObject &request,
                      const CancelToken &cancel) {
  const QJsonArray sources = request.value(QStringLiteral("sources")).toArray();
  if (sources.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Choose at least one entry"));
  const QString destination =
      requestFieldText(request, QStringLiteral("destination"));
  QString relative;
  // The admin root is the real filesystem root, and pasting into / while
  // browsing as root is legitimate. Only the root itself may not be renamed
  // or deleted (checked by those handlers).
  if (!adminRelativePath(destination, &relative))
    return Reply::fail(
        QStringLiteral("invalid-argument"),
        QStringLiteral("The destination is not in the root view"));
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  GFile *destinationFile = adminGFile(destination);
  GFileInfo *destinationInfo =
      destinationFile != nullptr ? queryAdminFile(destinationFile, true, cancel, &error)
                                 : nullptr;
  if (destinationInfo == nullptr) {
    if (destinationFile != nullptr)
      g_object_unref(destinationFile);
    return Reply::fail(QStringLiteral("not-directory"), error);
  }
  const bool destinationIsDir =
      g_file_info_get_file_type(destinationInfo) == G_FILE_TYPE_DIRECTORY;
  g_object_unref(destinationInfo);
  g_object_unref(destinationFile);
  if (!destinationIsDir)
    return Reply::fail(QStringLiteral("not-directory"),
                       QStringLiteral("The destination is not a folder"));

  const bool cut =
      request.value(QStringLiteral("cut")).toBool() ||
      request.value(QStringLiteral("cmd")).toString() == QLatin1String("move");
  OperationProgress progress(session.events, request,
      cut ? QStringLiteral("move") : QStringLiteral("copy"));
  progress.publish(sources.first().toString(), 0, sources.size());
  QElapsedTimer clock;
  clock.start();
  QJsonArray targets;
  QJsonArray failed;
  QJsonArray skipped;
  qint64 files = 0;
  qint64 folders = 0;
  const qint64 total = sources.size();

  for (const QJsonValue &value : sources) {
    if (cancel.cancelled())
      break;
    const QString source = requestPathText(value);
    QString sourceRelative;
    const bool sourceAdmin = adminRelativePath(source, &sourceRelative);
    if ((sourceAdmin && sourceRelative == QLatin1String("/")) ||
        (!sourceAdmin && !source.startsWith(QLatin1Char('/')))) {
      failed.append(QJsonObject{
          {QStringLiteral("path"), source},
          {QStringLiteral("message"), QStringLiteral("Not an absolute path")}});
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
      failed.append(QJsonObject{
          {QStringLiteral("path"), source},
          {QStringLiteral("message"),
           QStringLiteral("A folder cannot be copied into itself")},
      });
      continue;
    }
    const QString name = QFileInfo(source).fileName();
    if (!validAdminName(name)) {
      failed.append(
          QJsonObject{{QStringLiteral("path"), source},
                      {QStringLiteral("message"),
                       QStringLiteral("Could not choose a target name")}});
      continue;
    }
    const QString target = uniqueAdminTarget(destination, name, !cut, cancel);
    if (target.isEmpty()) {
      failed.append(
          QJsonObject{{QStringLiteral("path"), source},
                      {QStringLiteral("message"),
                       QStringLiteral("Could not choose a target name")}});
      continue;
    }
    GFile *sourceFile = mutationGFile(source);
    GFile *targetFile = adminGFile(target);
    if (sourceFile == nullptr || targetFile == nullptr) {
      if (sourceFile != nullptr)
        g_object_unref(sourceFile);
      if (targetFile != nullptr)
        g_object_unref(targetFile);
      failed.append(
          QJsonObject{{QStringLiteral("path"), source},
                      {QStringLiteral("message"),
                       QStringLiteral("Could not resolve the entry")}});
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
      failed.append(QJsonObject{{QStringLiteral("path"), source},
                                {QStringLiteral("message"), error}});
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
          failed.append(QJsonObject{
              {QStringLiteral("path"), source},
              {QStringLiteral("message"),
               QStringLiteral("Copied, but could not remove the original: %1")
                   .arg(removeError)},
          });
      }
    }
    g_object_unref(sourceFile);
    progress.publish(source, targets.size(), total, 0, 0, files, 0, folders, 0);
  }

  return withNotice(Reply::ok(QJsonObject{
      {QStringLiteral("targets"), targets},
      {QStringLiteral("failed"), failed},
      {QStringLiteral("skipped"), skipped},
      {QStringLiteral("cancelled"), cancel.cancelled()},
      {QStringLiteral("summary"),
       operationSummary(files, folders, 0, clock.elapsed())},
  }), progress.settle());
}

Reply adminListResult(AdminSession &session, const QString &path,
                      bool showHidden, const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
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
    return Reply::fail(QStringLiteral("unreadable"), message);
  }

  QJsonArray entries;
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
      const QJsonObject entry =
          adminEntry(adminChildPath(path, name), name, info, cancel);
      entries.append(entry);
      if (entry.value(QStringLiteral("isDir")).toBool())
        folders++;
      else {
        files++;
        bytes += qint64(entry.value(QStringLiteral("size")).toDouble());
      }
    }
    g_object_unref(info);
  }
  if (gioError != nullptr) {
    const QString message = QString::fromUtf8(gioError->message);
    g_error_free(gioError);
    g_file_enumerator_close(enumerator, nullptr, nullptr);
    g_object_unref(enumerator);
    g_object_unref(file);
    return Reply::fail(QStringLiteral("unreadable"), message);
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
  return Reply::ok(QJsonObject{
      {QStringLiteral("path"), path},
      {QStringLiteral("writable"), writable},
      {QStringLiteral("writableReason"), writableReason},
      {QStringLiteral("writableState"), writableState},
      {QStringLiteral("entries"), entries},
      {QStringLiteral("stats"),
       QJsonObject{
           {QStringLiteral("folders"), folders},
           {QStringLiteral("files"), files},
           {QStringLiteral("bytes"), double(bytes)},
       }},
      {QStringLiteral("freeBytes"), -1.0},
      {QStringLiteral("truncated"), truncated},
      {QStringLiteral("admin"), true},
  });
}

Reply adminStatResult(AdminSession &session, const QString &path,
                      const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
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
    return Reply::fail(QStringLiteral("not-found"), message);
  }
  QString relative;
  adminRelativePath(path, &relative);
  const QString name = relative == QLatin1String("/")
                           ? QStringLiteral("/")
                           : QFileInfo(path).fileName();
  QJsonObject result = adminEntry(path, name, info, cancel);
  g_object_unref(info);
  g_object_unref(file);
  result.insert(QStringLiteral("parent"), path == adminVirtualRoot()
                                              ? adminVirtualRoot()
                                              : QFileInfo(path).absolutePath());
  return Reply::ok(result);
}

Reply adminCapabilitiesResult(AdminSession &session, const QString &path,
                              const CancelToken &cancel) {
  // Capabilities are probed, not inferred from the path: mount
  // first, then read the entry and its filesystem readonly flag,
  // and ask the parent for rename/remove. A read-only mount
  // denies creation even if the entry reports itself writable.
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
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
    return Reply::fail(QStringLiteral("not-found"), message);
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
  QJsonObject result{
      {QStringLiteral("path"), path},
      {QStringLiteral("isDir"), isDir},
      {QStringLiteral("readable"), readable},
      {QStringLiteral("traversable"), readable},
      {QStringLiteral("create"), ownWritable},
      {QStringLiteral("createState"), own.state},
      {QStringLiteral("createReason"), ownReason},
      {QStringLiteral("rename"), parentWritable},
      {QStringLiteral("renameState"), parentState},
      {QStringLiteral("renameReason"), parentReason},
      {QStringLiteral("remove"), parentWritable},
      {QStringLiteral("removeState"), parentState},
      {QStringLiteral("removeReason"), parentReason},
      {QStringLiteral("writable"), entryWritable},
  };
  g_object_unref(info);
  g_object_unref(file);
  return cancel.cancelled()
             ? Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The read was cancelled"))
             : Reply::ok(result);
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

struct AdminUsage {
  qint64 bytes = 0;
  int files = 0;
  int folders = 0;
  int visited = 0;
  bool truncated = false;
};

void walkAdminUsage(AdminSession &session, const QString &path,
                    AdminUsage &usage, const CancelToken &cancel,
                    int depth = 0) {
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

Reply adminUsageResult(AdminSession &session, const QString &path,
                       const CancelToken &cancel) {
  QString error;
  if (!ensureAdminMounted(session, &error, cancel))
    return Reply::fail(QStringLiteral("mount-failed"), error);
  AdminUsage usage;
  walkAdminUsage(session, path, usage, cancel);
  return Reply::ok(QJsonObject{
      {QStringLiteral("path"), path},
      {QStringLiteral("bytes"), double(usage.bytes)},
      {QStringLiteral("files"), usage.files},
      {QStringLiteral("folders"), usage.folders},
      {QStringLiteral("truncated"), usage.truncated},
  });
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

#endif // HAVE_GIO

} // namespace

struct DeviceService::Impl {
  EventSink events;
#ifdef HAVE_GIO
  AdminSession admin;
  QObject monitorContext;
  GVolumeMonitor *monitor = nullptr;

  static void deviceChanged(gpointer data) {
    auto *impl = static_cast<Impl *>(data);
    if (impl->events)
      impl->events(QJsonObject{
          {QStringLiteral("event"), QStringLiteral("devicesChanged")}});
  }

  explicit Impl(EventSink sink) : events(std::move(sink)) {
    admin.events = events;
  }

  GVolumeMonitor *volumeMonitor() {
    if (monitor != nullptr)
      return monitor;
    // GIO can activate several session services synchronously. Initialize
    // on the monitor's owning thread only when inventory needs GVfs.
    monitor = g_volume_monitor_get();
    g_signal_connect(monitor, "mount-added", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "mount-changed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "mount-removed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-added", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-changed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-removed", G_CALLBACK(deviceChanged),
                     this);
    g_signal_connect(monitor, "drive-connected", G_CALLBACK(deviceChanged),
                     this);
    g_signal_connect(monitor, "drive-disconnected", G_CALLBACK(deviceChanged),
                     this);
    return monitor;
  }

  ~Impl() {
    if (monitor != nullptr) {
      g_signal_handlers_disconnect_by_data(monitor, this);
      g_object_unref(monitor);
    }
  }
#else
  explicit Impl(EventSink sink) : events(std::move(sink)) {}
#endif
};

DeviceService::DeviceService(EventSink events)
    : _impl(std::make_unique<Impl>(std::move(events))) {}

DeviceService::~DeviceService() = default;

bool DeviceService::isAdminPath(const QString &path) {
#ifdef HAVE_GIO
  QString relative;
  return adminRelativePath(path, &relative);
#else
  Q_UNUSED(path)
  return false;
#endif
}

bool DeviceService::usesAdminSession(const QString &command,
                                     const QJsonObject &request) {
  if (command == QLatin1String("list") || command == QLatin1String("stat") ||
      command == QLatin1String("capabilities") ||
      command == QLatin1String("usage") || command == QLatin1String("open") ||
      command == QLatin1String("mkdir") || command == QLatin1String("newFile") ||
      command == QLatin1String("rename") || command == QLatin1String("setExecutable"))
    return isAdminPath(requestFieldText(request, QStringLiteral("path")));
  if (command == QLatin1String("search"))
    return isAdminPath(requestFieldText(request, QStringLiteral("root")));

  const bool transfer = command == QLatin1String("copy") || command == QLatin1String("move");
  if (!transfer && command != QLatin1String("delete"))
    return false;
  if (transfer && isAdminPath(requestFieldText(request, QStringLiteral("destination"))))
    return true;
  const auto entries = request.value(transfer ? QStringLiteral("sources") : QStringLiteral("paths")).toArray();
  for (const QJsonValue &value : entries) {
    if (isAdminPath(requestPathText(value)))
      return true;
  }
  return false;
}

static QJsonArray standardPlaces(const CancelToken &cancel) {
  QJsonArray places;
  QSet<QString> seen;

  const auto addPlace = [&](const QString &label, const QString &raw,
                            const QString &icon) {
    if (cancel.cancelled() || raw.isEmpty())
      return;
    const QString path = QDir::cleanPath(raw);
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')) ||
        seen.contains(path))
      return;
    if (!QFileInfo(path).isDir())
      return;
    seen.insert(path);
    places.append(QJsonObject{
        {QStringLiteral("label"), label},
        {QStringLiteral("path"), path},
        {QStringLiteral("icon"), icon},
    });
  };

  addPlace(QStringLiteral("Home"),
           QStandardPaths::writableLocation(QStandardPaths::HomeLocation),
           QStringLiteral("home"));
  addPlace(QStringLiteral("Desktop"),
           QStandardPaths::writableLocation(QStandardPaths::DesktopLocation),
           QStringLiteral("monitor"));
  addPlace(QStringLiteral("Documents"),
           QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation),
           QStringLiteral("file"));
  addPlace(QStringLiteral("Downloads"),
           QStandardPaths::writableLocation(QStandardPaths::DownloadLocation),
           QStringLiteral("download"));
  addPlace(QStringLiteral("Pictures"),
           QStandardPaths::writableLocation(QStandardPaths::PicturesLocation),
           QStringLiteral("image"));
  addPlace(QStringLiteral("Music"),
           QStandardPaths::writableLocation(QStandardPaths::MusicLocation),
           QStringLiteral("eighth-note"));
  addPlace(QStringLiteral("Videos"),
           QStandardPaths::writableLocation(QStandardPaths::MoviesLocation),
           QStringLiteral("clapperboard"));

  return places;
}

Reply DeviceService::locations(const CancelToken &cancel, const TrashProbe &trashHasEntries) {
  QJsonObject result{{QStringLiteral("places"), standardPlaces(cancel)}};
  if (trashHasEntries)
    result.insert(QStringLiteral("trashEmpty"), !trashHasEntries());
  return Reply::ok(result);
}

Reply DeviceService::networks(const CancelToken &cancel) {
#ifdef HAVE_GIO
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The network inventory was cancelled"));
  const NetworkSnapshot snapshot = onMonitorThread(
      [this] { return networkSnapshot(_impl->volumeMonitor()); },
      &_impl->monitorContext);
  QJsonArray schemes;
  for (const QString &scheme : snapshot.schemes)
    schemes.append(scheme);
  return Reply::ok(QJsonObject{
      {QStringLiteral("available"), snapshot.available},
      {QStringLiteral("schemes"), schemes},
      {QStringLiteral("connected"), snapshot.connected},
      {QStringLiteral("discovered"), snapshot.discovered},
  });
#else
  Q_UNUSED(cancel)
  return Reply::ok(QJsonObject{
      {QStringLiteral("available"), false},
      {QStringLiteral("schemes"), QJsonArray()},
      {QStringLiteral("connected"), QJsonArray()},
      {QStringLiteral("discovered"), QJsonArray()},
  });
#endif
}

Reply DeviceService::diagnostics(const CancelToken &cancel)
{
  QStringList schemes;
  bool available = false;
#ifdef HAVE_GIO
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The diagnostics read was cancelled"));
  const NetworkSnapshot snapshot = onMonitorThread(
      [this] { return networkSnapshot(_impl->volumeMonitor()); },
      &_impl->monitorContext);
  available = snapshot.available;
  schemes = snapshot.schemes;
#else
  Q_UNUSED(cancel)
#endif

  // "degraded" is the third state: something answered, but not with the
  // backends this build expects. A GVfs with only MTP or AFC loaded has a
  // working daemon but no conventional network transport.
  const bool transport = schemes.contains(QStringLiteral("sftp"))
      || schemes.contains(QStringLiteral("smb"))
      || schemes.contains(QStringLiteral("ftp"))
      || schemes.contains(QStringLiteral("dav"))
      || schemes.contains(QStringLiteral("davs"))
      || schemes.contains(QStringLiteral("webdav"))
      || schemes.contains(QStringLiteral("nfs"))
      || schemes.contains(QStringLiteral("afp"));

  const auto check = [](const QString &id, const QString &category,
                        const QString &description, bool optional) {
      Diagnostics::Check row;
      row.id = id;
      row.category = category;
      row.description = description;
      row.optional = optional;
      return row;
  };

  Diagnostics::Check gvfs = check(QStringLiteral("gvfs"), QStringLiteral("filesystem"),
                                  QStringLiteral("Remote filesystems"), false);
  if (!available) {
      gvfs.version = QString();
      gvfs.state = QStringLiteral("missing");
      gvfs.cause = QStringLiteral("missing-dependency");
      gvfs.message = QStringLiteral("Remote filesystem support is unavailable.");
      gvfs.details = {QStringLiteral("The GVfs volume monitor did not answer.")};
      gvfs.impact = QStringLiteral(
          "SFTP, SMB, NFS and other remote locations cannot be opened.");
      gvfs.resolution = QStringLiteral("Install gvfs and restart the session.");
  } else if (transport) {
      gvfs.state = QStringLiteral("healthy");
      gvfs.message = QStringLiteral("Remote filesystem support available.");
      gvfs.details = {QStringLiteral("Protocols: %1").arg(schemes.join(QStringLiteral(", ")))};
  } else {
      gvfs.state = QStringLiteral("degraded");
      gvfs.cause = QStringLiteral("partial");
      gvfs.message = QStringLiteral("GVfs is running without a network transport.");
      gvfs.details = {schemes.isEmpty()
              ? QStringLiteral("No GVfs schemes were reported.")
              : QStringLiteral("Protocols: %1").arg(schemes.join(QStringLiteral(", ")))};
      gvfs.impact = QStringLiteral(
          "Network locations cannot be opened; portable devices may still work.");
      gvfs.resolution = QStringLiteral(
          "Install the GVfs backend for the protocols you need (gvfs-smb, gvfs-nfs, gvfs-afc).");
  }

  const bool mtp = schemes.contains(QStringLiteral("mtp"));
  Diagnostics::Check mtpRow = check(QStringLiteral("gvfs-mtp"), QStringLiteral("filesystem"),
                                    QStringLiteral("MTP and PTP · Portable devices"), true);
  if (!available) {
      mtpRow.state = QStringLiteral("blocked");
      mtpRow.cause = QStringLiteral("dependency");
      mtpRow.message = QStringLiteral("MTP support was not checked because GVfs is unavailable.");
      mtpRow.details = {QStringLiteral("Requires gvfs.")};
      mtpRow.impact = QStringLiteral("Portable devices cannot be browsed.");
      mtpRow.resolution = QStringLiteral("Install gvfs and restart the session.");
  } else if (mtp) {
      mtpRow.state = QStringLiteral("healthy");
      mtpRow.message = QStringLiteral("Portable device backend available.");
      mtpRow.details = {QStringLiteral("MTP and PTP devices can be browsed.")};
  } else {
      mtpRow.state = QStringLiteral("missing");
      mtpRow.cause = QStringLiteral("missing-dependency");
      mtpRow.message = QStringLiteral("The MTP backend is not loaded.");
      mtpRow.details = {QStringLiteral(
          "The gvfs-mtp package is missing or its daemon did not start.")};
      mtpRow.impact = QStringLiteral("Android phones and PTP cameras do not appear in Devices.");
      mtpRow.resolution = QStringLiteral("Install gvfs-mtp and reconnect the device.");
  }

  Diagnostics::Check glib = check(QStringLiteral("glib"), QStringLiteral("filesystem"),
                                  QStringLiteral("Desktop integration"), false);
#ifdef HAVE_GIO
  glib.state = QStringLiteral("healthy");
  glib.version = QStringLiteral("%1.%2.%3")
                     .arg(glib_major_version)
                     .arg(glib_minor_version)
                     .arg(glib_micro_version);
  glib.message = QStringLiteral("Desktop entries and application launching available.");
  glib.details = {QStringLiteral("The Open with menu and application picker use GIO.")};
#else
  glib.state = QStringLiteral("missing");
  glib.cause = QStringLiteral("missing-dependency");
  glib.message = QStringLiteral("GIO is unavailable in this build.");
  glib.details = {QStringLiteral("The Open with menu and application launching are disabled.")};
  glib.impact = QStringLiteral("Files cannot be opened with desktop applications.");
  glib.resolution = QStringLiteral("Install glib2 and rebuild the File Manager.");
#endif

  const bool images = ThumbnailService::available(false, cancel);
  const bool videos = ThumbnailService::available(true, cancel);

  Diagnostics::Check mediaInfo = check(QStringLiteral("mediainfo"), QStringLiteral("media"),
                                       QStringLiteral("Audio and video metadata"), true);
  if (vb::mediainfo::available()) {
      mediaInfo.state = QStringLiteral("healthy");
      mediaInfo.message = QStringLiteral("MediaInfoLib loaded successfully.");
      mediaInfo.details = {QStringLiteral("Audio and video metadata is read in-process.")};
  } else {
      mediaInfo.state = QStringLiteral("missing");
      mediaInfo.cause = QStringLiteral("missing-dependency");
      mediaInfo.message = QStringLiteral("MediaInfoLib is unavailable.");
      mediaInfo.details = {QStringLiteral("The File Manager was built without MediaInfoLib.")};
      mediaInfo.impact = QStringLiteral("Audio and video details are omitted from the preview.");
      mediaInfo.resolution = QStringLiteral("Install libmediainfo and rebuild the File Manager.");
  }

  Diagnostics::Check vips = check(QStringLiteral("libvips"), QStringLiteral("media"),
                                  QStringLiteral("Image thumbnails"), true);
  if (images) {
      vips.state = QStringLiteral("healthy");
      vips.message = QStringLiteral("Image thumbnail backend available.");
      vips.details = {QStringLiteral("Image previews and thumbnails are decoded out of process.")};
  } else {
      vips.state = QStringLiteral("missing");
      vips.cause = QStringLiteral("missing-dependency");
      vips.message = QStringLiteral("The image thumbnail backend is unavailable.");
      vips.details = {QStringLiteral("libvips was not found at runtime.")};
      vips.impact = QStringLiteral("Images show generic icons instead of thumbnails.");
      vips.resolution = QStringLiteral("Install libvips.");
  }

  Diagnostics::Check mediaThumbs = check(QStringLiteral("libffmpegthumbnailer"),
                                         QStringLiteral("media"),
                                         QStringLiteral("Video thumbnails and audio cover art"), true);
  if (videos) {
      mediaThumbs.state = QStringLiteral("healthy");
      mediaThumbs.message = QStringLiteral("Media thumbnail backend available.");
      mediaThumbs.details = {QStringLiteral(
          "Video thumbnails and audio cover art are decoded out of process.")};
  } else {
      mediaThumbs.state = QStringLiteral("missing");
      mediaThumbs.cause = QStringLiteral("missing-dependency");
      mediaThumbs.message = QStringLiteral("The media thumbnail backend is unavailable.");
      mediaThumbs.details = {QStringLiteral("libffmpegthumbnailer was not found at runtime.")};
      mediaThumbs.impact = QStringLiteral(
          "Videos show generic icons and audio cover art is unavailable.");
      mediaThumbs.resolution = QStringLiteral("Install ffmpegthumbnailer.");
  }

  QJsonArray checks{
      gvfs.json(),      mtpRow.json(),    glib.json(),      mediaInfo.json(),
      vips.json(),      mediaThumbs.json(), ArchiveService::diagnostic(),
      ArchiveService::xzDiagnostic(), ArchiveService::zipDiagnostic(),
  };
  // Printing is an optional runtime capability. These rows distinguish a
  // missing client library, an unreachable server and a queue set with no
  // default printer; the application remains usable without any of them.
  const QJsonArray cupsRows = CupsService::diagnostic();
  for (const QJsonValue &entry : cupsRows)
      checks.append(entry);

  // Groups are defined here, beside the checks that carry their category, so
  // the card never hardcodes a section. A group with no rows is still
  // returned: that is what the summary counts say.
  const auto group = [&checks](const QString &id, const QString &title) {
      QJsonArray members;
      for (const QJsonValue &entry : checks) {
          if (entry.toObject().value(QStringLiteral("category")).toString() == id)
              members.append(entry);
      }
      return QJsonObject{{QStringLiteral("id"), id},
                         {QStringLiteral("title"), title},
                         {QStringLiteral("checks"), members}};
  };
  const QJsonArray groups{
      group(QStringLiteral("printing"), QStringLiteral("Printing")),
      group(QStringLiteral("filesystem"), QStringLiteral("Filesystem & Devices")),
      group(QStringLiteral("media"), QStringLiteral("Media")),
      group(QStringLiteral("archives"), QStringLiteral("Archives")),
  };

  QJsonObject counts{{QStringLiteral("healthy"), 0},
                     {QStringLiteral("degraded"), 0},
                     {QStringLiteral("missing"), 0},
                     {QStringLiteral("blocked"), 0}};
  int requiredFailures = 0;
  int optionalFailures = 0;
  for (const QJsonValue &entry : checks) {
      const QJsonObject row = entry.toObject();
      const QString state = row.value(QStringLiteral("state")).toString();
      counts[state] = counts.value(state).toInt() + 1;
      if (state == QLatin1String("healthy"))
          continue;
      if (row.value(QStringLiteral("optional")).toBool())
          ++optionalFailures;
      else
          ++requiredFailures;
  }
  // Required capabilities decide whether the application itself is degraded;
  // an unavailable optional feature only makes it partially operational. The
  // frontend renders this summary, it never recomputes it.
  const QString overall = requiredFailures > 0 ? QStringLiteral("degraded")
      : optionalFailures > 0 ? QStringLiteral("partial")
                             : QStringLiteral("healthy");

  return Reply::ok(QJsonObject{
      {QStringLiteral("daemons"), checks},
      {QStringLiteral("groups"), groups},
      {QStringLiteral("summary"),
       QJsonObject{{QStringLiteral("state"), overall},
                   {QStringLiteral("total"), int(checks.size())},
                   {QStringLiteral("counts"), counts},
                   {QStringLiteral("requiredFailures"), requiredFailures},
                   {QStringLiteral("optionalFailures"), optionalFailures}}},
  });
}

Reply DeviceService::places(const CancelToken &cancel, const TrashProbe &trashHasEntries)
{
  QJsonArray devices;

  // One inventory feeds both sections. In particular, the removable bit and
  // the filesystem label of a mounted USB volume come from lsblk as well as
  // the unmounted row, so mounting does not reclassify it as a fixed disk.
  QHash<QString, BlockInfo> blockInfo;
  const QJsonArray unmounted = unmountedDevices(cancel, &blockInfo);

  // Root is a real device row, not a synthetic place. It carries the same
  // free/total usage as every other mounted volume and stays first. Its
  // visible name is the filesystem/partition label, never the old hardcoded
  // "System" placeholder.
  const QStorageInfo systemStorage(QStringLiteral("/"));
  if (systemStorage.isValid() && systemStorage.isReady()) {
    const QString devicePath = QString::fromLocal8Bit(systemStorage.device());
    const BlockInfo rootInfo = blockInfo.value(canonicalBlockPath(devicePath));
    const QString rootLabel = !rootInfo.label.isEmpty()
                                  ? rootInfo.label
                                  : QStringLiteral("File System");
    devices.append(QJsonObject{
        {QStringLiteral("label"), rootLabel},
        {QStringLiteral("path"), QStringLiteral("/")},
        {QStringLiteral("mountPath"), QStringLiteral("/")},
        {QStringLiteral("icon"), QStringLiteral("hard-drive")},
        {QStringLiteral("device"),
         devicePath.isEmpty() ? QStringLiteral("system:/") : devicePath},
        {QStringLiteral("id"), QStringLiteral("system:/")},
        {QStringLiteral("fstype"),
         QString::fromLatin1(systemStorage.fileSystemType())},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("removable"), false},
        {QStringLiteral("system"), true},
        {QStringLiteral("freeBytes"), double(systemStorage.bytesAvailable())},
        {QStringLiteral("totalBytes"), double(systemStorage.bytesTotal())},
        {QStringLiteral("sizeBytes"), double(systemStorage.bytesTotal())},
    });
  }

  QSet<QString> mountedDevices;
  // Read mount names before probing capacity. QStorageInfo::mountedVolumes
  // calls statfs on every mount, so an unavailable kernel share can hold
  // inventory and shutdown inside the kernel.
  const std::unique_ptr<FILE, decltype(&endmntent)>
      mountTable(setmntent("/proc/self/mounts", "r"), endmntent);
  QByteArray mountBuffer(64 * 1024, Qt::Uninitialized);
  mntent entry;
  while (mountTable && !cancel.cancelled()
         && getmntent_r(mountTable.get(), &entry, mountBuffer.data(), mountBuffer.size())) {
    const QString mount = QDir::cleanPath(QFile::decodeName(entry.mnt_dir));
    const QByteArray type(entry.mnt_type);
    if (mount.isEmpty() || systemMount(mount, type))
      continue;
    const bool network = networkFilesystem(type);
    const QStorageInfo storage = network ? QStorageInfo() : QStorageInfo(mount);
    if (!network && (!storage.isValid() || !storage.isReady() || storage.rootPath() != mount))
      continue;
    const QString devicePath = QString::fromLocal8Bit(entry.mnt_fsname);
    const QString blockKey = canonicalBlockPath(devicePath);
    const bool knownBlock = blockInfo.contains(blockKey);
    const BlockInfo info = blockInfo.value(blockKey);
    QString label = info.label;
    if (label.isEmpty() && !network)
      label = storage.displayName().trimmed();
    if (label.isEmpty())
      label = QFileInfo(mount).fileName().replace(QLatin1Char('_'),
                                                  QLatin1Char(' '));
    if (label.isEmpty())
      label = devicePath;
    if (!devicePath.isEmpty())
      mountedDevices.insert(blockKey);
    QJsonObject device;
    device.insert(QStringLiteral("label"), label);
    device.insert(QStringLiteral("path"), mount);
    device.insert(QStringLiteral("mountPath"), mount);
    device.insert(QStringLiteral("icon"), QStringLiteral("hard-drive"));
    device.insert(QStringLiteral("device"), devicePath);
    device.insert(QStringLiteral("id"),
                  knownBlock && !info.uuid.isEmpty()       ? info.uuid
                  : knownBlock && !info.partUuid.isEmpty() ? info.partUuid
                  : !blockKey.isEmpty()                    ? blockKey
                                                           : devicePath);
    device.insert(QStringLiteral("fstype"), QString::fromLatin1(type));
    device.insert(QStringLiteral("mounted"), true);
    // The block device itself is the only authority. An internal SATA or
    // NVMe volume can be mounted under /run/media by a user or a helper; a
    // path under that directory is not evidence that the disk is
    // removable, and treating it as such moved fixed disks into Removable
    // media as soon as they were mounted.
    device.insert(QStringLiteral("removable"),
                  knownBlock ? info.removable
                             : removableBlockDevice(devicePath));
    device.insert(QStringLiteral("freeBytes"),
                  network ? -1.0 : double(storage.bytesAvailable()));
    device.insert(QStringLiteral("totalBytes"), network ? -1.0 : double(storage.bytesTotal()));
    device.insert(QStringLiteral("sizeBytes"), network ? -1.0 : double(storage.bytesTotal()));
    devices.append(device);
  }

  for (const QJsonValue &value : unmounted) {
    const QJsonObject device = value.toObject();
    const QString path = device.value(QStringLiteral("device")).toString();
    if (path.isEmpty() || mountedDevices.contains(canonicalBlockPath(path)))
      continue;
    devices.append(device);
  }

#ifdef HAVE_GIO
  QSet<QString> gvfsUris;
  QJsonArray gvfs;
  if (!cancel.cancelled()) {
    gvfs = onMonitorThread(
        [this] { return volumeSnapshot(_impl->volumeMonitor()); },
        &_impl->monitorContext);
  }
  for (const QJsonValue &value : gvfsDevices(std::move(gvfs), cancel)) {
    const QJsonObject device = value.toObject();
    const QString uri = device.value(QStringLiteral("device")).toString();
    if (uri.isEmpty() || gvfsUris.contains(uri))
      continue;
    gvfsUris.insert(uri);
    devices.append(device);
  }
#endif

  QJsonObject result{
      {QStringLiteral("places"), standardPlaces(cancel)},
      {QStringLiteral("devices"), devices},
  };
  if (trashHasEntries)
    result.insert(QStringLiteral("trashEmpty"), !trashHasEntries());
  return Reply::ok(result);
}

// The drive Properties popup is fed from the same native sources that build
// the sidebar row: lsblk for the partition map, sysfs for hardware facts, and
// QStorageInfo for live usage. Nothing here is guessed from the mount path.
Reply DeviceService::deviceInfo(const QJsonObject &request,
                                const CancelToken &cancel) {
  const QString requested =
      request.value(QStringLiteral("device")).toString().trimmed();
  const QString mountHint =
      request.value(QStringLiteral("path")).toString().trimmed();
  if (requested.isEmpty() && mountHint.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A drive is required"));

  // Every line goes through add, which drops empty values, so a
  // fact its source could not provide omits the row instead of
  // showing a guessed placeholder.
  QJsonArray lines;
  const auto add = [&lines](const QString &label, const QString &value) {
    const QString text = value.trimmed();
    if (!text.isEmpty())
      lines.append(QJsonObject{{"label", label}, {"value", text}});
  };
  const auto yesNo = [](bool value) {
    return value ? QStringLiteral("Yes") : QStringLiteral("No");
  };
  const auto bytesText = [](qint64 bytes) {
    return QLocale().formattedDataSize(bytes, 2,
                                       QLocale::DataSizeTraditionalFormat);
  };
  const auto readSys = [](const QString &path) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
      return QString();
    return QString::fromUtf8(file.readAll()).trimmed();
  };

  QString title = QFileInfo(mountHint).fileName();
  QString mountPath = mountHint;

  if (requested.contains(QStringLiteral("://"))) {
    // GVfs volumes (phones, MTP, network shares) have no block node. Keep
    // the popup honest about what the backend actually knows.
    add(QStringLiteral("Type"), QStringLiteral("Portable or network volume"));
    add(QStringLiteral("Address"), requested);
    add(QStringLiteral("Mounted at"), mountPath);
  } else {
    const QString canonical = canonicalBlockPath(requested);
    const QString nodePath = canonical.isEmpty() ? requested : canonical;
    const QString name = QFileInfo(nodePath).fileName();
    if (name.isEmpty())
      return Reply::fail(QStringLiteral("invalid-argument"),
                         QStringLiteral("A drive is required"));
    const QString sys = QStringLiteral("/sys/class/block/") + name;

    const QString lsblk = toolPath(QStringLiteral("lsblk"));
    QJsonObject node;
    if (!lsblk.isEmpty()) {
      QString output;
      QString error;
      if (!runTool(lsblk,
                   {QStringLiteral("--json"), QStringLiteral("--bytes"),
                    QStringLiteral("-o"),
                    QStringLiteral("NAME,PATH,TYPE,FSTYPE,LABEL,PARTLABEL,SIZE,"
                                   "MOUNTPOINTS,RM,HOTPLUG,TRAN,MODEL,VENDOR,"
                                   "SERIAL,REV,ROTA,RO,PHY-SEC,LOG-SEC,STATE,"
                                   "UUID,PARTUUID")},
                   5000, &output, &error, &cancel))
        return Reply::fail(QStringLiteral("failed"), error);
      const QJsonDocument document = QJsonDocument::fromJson(output.toUtf8());
      const auto findNode = [&](const QJsonArray &nodes,
                                const auto &self) -> QJsonObject {
        for (const QJsonValue &value : nodes) {
          const QJsonObject candidate = value.toObject();
          const QString path =
              candidate.value(QStringLiteral("path")).toString();
          if (path == requested || path == nodePath ||
              candidate.value(QStringLiteral("name")).toString() == name)
            return candidate;
          const QJsonObject child =
              self(candidate.value(QStringLiteral("children")).toArray(), self);
          if (!child.isEmpty())
            return child;
        }
        return {};
      };
      node = findNode(
          document.object().value(QStringLiteral("blockdevices")).toArray(),
          findNode);
    }

    const QString model =
        node.value(QStringLiteral("model")).toString().trimmed();
    const QString vendor =
        node.value(QStringLiteral("vendor")).toString().trimmed();
    const QString label =
        node.value(QStringLiteral("label")).toString().trimmed();
    title = label.isEmpty() ? (model.isEmpty() ? name : model) : label;
    const QString type = node.value(QStringLiteral("type")).toString();
    add(QStringLiteral("Type"),
        type == QLatin1String("part")    ? QStringLiteral("Partition")
        : type == QLatin1String("crypt") ? QStringLiteral("Encrypted volume")
        : type == QLatin1String("disk")  ? QStringLiteral("Disk")
                                         : type);
    add(QStringLiteral("Device"), nodePath);
    if (!vendor.isEmpty() || !model.isEmpty())
      add(QStringLiteral("Model"),
          (vendor + QLatin1Char(' ') + model).trimmed());
    add(QStringLiteral("Serial"),
        node.value(QStringLiteral("serial")).toString());
    add(QStringLiteral("Revision"),
        node.value(QStringLiteral("rev")).toString());
    add(QStringLiteral("Connection"),
        node.value(QStringLiteral("tran")).toString());
    add(QStringLiteral("State"),
        node.value(QStringLiteral("state")).toString());
    add(QStringLiteral("Removable"),
        yesNo(node.value(QStringLiteral("rm")).toBool() ||
              node.value(QStringLiteral("hotplug")).toBool()));
    add(QStringLiteral("Hot-pluggable"),
        yesNo(node.value(QStringLiteral("hotplug")).toBool()));
    add(QStringLiteral("Rotational"),
        yesNo(node.value(QStringLiteral("rota")).toBool()));
    add(QStringLiteral("Read-only"),
        yesNo(node.value(QStringLiteral("ro")).toBool() ||
              readSys(sys + QStringLiteral("/ro")) == QLatin1String("1")));
    const double sizeBytes = node.value(QStringLiteral("size")).toDouble();
    if (sizeBytes > 0)
      add(QStringLiteral("Size"), bytesText(qint64(sizeBytes)));
    add(QStringLiteral("Filesystem"),
        node.value(QStringLiteral("fstype")).toString());
    add(QStringLiteral("Label"), label);
    add(QStringLiteral("Partition label"),
        node.value(QStringLiteral("partlabel")).toString());
    add(QStringLiteral("UUID"), node.value(QStringLiteral("uuid")).toString());
    add(QStringLiteral("Partition UUID"),
        node.value(QStringLiteral("partuuid")).toString());
    const int logical = node.value(QStringLiteral("log-sec")).toInt();
    const int physical = node.value(QStringLiteral("phy-sec")).toInt();
    if (logical > 0)
      add(QStringLiteral("Logical sector"), QString::number(logical) + " B");
    if (physical > 0)
      add(QStringLiteral("Physical sector"), QString::number(physical) + " B");
    for (const QJsonValue &value :
         node.value(QStringLiteral("mountpoints")).toArray()) {
      const QString candidate = value.toString();
      if (candidate.startsWith(QLatin1Char('/'))) {
        mountPath = candidate;
        break;
      }
    }
    add(QStringLiteral("Mounted at"), mountPath);
    add(QStringLiteral("Sysfs"), sys);
  }

  // Live usage comes from the mount itself, and mount options
  // are read back with findmnt for that target.
  const QStorageInfo storage(mountPath);
  if (!mountPath.isEmpty() && storage.isValid() && storage.isReady()) {
    add(QStringLiteral("Total size"), bytesText(storage.bytesTotal()));
    add(QStringLiteral("Free space"), bytesText(storage.bytesAvailable()));
    const QString findmnt = toolPath(QStringLiteral("findmnt"));
    if (!findmnt.isEmpty()) {
      QString output;
      QString error;
      if (runTool(findmnt,
                  {QStringLiteral("-n"), QStringLiteral("-o"),
                   QStringLiteral("OPTIONS"), QStringLiteral("--target"),
                   mountPath},
                  3000, &output, &error, &cancel))
        add(QStringLiteral("Mount options"),
            output.split(QLatin1Char('\n')).value(0));
    }
  }

  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The drive probe was cancelled"));
  return Reply::ok(QJsonObject{
      {QStringLiteral("title"), title.isEmpty() ? requested : title},
      {QStringLiteral("device"), requested},
      {QStringLiteral("lines"), lines},
  });
}

Reply DeviceService::mount(const QJsonObject &request,
                           const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A device is required"));
#ifdef HAVE_GIO
  if (device.startsWith(QLatin1String("admin://"))) {
    QString error;
    if (!ensureAdminMounted(_impl->admin, &error, cancel))
      return Reply::fail(QStringLiteral("mount-failed"), error);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("path"), adminVirtualRoot()},
        {QStringLiteral("mountPath"), adminVirtualRoot()},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("gvfs"), true},
        {QStringLiteral("admin"), true},
    });
  }
#endif
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    const QString gio = toolPath(QStringLiteral("gio"));
    if (gio.isEmpty())
      return Reply::fail(QStringLiteral("unavailable"),
                         QStringLiteral("gvfs is not installed"));
    QString output;
    QString error;
    if (!runTool(gio, {QStringLiteral("mount"), device}, 180000, &output,
                 &error, &cancel)) {
      const QString message = error.isEmpty() ? output : error;
      return Reply::fail(QStringLiteral("mount-failed"),
                         message.isEmpty()
                             ? QStringLiteral("Could not mount %1").arg(device)
                             : message);
    }
    QString mountPath;
#ifdef HAVE_GIO
    // The backend announces the mount before gvfsd-fuse has registered
    // the path. Wait for it instead of handing the UI an empty root and
    // a misleading "needs GVfs admin support" notice.
    for (int attempt = 0; attempt < 25 && mountPath.isEmpty(); ++attempt) {
      if (cancel.cancelled())
        break;
      mountPath = gvfsMountPathForUri(device);
      if (mountPath.isEmpty())
        QThread::msleep(80);
    }
#endif
    if (mountPath.isEmpty())
      return Reply::fail(
          QStringLiteral("mount-failed"),
          QStringLiteral("Mounted, but the GVfs mount path is unavailable"));
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("path"), mountPath},
        {QStringLiteral("mountPath"), mountPath},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (!device.startsWith(QLatin1String("/dev/")))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const QString udisks = toolPath(QStringLiteral("udisksctl"));
  if (udisks.isEmpty())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("udisksctl is not installed"));

  QString output;
  QString error;
  if (!runTool(udisks, {QStringLiteral("mount"), QStringLiteral("-b"), device},
               180000, &output, &error, &cancel)) {
    const QString message = error.isEmpty() ? output : error;
    return Reply::fail(QStringLiteral("mount-failed"),
                       message.isEmpty()
                           ? QStringLiteral("Could not mount %1").arg(device)
                           : message);
  }
  QString mountPath = mountPointForDevice(device);
  if (mountPath.isEmpty()) {
    const int at = output.lastIndexOf(QStringLiteral(" at "));
    if (at >= 0)
      mountPath = output.mid(at + 4).trimmed();
  }
  if (mountPath.isEmpty())
    return Reply::fail(
        QStringLiteral("mount-failed"),
        QStringLiteral("Mounted, but the mount point could not be found"));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("path"), mountPath},
      {QStringLiteral("mountPath"), mountPath},
      {QStringLiteral("mounted"), true},
  });
}

Reply DeviceService::unlock(const QJsonObject &request,
                            const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  QString secret = request.value(QStringLiteral("secret")).toString();
  if (!device.startsWith(QLatin1String("/dev/")) ||
      device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  if (secret.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A passphrase is required"));
  const QString udisks = toolPath(QStringLiteral("udisksctl"));
  if (udisks.isEmpty()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("udisksctl is not installed"));
  }

  // udisksctl only accepts a key file for an unattended unlock. The temporary
  // file is owner-only and removed before this request returns its answer.
  QTemporaryFile keyFile(QDir::tempPath() +
                         QStringLiteral("/vb-fm-key-XXXXXX"));
  keyFile.setAutoRemove(true);
  if (!keyFile.open()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("failed"),
                       QStringLiteral("Could not prepare the unlock request"));
  }
  keyFile.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
  const QByteArray key = secret.toUtf8();
  if (keyFile.write(key) != key.size()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("failed"),
                       QStringLiteral("Could not prepare the unlock request"));
  }
  keyFile.close();
  secret.fill(QChar(0));

  QString output;
  QString error;
  if (!runTool(udisks,
               {QStringLiteral("unlock"), QStringLiteral("-b"), device,
                QStringLiteral("--key-file"), keyFile.fileName()},
               180000, &output, &error, &cancel)) {
    const QString message = error.isEmpty() ? output : error;
    return Reply::fail(QStringLiteral("unlock-failed"),
                       message.isEmpty()
                           ? QStringLiteral("Could not unlock %1").arg(device)
                           : message);
  }

  QString cleartext;
  const int at = output.lastIndexOf(QStringLiteral(" as "));
  if (at >= 0) {
    const QString candidate = output.mid(at + 4).trimmed();
    if (candidate.startsWith(QLatin1String("/dev/")))
      cleartext = candidate;
  }
  if (cleartext.isEmpty())
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("unlocked"), true},
        {QStringLiteral("path"), QString()},
    });

  QString mountError;
  if (!runTool(udisks,
               {QStringLiteral("mount"), QStringLiteral("-b"), cleartext},
               180000, &output, &mountError, &cancel)) {
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("cleartextDevice"), cleartext},
        {QStringLiteral("unlocked"), true},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("path"), QString()},
    });
  }
  QString mountPath = mountPointForDevice(cleartext);
  if (mountPath.isEmpty())
    mountPath = mountPointForDevice(device);
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("cleartextDevice"), cleartext},
      {QStringLiteral("unlocked"), true},
      {QStringLiteral("mounted"), !mountPath.isEmpty()},
      {QStringLiteral("path"), mountPath},
      {QStringLiteral("mountPath"), mountPath},
  });
}

Reply DeviceService::unmount(const QJsonObject &request,
                             const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A device is required"));
#ifdef HAVE_GIO
  if (device.startsWith(QLatin1String("admin://"))) {
    unmountAdmin(_impl->admin);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("gvfs"), true},
    });
  }
#endif
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    const QString gio = toolPath(QStringLiteral("gio"));
    if (gio.isEmpty())
      return Reply::fail(QStringLiteral("unavailable"),
                         QStringLiteral("gvfs is not installed"));
    QString output;
    QString error;
    if (!runTool(gio, {QStringLiteral("mount"), QStringLiteral("-u"), device},
                 180000, &output, &error, &cancel)) {
      const QString message = error.isEmpty() ? output : error;
      return Reply::fail(
          QStringLiteral("unmount-failed"),
          message.isEmpty() ? QStringLiteral("Could not unmount %1").arg(device)
                            : message);
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (!device.startsWith(QLatin1String("/dev/")))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const QString rootDevice =
      QString::fromLocal8Bit(QStorageInfo::root().device());
  const QString canonicalRoot = QFileInfo(rootDevice).canonicalFilePath();
  if (device == rootDevice ||
      (!canonicalRoot.isEmpty() &&
       QFileInfo(device).canonicalFilePath() == canonicalRoot))
    return Reply::fail(QStringLiteral("refused"),
                       QStringLiteral("The system disk cannot be unmounted"));
  const QString udisks = toolPath(QStringLiteral("udisksctl"));
  if (udisks.isEmpty())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("udisksctl is not installed"));

  QString output;
  QString error;
  if (!runTool(udisks,
               {QStringLiteral("unmount"), QStringLiteral("-b"), device},
               180000, &output, &error, &cancel)) {
    const QString message = error.isEmpty() ? output : error;
    return Reply::fail(QStringLiteral("unmount-failed"),
                       message.isEmpty()
                           ? QStringLiteral("Could not unmount %1").arg(device)
                           : message);
  }
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("mounted"), false},
  });
}

Reply DeviceService::adminList(const QString &path, bool showHidden,
                               const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminListResult(_impl->admin, path, showHidden, cancel);
#else
  Q_UNUSED(path)
  Q_UNUSED(showHidden)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminStat(const QString &path, const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminStatResult(_impl->admin, path, cancel);
#else
  Q_UNUSED(path)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminCapabilities(const QString &path, const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminCapabilitiesResult(_impl->admin, path, cancel);
#else
  Q_UNUSED(path)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminSetExecutable(const QJsonObject &request,
                                        const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminSetExecutableResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminUsage(const QString &path,
                                const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminUsageResult(_impl->admin, path, cancel);
#else
  Q_UNUSED(path)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminSearch(const QString &path, const QString &query,
                                 bool showHidden, int limit,
                                 const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminSearchResult(_impl->admin, path, query, showHidden, limit,
                           cancel);
#else
  Q_UNUSED(path)
  Q_UNUSED(query)
  Q_UNUSED(showHidden)
  Q_UNUSED(limit)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminOpen(const QString &path, const CancelToken &cancel) {
#ifdef HAVE_GIO
  QString error;
  if (!adminOpenPath(_impl->admin, path, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("path"), path}});
#else
  Q_UNUSED(path)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminMkdir(const QJsonObject &request,
                                const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminMkdirResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminNewFile(const QJsonObject &request,
                                  const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminNewFileResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminRename(const QJsonObject &request,
                                 const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminRenameResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminRemove(const QJsonObject &request,
                                 const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminRemoveResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}

Reply DeviceService::adminCopy(const QJsonObject &request,
                               const CancelToken &cancel) {
#ifdef HAVE_GIO
  return adminCopyResult(_impl->admin, request, cancel);
#else
  Q_UNUSED(request)
  Q_UNUSED(cancel)
  return Reply::fail(QStringLiteral("unavailable"),
                     QStringLiteral("GIO support is not built"));
#endif
}
