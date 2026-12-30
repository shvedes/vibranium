#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {
// ------------------------------------------------------------ UDisks2 / mountinfo
//
// Block devices and filesystems come from UDisks2 on the system bus. The
// worker lanes have no Qt event loop, so every D-Bus method runs through an
// asynchronous pending call that this loop waits on in bounded slices: a
// cancelled job abandons the reply (UDisks2 has no cancel verb) instead of
// pinning the lane behind a polkit prompt.

constexpr const char *kUDisksService = "org.freedesktop.UDisks2";
constexpr const char *kUDisksRoot = "/org/freedesktop/UDisks2";
constexpr const char *kObjectManagerInterface = "org.freedesktop.DBus.ObjectManager";
constexpr const char *kUDisksBlockInterface = "org.freedesktop.UDisks2.Block";
constexpr const char *kUDisksFilesystemInterface = "org.freedesktop.UDisks2.Filesystem";
constexpr const char *kUDisksEncryptedInterface = "org.freedesktop.UDisks2.Encrypted";
constexpr const char *kUDisksDriveInterface = "org.freedesktop.UDisks2.Drive";
constexpr const char *kUDisksAtaInterface = "org.freedesktop.UDisks2.Drive.Ata";
constexpr const char *kUDisksNvmeInterface = "org.freedesktop.UDisks2.NVMe.Controller";
constexpr const char *kUDisksPropertiesInterface = "org.freedesktop.DBus.Properties";
constexpr const char *kUDisksPartitionInterface = "org.freedesktop.UDisks2.Partition";

QString variantText(const QVariant &value)
{
  if (!value.isValid())
    return QString();
  const int type = value.metaType().id();
  if (type == qMetaTypeId<QDBusObjectPath>())
    return value.value<QDBusObjectPath>().path();
  if (type == QMetaType::QByteArray) {
    QByteArray bytes = value.toByteArray();
    const int nul = bytes.indexOf('\0');
    if (nul >= 0)
      bytes.truncate(nul);
    return QString::fromUtf8(bytes);
  }
  if (type == QMetaType::QStringList)
    return value.toStringList().join(QLatin1Char(','));
  return value.toString();
}

QStringList variantStrings(const QVariant &value)
{
  QStringList out;
  if (!value.isValid())
    return out;
  const int type = value.metaType().id();
  if (type == QMetaType::QStringList)
    return value.toStringList();
  if (type == qMetaTypeId<QDBusArgument>()) {
    const QDBusArgument array = value.value<QDBusArgument>();
    array.beginArray();
    while (!array.atEnd()) {
      const QVariant element = array.asVariant();
      const QString text = variantText(element);
      if (!text.isEmpty())
        out.append(text);
    }
    array.endArray();
    return out;
  }
  const QString single = variantText(value);
  if (!single.isEmpty())
    out.append(single);
  return out;
}

QVariantMap readVariantMap(const QDBusArgument &argument)
{
  QVariantMap map;
  if (argument.currentType() != QDBusArgument::MapType)
    return map;
  argument.beginMap();
  while (!argument.atEnd()) {
    argument.beginMapEntry();
    QString key;
    argument >> key;
    QVariant value;
    argument >> value;
    map.insert(key, value);
    argument.endMapEntry();
  }
  argument.endMap();
  return map;
}

static QVector<ManagedObject> managedObjects(const CancelToken *cancel)
{
  QVector<ManagedObject> objects;
  QDBusConnection bus = QDBusConnection::systemBus();
  if (!bus.isConnected())
    return objects;
  QDBusMessage message = QDBusMessage::createMethodCall(
      QString::fromLatin1(kUDisksService), QString::fromLatin1(kUDisksRoot),
      QString::fromLatin1(kObjectManagerInterface),
      QStringLiteral("GetManagedObjects"));
  if ((cancel != nullptr && cancel->cancelled()) ||
      QThread::currentThread()->isInterruptionRequested())
    return objects;
  QDBusPendingCall pending = bus.asyncCall(message, 5000);
  QElapsedTimer timer;
  timer.start();
  while (!pending.isFinished()) {
    if ((cancel != nullptr && cancel->cancelled()) ||
        QThread::currentThread()->isInterruptionRequested() || timer.elapsed() >= 5000)
      return objects;
    QThread::msleep(10);
  }
  if (pending.isError())
    return objects;
  const QDBusMessage reply = pending.reply();
  if ((cancel != nullptr && cancel->cancelled()) ||
      QThread::currentThread()->isInterruptionRequested())
    return objects;
  if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().isEmpty())
    return objects;
  QVariant rootValue = reply.arguments().at(0);
  if (rootValue.metaType().id() != qMetaTypeId<QDBusArgument>())
    return objects;
  const QDBusArgument root = rootValue.value<QDBusArgument>();
  if (root.currentType() != QDBusArgument::MapType)
    return objects;
  root.beginMap();
  while (!root.atEnd()) {
    root.beginMapEntry();
    QDBusObjectPath path;
    root >> path;
    const QVariant interfacesValue = root.asVariant();
    ManagedObject object;
    object.path = path.path();
    if (interfacesValue.metaType().id() == qMetaTypeId<QDBusArgument>()) {
      const QDBusArgument interfaces = interfacesValue.value<QDBusArgument>();
      if (interfaces.currentType() == QDBusArgument::MapType) {
        interfaces.beginMap();
        while (!interfaces.atEnd()) {
          interfaces.beginMapEntry();
          QString name;
          interfaces >> name;
          const QVariant propertiesValue = interfaces.asVariant();
          if (propertiesValue.metaType().id() == qMetaTypeId<QDBusArgument>()) {
            const QDBusArgument properties = propertiesValue.value<QDBusArgument>();
            object.interfaces.insert(name, readVariantMap(properties));
          }
          interfaces.endMapEntry();
        }
        interfaces.endMap();
      }
    }
    objects.append(std::move(object));
    root.endMapEntry();
  }
  root.endMap();
  return objects;
}

UDisksReply callUDisks(const QString &objectPath, const QString &interface,
                       const QString &method, const QVariantList &arguments,
                       const CancelToken &cancel, int timeoutMs)
{
  UDisksReply result;
  if (!QDBusConnection::systemBus().isConnected()) {
    result.error = QStringLiteral("UDisks2 is not available on the system bus");
    return result;
  }
  QDBusMessage message = QDBusMessage::createMethodCall(
      QString::fromLatin1(kUDisksService), objectPath, interface, method);
  message.setArguments(arguments);
  struct State {
    std::mutex mutex;
    std::condition_variable ready;
    bool done = false;
    UDisksReply reply;
  };
  auto state = std::make_shared<State>();
  std::thread([state, message, timeoutMs] {
    UDisksReply reply;
    const QDBusMessage response =
        QDBusConnection::systemBus().call(message, QDBus::Block, timeoutMs);
    if (response.type() == QDBusMessage::ErrorMessage) {
      reply.errorName = response.errorName();
      reply.error = response.errorMessage();
      if (reply.error.isEmpty())
        reply.error = reply.errorName;
      if (reply.error.isEmpty())
        reply.error = QStringLiteral("UDisks2 request failed");
    } else if (response.type() == QDBusMessage::ReplyMessage) {
      reply.ok = true;
      reply.arguments = response.arguments();
    } else {
      reply.error = QStringLiteral("UDisks2 returned no answer");
    }
    {
      std::lock_guard lock(state->mutex);
      state->reply = std::move(reply);
      state->done = true;
    }
    state->ready.notify_all();
  }).detach();

  std::unique_lock lock(state->mutex);
  QElapsedTimer timer;
  timer.start();
  while (!state->done) {
    if (cancel.cancelled() || QThread::currentThread()->isInterruptionRequested()) {
      result.cancelled = true;
      result.error = QStringLiteral("The request was cancelled");
      return result;
    }
    const qint64 remaining = timeoutMs - timer.elapsed();
    if (remaining <= 0) {
      result.error = QStringLiteral("The UDisks2 request timed out");
      return result;
    }
    state->ready.wait_for(lock, std::chrono::milliseconds(std::min<qint64>(50, remaining)));
  }
  if (cancel.cancelled() || QThread::currentThread()->isInterruptionRequested()) {
    result.cancelled = true;
    result.error = QStringLiteral("The request was cancelled");
    return result;
  }
  return state->reply;
}

QString udisksErrorMessage(const UDisksReply &reply, const QString &fallback)
{
  return reply.error.isEmpty() ? fallback : reply.error;
}

// ------------------------------------------------------------ mount table

using vb::filemanager::decodeMountField;
using vb::filemanager::MountEntry;
using vb::filemanager::parseMountInfo;

QVector<MountEntry> mountEntries()
{
  // The override is a test seam only; the shipping path reads the kernel's
  // mount table directly.
  QString path = qEnvironmentVariable("VB_FILE_MANAGER_MOUNTINFO");
  if (path.isEmpty())
    path = QStringLiteral("/proc/self/mountinfo");
  QFile file(path);
  if (!file.open(QIODevice::ReadOnly))
    return {};
  return parseMountInfo(file.readAll());
}

// ------------------------------------------------------------ block devices

static bool blockDeviceRemovable(const QString &name, int depth) {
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

QString mountPointForDevice(const QString &device);

// Metadata shared by mounted and unmounted rows so a device keeps the same
// removable flag and stable identity across mount and reboot.
QString canonicalBlockPath(const QString &device) {
  if (device.isEmpty())
    return {};
  const QString canonical = QFileInfo(device).canonicalFilePath();
  return canonical.isEmpty() ? device : canonical;
}

static bool configByteString(const QVariant &value, QString *out, QString *error)
{
  QByteArray bytes;
  if (value.metaType().id() == QMetaType::QByteArray) {
    bytes = value.toByteArray();
  } else if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    const QDBusArgument arg = value.value<QDBusArgument>();
    if (arg.currentType() != QDBusArgument::ArrayType) {
      if (error != nullptr)
        *error = QStringLiteral("Configuration field is not a byte string.");
      return false;
    }
    arg.beginArray();
    while (!arg.atEnd()) {
      uchar byte = 0;
      arg >> byte;
      bytes.append(char(byte));
    }
    arg.endArray();
  } else {
    if (error != nullptr)
      *error = QStringLiteral("Configuration field is not a byte string.");
    return false;
  }
  while (bytes.endsWith('\0'))
    bytes.chop(1);
  if (bytes.contains('\0')) {
    if (error != nullptr)
      *error = QStringLiteral("Configuration field contains an embedded NUL.");
    return false;
  }
  const QString text = QString::fromUtf8(bytes);
  if (text.contains(QLatin1Char('\n')) || text.contains(QLatin1Char('\r'))) {
    if (error != nullptr)
      *error = QStringLiteral("Configuration field contains a line break.");
    return false;
  }
  if (out != nullptr)
    *out = text;
  return true;
}

static bool configInt(const QVariant &value, int *out)
{
  if (!value.isValid())
    return false;
  bool ok = false;
  int number = 0;
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    const QDBusArgument arg = value.value<QDBusArgument>();
    qint32 typed = 0;
    arg >> typed;
    number = int(typed);
    ok = true;
  } else if (value.metaType().id() == QMetaType::Int) {
    number = value.toInt(&ok);
  } else if (value.metaType().id() == QMetaType::UInt) {
    number = int(value.toUInt(&ok));
  } else {
    number = value.toInt(&ok);
  }
  if (ok && out != nullptr)
    *out = number;
  return ok;
}

static QVector<UDisksConfigItem> parseConfiguration(const QVariant &value)
{
  QVector<UDisksConfigItem> items;
  if (!value.isValid() || value.metaType().id() != qMetaTypeId<QDBusArgument>())
    return items;
  const QDBusArgument array = value.value<QDBusArgument>();
  if (array.currentType() != QDBusArgument::ArrayType)
    return items;
  array.beginArray();
  while (!array.atEnd()) {
    UDisksConfigItem item;
    array.beginStructure();
    array >> item.type;
    QVariantMap props;
    if (array.currentType() == QDBusArgument::MapType)
      props = qdbus_cast<QVariantMap>(array);
    array.endStructure();
    item.properties = props;
    item.fstab = item.type == QLatin1String("fstab");
    if (item.fstab) {
      item.valid = true;
      if (!configByteString(props.value(QStringLiteral("fsname")), &item.fsname, &item.parseError)
          || !configByteString(props.value(QStringLiteral("dir")), &item.dir, &item.parseError)
          || !configByteString(props.value(QStringLiteral("type")), &item.fsType, &item.parseError)
          || !configByteString(props.value(QStringLiteral("opts")), &item.opts, &item.parseError)) {
        item.valid = false;
      }
      if (item.valid && props.contains(QStringLiteral("freq"))
          && !configInt(props.value(QStringLiteral("freq")), &item.freq)) {
        item.valid = false;
        item.parseError = QStringLiteral("Invalid fstab frequency value.");
      }
      if (item.valid && props.contains(QStringLiteral("passno"))
          && !configInt(props.value(QStringLiteral("passno")), &item.passno)) {
        item.valid = false;
        item.parseError = QStringLiteral("Invalid fstab pass number.");
      }
    }
    items.append(item);
  }
  array.endArray();
  return items;
}

static QString blockDeviceSetting(const QVariantMap &props, const char *key) {
  return variantText(props.value(QString::fromLatin1(key))).trimmed();
}

int findBlockIndex(const UDisksSnapshot &snapshot, const QString &reference) {
  if (reference.isEmpty())
    return -1;
  auto byPath = snapshot.byPath.constFind(reference);
  if (byPath != snapshot.byPath.constEnd())
    return byPath.value();
  auto byDevice = snapshot.byDevice.constFind(reference);
  if (byDevice != snapshot.byDevice.constEnd())
    return byDevice.value();
  const QString canonical = canonicalBlockPath(reference);
  byDevice = snapshot.byDevice.constFind(canonical);
  if (byDevice != snapshot.byDevice.constEnd())
    return byDevice.value();
  for (int i = 0; i < snapshot.blocks.size(); ++i) {
    if (canonicalBlockPath(snapshot.blocks.at(i).device) == canonical &&
        !canonical.isEmpty())
      return i;
  }
  return -1;
}

UDisksSnapshot readUDisksSnapshot(const CancelToken &cancel) {
  UDisksSnapshot snapshot;
  if (cancel.cancelled())
    return snapshot;
  const QVector<ManagedObject> objects = managedObjects(&cancel);
  // Drives first, because the blocks below look up their drive.
  for (const ManagedObject &object : objects) {
    if (object.interfaces.contains(QLatin1String(kUDisksDriveInterface))) {
      const QVariantMap props =
          object.interfaces.value(QLatin1String(kUDisksDriveInterface));
      UDisksDriveInfo drive;
      drive.objectPath = object.path;
      drive.model = blockDeviceSetting(props, "Model");
      drive.vendor = blockDeviceSetting(props, "Vendor");
      drive.serial = blockDeviceSetting(props, "Serial");
      drive.revision = blockDeviceSetting(props, "Revision");
      drive.connectionBus = blockDeviceSetting(props, "ConnectionBus");
      drive.state = blockDeviceSetting(props, "State");
      drive.size = props.value(QStringLiteral("Size")).toDouble();
      drive.removable = props.value(QStringLiteral("Removable")).toBool();
      drive.mediaRemovable =
          props.value(QStringLiteral("MediaRemovable")).toBool();
      drive.hotplug = props.value(QStringLiteral("Hotpluggable")).toBool();
      drive.rotational = props.value(QStringLiteral("Rotational")).toBool();
      drive.readOnly = props.value(QStringLiteral("ReadOnly")).toBool();
      drive.canPowerOff = props.value(QStringLiteral("CanPowerOff")).toBool();
      drive.hasAta = object.interfaces.contains(QLatin1String(kUDisksAtaInterface));
      drive.hasNvme = object.interfaces.contains(QLatin1String(kUDisksNvmeInterface));
      if (drive.hasAta) {
        const QVariantMap ataProps =
            object.interfaces.value(QLatin1String(kUDisksAtaInterface));
        if (ataProps.contains(QStringLiteral("SmartSupported"))) {
          drive.smartSupportedKnown = true;
          drive.smartSupported =
              ataProps.value(QStringLiteral("SmartSupported")).toBool();
        }
        if (ataProps.contains(QStringLiteral("SmartEnabled"))) {
          drive.smartEnabledKnown = true;
          drive.smartEnabled =
              ataProps.value(QStringLiteral("SmartEnabled")).toBool();
        }
      }
      snapshot.drives.insert(object.path, drive);
    }
  }
  for (const ManagedObject &object : objects) {
    if (!object.interfaces.contains(QLatin1String(kUDisksBlockInterface)))
      continue;
    const QVariantMap props =
        object.interfaces.value(QLatin1String(kUDisksBlockInterface));
    UDisksBlockInfo block;
    block.objectPath = object.path;
    block.device = blockDeviceSetting(props, "Device");
    if (block.device.isEmpty())
      block.device = blockDeviceSetting(props, "PreferredDevice");
    if (!block.device.startsWith(QLatin1String("/dev/")))
      continue;
    block.drivePath = blockDeviceSetting(props, "Drive");
    block.idType = blockDeviceSetting(props, "IdType");
    block.label = blockDeviceSetting(props, "IdLabel");
    block.uuid = blockDeviceSetting(props, "IdUUID");
    if (props.contains(QStringLiteral("Configuration")))
      block.configuration = parseConfiguration(props.value(QStringLiteral("Configuration")));
    block.size = props.value(QStringLiteral("Size")).toDouble();
    block.readOnly = props.value(QStringLiteral("ReadOnly")).toBool();
    block.hasFilesystem =
        object.interfaces.contains(QLatin1String(kUDisksFilesystemInterface));
    block.hasEncrypted =
        object.interfaces.contains(QLatin1String(kUDisksEncryptedInterface));
    block.hasPartition =
        object.interfaces.contains(QLatin1String(kUDisksPartitionInterface));
    if (block.hasFilesystem) {
      const QVariantMap fsProps =
          object.interfaces.value(QLatin1String(kUDisksFilesystemInterface));
      block.mountPoints =
          variantStrings(fsProps.value(QStringLiteral("MountPoints")));
      for (QString &mount : block.mountPoints) {
        mount = mount.trimmed();
        if (mount == QLatin1String("/"))
          continue;
        if (mount.endsWith(QLatin1Char('\0')))
          mount.chop(1);
      }
    }
    if (block.hasPartition) {
      const QVariantMap partProps =
          object.interfaces.value(QLatin1String(kUDisksPartitionInterface));
      block.partLabel = blockDeviceSetting(partProps, "Name");
      block.partUuid = blockDeviceSetting(partProps, "UUID");
    }
    if (block.hasEncrypted) {
      const QVariantMap encryptedProps =
          object.interfaces.value(QLatin1String(kUDisksEncryptedInterface));
      const QString cleartext =
          blockDeviceSetting(encryptedProps, "CleartextDevice");
      block.cleartextDevice =
          cleartext == QLatin1String("/") ? QString() : cleartext;
    }
    const UDisksDriveInfo drive = snapshot.drives.value(block.drivePath);
    block.model = drive.model;
    block.removable = drive.removable || drive.mediaRemovable ||
                      drive.hotplug ||
                      drive.connectionBus.compare(QLatin1String("usb"),
                                                  Qt::CaseInsensitive) == 0 ||
                      removableBlockDevice(block.device);
    block.hotplug = drive.hotplug;
    snapshot.byPath.insert(block.objectPath, snapshot.blocks.size());
    snapshot.byDevice.insert(block.device, snapshot.blocks.size());
    snapshot.blocks.append(block);
  }
  // A dm-crypt cleartext block inherits the USB bit and drive metadata from
  // its encrypted parent, since the mapper itself has no USB descriptor.
  for (const UDisksBlockInfo &parent : snapshot.blocks) {
    if (!parent.hasEncrypted || parent.cleartextDevice.isEmpty())
      continue;
    const int child = findBlockIndex(snapshot, parent.cleartextDevice);
    if (child < 0)
      continue;
    UDisksBlockInfo &clear = snapshot.blocks[child];
    clear.removable = clear.removable || parent.removable;
    clear.hotplug = clear.hotplug || parent.hotplug;
    if (clear.drivePath.isEmpty() || clear.drivePath == QLatin1String("/")) {
      clear.drivePath = parent.drivePath;
      clear.model = snapshot.drives.value(parent.drivePath).model;
    }
  }
  return snapshot;
}


// Every leaf filesystem UDisks2 knows about that is not currently mounted,
// plus metadata for every leaf in `all`. Mount and unlock verbs ask polkit
// through UDisks2; this list only decides which rows the sidebar offers.
QJsonArray unmountedDevices(const CancelToken &cancel,
                            QHash<QString, BlockInfo> *all,
                            const UDisksSnapshot &snapshot) {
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
  for (const UDisksBlockInfo &block : snapshot.blocks) {
    if (cancel.cancelled())
      break;
    if (block.device.isEmpty() ||
        !block.device.startsWith(QLatin1String("/dev/")))
      continue;
    // An unlocked LUKS container keeps its parent block object, but the
    // devices the user mounts are the cleartext child represented instead.
    if (block.hasEncrypted && !block.cleartextDevice.isEmpty())
      continue;
    QString fsType = block.idType.trimmed();
    if (fsType.isEmpty() && block.hasEncrypted)
      fsType = QStringLiteral("crypto_LUKS");
    if (fsType.isEmpty() || unsupported.contains(fsType))
      continue;
    const bool locked = fsType == QLatin1String("crypto_LUKS") ||
                        block.hasEncrypted;
    bool mounted = false;
    for (const QString &mount : block.mountPoints) {
      if (mount.startsWith(QLatin1Char('/'))) {
        mounted = true;
        break;
      }
    }
    if (!mounted && !mountPointForDevice(block.device).isEmpty())
      mounted = true;
    QString label = block.label;
    if (label.isEmpty())
      label = block.partLabel;
    if (all != nullptr) {
      BlockInfo info;
      info.removable = block.removable;
      info.label = label;
      info.uuid = block.uuid;
      info.partUuid = block.partUuid;
      all->insert(canonicalBlockPath(block.device), info);
    }
    if (mounted)
      continue;
    if (label.isEmpty())
      label = block.model;
    QString name = QFileInfo(block.device).fileName();
    if (name.isEmpty())
      name = block.device;
    if (label.isEmpty())
      label = name;
    devices.append(QJsonObject{
        {QStringLiteral("label"), label},
        {QStringLiteral("path"), QString()},
        {QStringLiteral("mountPath"), QString()},
        {QStringLiteral("icon"), locked ? QStringLiteral("lock")
                                        : QStringLiteral("hard-drive")},
        {QStringLiteral("device"), block.device},
        {QStringLiteral("id"), !block.uuid.isEmpty()
                                   ? block.uuid
                                   : !block.partUuid.isEmpty()
                                         ? block.partUuid
                                         : block.device},
        {QStringLiteral("name"), name},
        {QStringLiteral("fstype"), fsType},
        {QStringLiteral("locked"), locked},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("removable"), block.removable},
        {QStringLiteral("sizeBytes"), block.size},
        {QStringLiteral("totalBytes"), block.size},
        {QStringLiteral("freeBytes"), 0.0},
    });
  }
  return devices;
}

QString mountPointForDevice(const QString &device) {
  if (device.isEmpty())
    return QString();
  const QString canonical = canonicalBlockPath(device);
  for (const MountEntry &entry : mountEntries()) {
    if (entry.source.isEmpty())
      continue;
    if (entry.source == device ||
        canonicalBlockPath(entry.source) == canonical)
      return entry.mountPoint.startsWith(QLatin1Char('/')) ? entry.mountPoint
                                                           : QString();
  }
  return QString();
}

QString mountOptionsForPath(const QString &path) {
  const QString clean = QDir::cleanPath(path);
  for (const MountEntry &entry : mountEntries()) {
    if (QDir::cleanPath(entry.mountPoint) == clean)
      return entry.options;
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

} // namespace vb::filemanager::deviceinternal
