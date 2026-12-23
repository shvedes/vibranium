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
#include "udiskswatcher.h"
#include "mountinfo.h"
#include "mountpoint.h"

#include <QCoreApplication>
#include <QDBusArgument>
#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusObjectPath>
#include <QDBusPendingCall>
#include <QDBusVariant>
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
#include <QRegularExpression>
#include <QSet>
#include <QSocketNotifier>
#include <QStandardPaths>
#include <QStorageInfo>
#include <QThread>
#include <QUrl>

// GDBus introspection calls a struct member `signals`; Qt's keyword macro
// would turn that field into a syntax error while parsing the GIO headers.
#undef signals
#include <gio/gio.h>

#include <cerrno>
#include <fcntl.h>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>
#include <sys/stat.h>
#include <unistd.h>

namespace mountpoint = vb::filemanager::mountpoint;

namespace {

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

struct ManagedObject {
  QString path;
  QHash<QString, QVariantMap> interfaces;
};

QVector<ManagedObject> managedObjects(const CancelToken *cancel = nullptr)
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

struct UDisksReply {
  bool ok = false;
  bool cancelled = false;
  QString error;
  QString errorName;
  QVariantList arguments;
};

UDisksReply callUDisks(const QString &objectPath, const QString &interface,
                       const QString &method, const QVariantList &arguments,
                       const CancelToken &cancel, int timeoutMs = 180000)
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

QString mountPointForDevice(const QString &device);

// Metadata shared by mounted and unmounted rows so a device keeps the same
// removable flag and stable identity across mount and reboot.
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

struct UDisksConfigItem {
  QString type;
  QVariantMap properties;
  bool fstab = false;
  bool valid = false;
  QString parseError;
  QString fsname;
  QString dir;
  QString fsType;
  QString opts;
  int freq = 0;
  int passno = 0;
};

bool configByteString(const QVariant &value, QString *out, QString *error)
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

bool configInt(const QVariant &value, int *out)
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

QVector<UDisksConfigItem> parseConfiguration(const QVariant &value)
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

struct UDisksBlockInfo {
  QString objectPath;
  QString device;
  QString drivePath;
  QString idType;
  QString label;
  QString partLabel;
  QString uuid;
  QString partUuid;
  QString model;
  QString cleartextDevice;
  QStringList mountPoints;
  QVector<UDisksConfigItem> configuration;
  double size = 0;
  bool readOnly = false;
  bool hasFilesystem = false;
  bool hasEncrypted = false;
  bool hasPartition = false;
  bool removable = false;
  bool hotplug = false;
};

struct UDisksDriveInfo {
  QString objectPath;
  QString model;
  QString vendor;
  QString serial;
  QString revision;
  QString connectionBus;
  QString state;
  double size = 0;
  bool removable = false;
  bool mediaRemovable = false;
  bool hotplug = false;
  bool rotational = false;
  bool readOnly = false;
  bool canPowerOff = false;
  bool hasAta = false;
  bool hasNvme = false;
  bool smartSupported = false;
  bool smartSupportedKnown = false;
  bool smartEnabled = false;
  bool smartEnabledKnown = false;
};

struct UDisksSnapshot {
  QVector<UDisksBlockInfo> blocks;
  QHash<QString, int> byPath;
  QHash<QString, int> byDevice;
  QHash<QString, UDisksDriveInfo> drives;
};

QString blockDeviceSetting(const QVariantMap &props, const char *key) {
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

// ------------------------------------------------------------ SMART health
//
// SMART property reads happen through org.freedesktop.DBus.Properties.GetAll
// on the already-resolved drive object, so the one-second poll never asks
// ObjectManager for the inventory again. ATA and NVMe attributes are fetched
// only when the caller asks for the detail list or clicks Refresh. Every
// counter is formatted from its 64-bit integer type (or qlonglong) into a
// decimal string, so values beyond JavaScript's safe integer range survive
// the JSON boundary exactly.

QVariantMap parsePropertyMap(const QVariant &value)
{
  if (!value.isValid() || value.isNull())
    return {};
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    const QDBusArgument arg = value.value<QDBusArgument>();
    if (arg.currentType() == QDBusArgument::MapType)
      return readVariantMap(arg);
    return {};
  }
  if (value.canConvert<QVariantMap>())
    return value.toMap();
  return {};
}

std::optional<qulonglong> unsignedProperty(const QVariantMap &props,
                                           const QString &key)
{
  if (!props.contains(key))
    return std::nullopt;
  const QVariant value = props.value(key);
  if (!value.isValid() || value.isNull())
    return std::nullopt;
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    qulonglong out = 0;
    QDBusArgument arg = value.value<QDBusArgument>();
    arg >> out;
    return out;
  }
  bool ok = false;
  const qulonglong out = value.toULongLong(&ok);
  if (!ok)
    return std::nullopt;
  return out;
}

std::optional<qint64> signedProperty(const QVariantMap &props,
                                     const QString &key)
{
  if (!props.contains(key))
    return std::nullopt;
  const QVariant value = props.value(key);
  if (!value.isValid() || value.isNull())
    return std::nullopt;
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    qlonglong out = 0;
    QDBusArgument arg = value.value<QDBusArgument>();
    arg >> out;
    return out;
  }
  bool ok = false;
  const qlonglong out = value.toLongLong(&ok);
  if (!ok)
    return std::nullopt;
  return out;
}

std::optional<double> doubleProperty(const QVariantMap &props,
                                     const QString &key)
{
  if (!props.contains(key))
    return std::nullopt;
  const QVariant value = props.value(key);
  if (!value.isValid() || value.isNull())
    return std::nullopt;
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    double out = 0;
    QDBusArgument arg = value.value<QDBusArgument>();
    arg >> out;
    return out;
  }
  bool ok = false;
  const double out = value.toDouble(&ok);
  if (!ok)
    return std::nullopt;
  return out;
}

std::optional<bool> boolProperty(const QVariantMap &props, const QString &key)
{
  if (!props.contains(key))
    return std::nullopt;
  const QVariant value = props.value(key);
  if (!value.isValid() || value.isNull())
    return std::nullopt;
  if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
    bool out = false;
    QDBusArgument arg = value.value<QDBusArgument>();
    arg >> out;
    return out;
  }
  if (value.metaType().id() != QMetaType::Bool)
    return std::nullopt;
  return value.toBool();
}

enum class UDisksErrorKind {
  None,
  Cancelled,
  PermissionDenied,
  WouldWakeup,
  Unsupported,
  Unavailable,
  Other,
};

UDisksErrorKind classifyUDisksError(const UDisksReply &reply)
{
  if (reply.cancelled)
    return UDisksErrorKind::Cancelled;
  const QString name = reply.errorName;
  const QString message = reply.error;
  if (name.contains(QLatin1String("AccessDenied")) ||
      name.contains(QLatin1String("NotAuthorized")) ||
      name.contains(QLatin1String("NotAuthorised")) ||
      name.contains(QLatin1String("AuthFailed")) ||
      message.contains(QLatin1String("not authorized"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("permission denied"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("interactive authentication"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("authentication is required"), Qt::CaseInsensitive))
    return UDisksErrorKind::PermissionDenied;
  if (name.contains(QLatin1String("WouldWakeup")) ||
      message.contains(QLatin1String("WouldWakeup"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("would wake"), Qt::CaseInsensitive))
    return UDisksErrorKind::WouldWakeup;
  if (name.contains(QLatin1String("NotSupported")) ||
      name.contains(QLatin1String("UnknownInterface")) ||
      message.contains(QLatin1String("not supported"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("no such interface"), Qt::CaseInsensitive))
    return UDisksErrorKind::Unsupported;
  if (name.contains(QLatin1String("UnknownObject")) ||
      name.contains(QLatin1String("DeviceNotFound")) ||
      name.contains(QLatin1String("NoSuchObject")) ||
      name.contains(QLatin1String("ServiceUnknown")) ||
      name.contains(QLatin1String("NoReply")) ||
      name.contains(QLatin1String("Disconnected")) ||
      message.contains(QLatin1String("timed out"), Qt::CaseInsensitive) ||
      message.contains(QLatin1String("no longer available"), Qt::CaseInsensitive))
    return UDisksErrorKind::Unavailable;
  return UDisksErrorKind::Other;
}

QString formatCelsius(double kelvin)
{
  if (!(kelvin > 0.0) || kelvin > 10000.0)
    return {};
  const double celsius = kelvin - 273.15;
  const double rounded = qRound(celsius * 10.0) / 10.0;
  const bool whole = qAbs(rounded - qRound(rounded)) < 0.05;
  return (whole ? QString::number(qRound(rounded))
                : QString::number(rounded, 'f', 1))
      + QStringLiteral(" \u00b0C");
}

QString criticalWarningLabel(const QString &warning)
{
  if (warning == QLatin1String("spare"))
    return QStringLiteral("Available spare below threshold");
  if (warning == QLatin1String("temperature"))
    return QStringLiteral("Temperature out of range");
  if (warning == QLatin1String("degraded"))
    return QStringLiteral("Reliability degraded");
  if (warning == QLatin1String("readonly"))
    return QStringLiteral("Media is read-only");
  if (warning == QLatin1String("volatile_mem"))
    return QStringLiteral("Volatile memory backup failed");
  if (warning == QLatin1String("pmr_readonly"))
    return QStringLiteral("Persistent memory is read-only");
  return warning;
}

QString criticalWarningsText(const QJsonValue &value)
{
  if (value.isNull() || !value.isArray())
    return {};
  const QJsonArray warnings = value.toArray();
  if (warnings.isEmpty())
    return QStringLiteral("None");
  QStringList labels;
  for (const QJsonValue &warning : warnings)
    labels.append(criticalWarningLabel(warning.toString()));
  return labels.join(QStringLiteral(", "));
}

QJsonArray healthMetrics(const QJsonObject &result)
{
  QJsonArray metrics;
  const QString family = result.value(QStringLiteral("family")).toString();
  const auto add = [&metrics, &result](const char *id, const char *label,
                                       const char *key) {
    const QJsonValue value = result.value(QString::fromLatin1(key));
    QJsonObject row;
    row.insert(QStringLiteral("id"), QString::fromLatin1(id));
    row.insert(QStringLiteral("label"), QString::fromLatin1(label));
    row.insert(QStringLiteral("value"), value.isNull() ? QJsonValue()
                                                       : QJsonValue(value.toString()));
    metrics.append(row);
  };
  add("temperature", "Temperature", "temperature");
  add("powerOnHours", "Power-On Hours", "powerOnHours");
  if (family == QLatin1String("ata")) {
    add("badSectors", "Bad sectors", "badSectors");
    add("failingAttributes", "Failing attributes", "failingAttributes");
  } else if (family == QLatin1String("nvme")) {
    add("wearUsed", "Wear used", "wearUsed");
    add("availableSpare", "Available spare", "availableSpare");
    add("mediaErrors", "Media errors", "mediaErrors");
    add("criticalWarnings", "Critical warnings", "criticalWarningText");
  }
  return metrics;
}

struct ResolvedHealthTarget {
  QString drivePath;
  QString family;
  QString state = QStringLiteral("unavailable");
  QString reason;
};

ResolvedHealthTarget healthTargetForReference(const UDisksSnapshot &snapshot,
                                              const QString &reference)
{
  ResolvedHealthTarget result;
  if (reference.isEmpty()) {
    result.reason = QStringLiteral("No device was selected.");
    return result;
  }

  QSet<QString> candidateDrives;
  QSet<QString> visited;
  const auto addDrive = [&](const QString &path) {
    if (path.isEmpty() || path == QLatin1String("/") ||
        !snapshot.drives.contains(path))
      return;
    candidateDrives.insert(path);
  };
  std::function<void(const UDisksBlockInfo *)> walk =
      [&](const UDisksBlockInfo *block) {
        if (block == nullptr)
          return;
        const QString key = block->objectPath.isEmpty() ? block->device
                                                        : block->objectPath;
        if (visited.contains(key))
          return;
        visited.insert(key);
        addDrive(block->drivePath);
        for (const UDisksBlockInfo &candidate : snapshot.blocks) {
          if (!candidate.hasEncrypted || candidate.cleartextDevice.isEmpty())
            continue;
          const QString clear = candidate.cleartextDevice;
          bool matches = clear == block->objectPath || clear == block->device;
          if (!matches && clear.startsWith(QLatin1String("/dev/")) &&
              !block->device.isEmpty() &&
              canonicalBlockPath(clear) == canonicalBlockPath(block->device))
            matches = true;
          if (!matches)
            continue;
          addDrive(candidate.drivePath);
          walk(&candidate);
        }
      };

  const int index = findBlockIndex(snapshot, reference);
  if (index >= 0) {
    walk(&snapshot.blocks.at(index));
  } else if (snapshot.drives.contains(reference)) {
    addDrive(reference);
  }

  if (candidateDrives.isEmpty()) {
    result.reason = QStringLiteral("No physical drive is associated with this device.");
    return result;
  }
  if (candidateDrives.size() > 1) {
    result.reason = QStringLiteral("The physical drive for this device is ambiguous.");
    return result;
  }

  const QString drivePath = *candidateDrives.constBegin();
  const UDisksDriveInfo drive = snapshot.drives.value(drivePath);
  result.drivePath = drivePath;
  if (drive.hasAta && drive.hasNvme) {
    result.reason = QStringLiteral("The drive reports more than one SMART interface.");
    return result;
  }
  if (drive.hasNvme) {
    result.family = QStringLiteral("nvme");
    result.state = QStringLiteral("ready");
    return result;
  }
  if (drive.hasAta) {
    result.family = QStringLiteral("ata");
    if (drive.smartSupportedKnown && !drive.smartSupported) {
      result.state = QStringLiteral("unsupported");
      result.reason = QStringLiteral("SMART is not supported for this drive.");
      return result;
    }
    if (drive.smartEnabledKnown && !drive.smartEnabled) {
      result.state = QStringLiteral("unsupported");
      result.reason = QStringLiteral("SMART is disabled for this drive.");
      return result;
    }
    result.state = QStringLiteral("ready");
    return result;
  }
  result.state = QStringLiteral("unsupported");
  result.reason = QStringLiteral("This drive does not support SMART.");
  return result;
}

QJsonObject healthTargetJson(const ResolvedHealthTarget &target)
{
  QJsonObject result;
  result.insert(QStringLiteral("state"), target.state);
  result.insert(QStringLiteral("drive"), target.drivePath);
  result.insert(QStringLiteral("family"), target.family);
  result.insert(QStringLiteral("reason"), target.reason);
  return result;
}

struct HealthContext {
  QString device;
  QString drive;
  QString family;
  QString state = QStringLiteral("ready");
  QString reason;
};

bool resolveHealthContext(const QJsonObject &request, const CancelToken &cancel,
                          HealthContext *out, QString *errorCode,
                          QString *errorMessage)
{
  QString device = request.value(QStringLiteral("device")).toString().trimmed();
  QString drive = request.value(QStringLiteral("drive")).toString().trimmed();
  if (drive.isEmpty())
    drive = request.value(QStringLiteral("drivePath")).toString().trimmed();
  QString family = request.value(QStringLiteral("family")).toString().trimmed().toLower();
  if (family.isEmpty())
    family = request.value(QStringLiteral("kind")).toString().trimmed().toLower();
  if (family != QLatin1String("ata") && family != QLatin1String("nvme"))
    family.clear();
  if (device.contains(QChar::Null) || drive.contains(QChar::Null)) {
    *errorCode = QStringLiteral("invalid-argument");
    *errorMessage = QStringLiteral("A drive is required");
    return false;
  }
  if (drive.isEmpty() && device.isEmpty()) {
    *errorCode = QStringLiteral("invalid-argument");
    *errorMessage = QStringLiteral("A drive is required");
    return false;
  }
  if (device.contains(QStringLiteral("://"))) {
    out->device = device;
    out->state = QStringLiteral("unsupported");
    out->reason = QStringLiteral("SMART health is only available for local drives.");
    return true;
  }
  if (drive.isEmpty()) {
    const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
    if (cancel.cancelled()) {
      *errorCode = QStringLiteral("cancelled");
      *errorMessage = QStringLiteral("The SMART health request was cancelled");
      return false;
    }
    const ResolvedHealthTarget target = healthTargetForReference(snapshot, device);
    out->device = device;
    out->drive = target.drivePath;
    out->family = target.family;
    out->state = target.state;
    out->reason = target.reason;
    if (out->state == QLatin1String("unavailable") && target.drivePath.isEmpty() &&
        snapshot.blocks.isEmpty() && snapshot.drives.isEmpty() &&
        !QDBusConnection::systemBus().isConnected())
      out->reason = QStringLiteral("UDisks2 is not available on the system bus.");
    return true;
  }
  if (!drive.startsWith(QLatin1Char('/'))) {
    *errorCode = QStringLiteral("invalid-argument");
    *errorMessage = QStringLiteral("A drive is required");
    return false;
  }
  out->device = device.isEmpty() ? drive : device;
  out->drive = drive;
  out->family = family;
  if (family.isEmpty()) {
    const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
    if (cancel.cancelled()) {
      *errorCode = QStringLiteral("cancelled");
      *errorMessage = QStringLiteral("The SMART health request was cancelled");
      return false;
    }
    const QString reference = device.startsWith(QLatin1String("/dev/")) ||
                                      device.startsWith(QLatin1String("/org/"))
                                  ? device
                                  : drive;
    const ResolvedHealthTarget target = healthTargetForReference(snapshot, reference);
    if (!target.drivePath.isEmpty())
      out->drive = target.drivePath;
    out->family = target.family;
    out->state = target.state;
    out->reason = target.reason;
    return true;
  }
  out->state = QStringLiteral("ready");
  return true;
}

QJsonObject healthBaseResult(const HealthContext &context, const QString &state,
                             const QString &reason)
{
  QJsonObject result;
  result.insert(QStringLiteral("device"), context.device);
  result.insert(QStringLiteral("drive"), context.drive);
  result.insert(QStringLiteral("family"), context.family);
  result.insert(QStringLiteral("state"), state);
  result.insert(QStringLiteral("reason"), reason);
  const QString status = state == QLatin1String("ok") ? QStringLiteral("unknown")
                                                       : state;
  QString statusText = QStringLiteral("Unknown");
  if (state == QLatin1String("sleeping"))
    statusText = QStringLiteral("Sleeping");
  else if (state == QLatin1String("unsupported"))
    statusText = QStringLiteral("Unsupported");
  else if (state == QLatin1String("unavailable"))
    statusText = QStringLiteral("Unavailable");
  else if (state == QLatin1String("permission-denied"))
    statusText = QStringLiteral("Permission denied");
  result.insert(QStringLiteral("status"), status);
  result.insert(QStringLiteral("statusText"), statusText);
  result.insert(QStringLiteral("message"), reason);
  result.insert(QStringLiteral("sampleUpdated"), QJsonValue());
  result.insert(QStringLiteral("temperature"), QJsonValue());
  result.insert(QStringLiteral("powerOnHours"), QJsonValue());
  result.insert(QStringLiteral("badSectors"), QJsonValue());
  result.insert(QStringLiteral("failingAttributes"), QJsonValue());
  result.insert(QStringLiteral("failingAttributesInPast"), QJsonValue());
  result.insert(QStringLiteral("wearUsed"), QJsonValue());
  result.insert(QStringLiteral("availableSpare"), QJsonValue());
  result.insert(QStringLiteral("availableSpareThreshold"), QJsonValue());
  result.insert(QStringLiteral("mediaErrors"), QJsonValue());
  result.insert(QStringLiteral("criticalWarnings"), QJsonValue());
  result.insert(QStringLiteral("criticalWarningText"), QJsonValue());
  result.insert(QStringLiteral("metrics"), QJsonArray());
  QJsonObject capabilities;
  const bool supportedFamily = context.family == QLatin1String("ata") ||
                               context.family == QLatin1String("nvme");
  capabilities.insert(QStringLiteral("refresh"),
                      supportedFamily && state != QLatin1String("unsupported") &&
                          state != QLatin1String("unavailable"));
  capabilities.insert(QStringLiteral("nvmeSampling"),
                      context.family == QLatin1String("nvme") &&
                          state != QLatin1String("unsupported") &&
                          state != QLatin1String("unavailable") &&
                          state != QLatin1String("permission-denied"));
  result.insert(QStringLiteral("capabilities"), capabilities);
  return result;
}

QJsonObject healthErrorResult(const HealthContext &context,
                              const UDisksReply &reply, const QString &fallback)
{
  const UDisksErrorKind kind = classifyUDisksError(reply);
  if (kind == UDisksErrorKind::PermissionDenied) {
    const QString reason = QStringLiteral("Permission to read SMART data was denied.");
    QJsonObject result = healthBaseResult(context, QStringLiteral("permission-denied"), reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }
  if (kind == UDisksErrorKind::WouldWakeup) {
    const QString reason = QStringLiteral("The drive is sleeping and was not woken.");
    QJsonObject result = healthBaseResult(context, QStringLiteral("sleeping"), reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }
  if (kind == UDisksErrorKind::Unsupported) {
    const QString reason = QStringLiteral("SMART is not supported for this drive.");
    QJsonObject result = healthBaseResult(context, QStringLiteral("unsupported"), reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }
  QString reason = reply.error.trimmed();
  if (reason.isEmpty())
    reason = fallback;
  if (kind == UDisksErrorKind::Unavailable &&
      (reply.errorName.contains(QLatin1String("UnknownObject")) ||
       reply.errorName.contains(QLatin1String("DeviceNotFound"))))
    reason = QStringLiteral("The drive is no longer available.");
  QJsonObject result = healthBaseResult(context, QStringLiteral("unavailable"), reason);
  result.insert(QStringLiteral("message"), reason);
  return result;
}

struct UDisksPropertyReply {
  UDisksReply reply;
  QVariantMap properties;
};

UDisksPropertyReply readInterfaceProperties(const QString &drivePath,
                                            const QString &interfaceName,
                                            const CancelToken &cancel)
{
  UDisksPropertyReply result;
  result.reply = callUDisks(
      drivePath, QString::fromLatin1(kUDisksPropertiesInterface),
      QStringLiteral("GetAll"),
      QVariantList{interfaceName}, cancel, 5000);
  if (result.reply.ok && !result.reply.arguments.isEmpty())
    result.properties = parsePropertyMap(result.reply.arguments.at(0));
  return result;
}

QJsonObject readHealthOverview(const HealthContext &context,
                               const CancelToken &cancel)
{
  if (context.state != QLatin1String("ready")) {
    QString reason = context.reason;
    if (reason.isEmpty()) {
      if (context.state == QLatin1String("unsupported"))
        reason = QStringLiteral("SMART is not supported for this drive.");
      else if (context.state == QLatin1String("unavailable"))
        reason = QStringLiteral("SMART health is unavailable for this drive.");
    }
    QJsonObject result = healthBaseResult(context, context.state, reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }
  if (context.family != QLatin1String("ata") &&
      context.family != QLatin1String("nvme")) {
    const QString reason = QStringLiteral("SMART is not supported for this drive.");
    QJsonObject result = healthBaseResult(context, QStringLiteral("unsupported"), reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }

  const QString interfaceName = context.family == QLatin1String("ata")
                                    ? QString::fromLatin1(kUDisksAtaInterface)
                                    : QString::fromLatin1(kUDisksNvmeInterface);
  const UDisksPropertyReply propertyReply =
      readInterfaceProperties(context.drive, interfaceName, cancel);
  if (propertyReply.reply.cancelled)
    return healthBaseResult(context, QStringLiteral("unavailable"),
                            QStringLiteral("The SMART health request was cancelled"));
  if (!propertyReply.reply.ok)
    return healthErrorResult(context, propertyReply.reply,
                             QStringLiteral("SMART health is unavailable for this drive."));
  if (propertyReply.properties.isEmpty()) {
    const QString reason = QStringLiteral("SMART properties are unavailable for this drive.");
    QJsonObject result = healthBaseResult(context, QStringLiteral("unavailable"), reason);
    result.insert(QStringLiteral("message"), reason);
    return result;
  }

  const QVariantMap &props = propertyReply.properties;
  QJsonObject result = healthBaseResult(context, QStringLiteral("ok"), QString());
  bool supportedKnown = false;
  bool supported = true;
  bool enabledKnown = false;
  bool enabled = true;
  if (context.family == QLatin1String("ata")) {
    if (props.contains(QStringLiteral("SmartSupported"))) {
      supportedKnown = true;
      supported = boolProperty(props, QStringLiteral("SmartSupported")).value_or(false);
    }
    if (props.contains(QStringLiteral("SmartEnabled"))) {
      enabledKnown = true;
      enabled = boolProperty(props, QStringLiteral("SmartEnabled")).value_or(false);
    }
    // A property that is missing says nothing, so only an explicit "no" ends
    // the read.
    if (supportedKnown && !supported) {
      const QString reason = QStringLiteral("SMART is not supported for this drive.");
      result = healthBaseResult(context, QStringLiteral("unsupported"), reason);
      result.insert(QStringLiteral("message"), reason);
      return result;
    }
    if (enabledKnown && !enabled) {
      const QString reason = QStringLiteral("SMART is disabled for this drive.");
      result = healthBaseResult(context, QStringLiteral("unsupported"), reason);
      result.insert(QStringLiteral("message"), reason);
      return result;
    }
  }

  const std::optional<qulonglong> updated =
      unsignedProperty(props, QStringLiteral("SmartUpdated"));
  QString sample;
  if (updated && *updated > 0)
    sample = QString::number(*updated);
  if (!sample.isEmpty())
    result.insert(QStringLiteral("sampleUpdated"), sample);

  const std::optional<double> temperature =
      doubleProperty(props, QStringLiteral("SmartTemperature"));
  if (temperature && *temperature > 0.0 && *temperature <= 10000.0) {
    const QString text = formatCelsius(*temperature);
    if (!text.isEmpty())
      result.insert(QStringLiteral("temperature"), text);
  }

  std::optional<bool> failing;
  std::optional<qint64> failingCount;
  std::optional<qint64> badSectors;
  std::optional<qint64> failedPast;
  QJsonValue criticalWarnings;
  bool criticalWarningsPresent = false;

  if (context.family == QLatin1String("ata")) {
    const std::optional<qulonglong> seconds =
        unsignedProperty(props, QStringLiteral("SmartPowerOnSeconds"));
    if (seconds)
      result.insert(QStringLiteral("powerOnHours"),
                    QString::number(*seconds / 3600ULL) + QStringLiteral(" h"));
    failing = boolProperty(props, QStringLiteral("SmartFailing"));
    failingCount = signedProperty(props, QStringLiteral("SmartNumAttributesFailing"));
    // UDisks reports -1 when it does not know a count.
    if (failingCount && *failingCount < 0)
      failingCount.reset();
    badSectors = signedProperty(props, QStringLiteral("SmartNumBadSectors"));
    if (badSectors && *badSectors < 0)
      badSectors.reset();
    failedPast =
        signedProperty(props, QStringLiteral("SmartNumAttributesFailedInThePast"));
    if (failedPast && *failedPast < 0)
      failedPast.reset();
    if (failingCount)
      result.insert(QStringLiteral("failingAttributes"),
                    QString::number(*failingCount));
    if (badSectors)
      result.insert(QStringLiteral("badSectors"), QString::number(*badSectors));
    if (failedPast)
      result.insert(QStringLiteral("failingAttributesInPast"),
                    QString::number(*failedPast));

    QString status = QStringLiteral("unknown");
    QString statusText = QStringLiteral("Unknown");
    QString message = QStringLiteral("SMART data has not been sampled yet.");
    if (sample.isEmpty()) {
      // Keep the unknown message until UDisks publishes a sample.
    } else if (failing.value_or(false) ||
               (failingCount && *failingCount > 0)) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports failing attributes.");
    } else if ((badSectors && *badSectors > 0) ||
               (failedPast && *failedPast > 0)) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("SMART reports bad sectors or past attribute failures.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    result.insert(QStringLiteral("status"), status);
    result.insert(QStringLiteral("statusText"), statusText);
    result.insert(QStringLiteral("message"), message);
  } else {
    const std::optional<qulonglong> hours =
        unsignedProperty(props, QStringLiteral("SmartPowerOnHours"));
    if (hours)
      result.insert(QStringLiteral("powerOnHours"),
                    QString::number(*hours) + QStringLiteral(" h"));
    if (props.contains(QStringLiteral("SmartCriticalWarning"))) {
      criticalWarningsPresent = true;
      QJsonArray warnings;
      for (const QString &warning :
           variantStrings(props.value(QStringLiteral("SmartCriticalWarning"))))
        warnings.append(warning);
      criticalWarnings = QJsonValue(warnings);
      result.insert(QStringLiteral("criticalWarnings"), warnings);
      const QString text = criticalWarningsText(criticalWarnings);
      result.insert(QStringLiteral("criticalWarningText"), text);
    }

    QString status = QStringLiteral("unknown");
    QString statusText = QStringLiteral("Unknown");
    QString message = QStringLiteral("SMART data has not been sampled yet.");
    if (sample.isEmpty()) {
      // Keep the unknown message until UDisks publishes a sample.
    } else if (criticalWarningsPresent && criticalWarnings.isArray() &&
               !criticalWarnings.toArray().isEmpty()) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports critical warnings.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    result.insert(QStringLiteral("status"), status);
    result.insert(QStringLiteral("statusText"), statusText);
    result.insert(QStringLiteral("message"), message);
  }

  result.insert(QStringLiteral("metrics"), healthMetrics(result));
  return result;
}

int healthStatusSeverity(const QString &status)
{
  if (status == QLatin1String("failing"))
    return 3;
  if (status == QLatin1String("warning"))
    return 2;
  if (status == QLatin1String("healthy"))
    return 1;
  return 0;
}

void mergeHealthDetail(QJsonObject *overview, const QJsonObject &detail)
{
  const QStringList keys = {
      QStringLiteral("wearUsed"),
      QStringLiteral("availableSpare"),
      QStringLiteral("availableSpareThreshold"),
      QStringLiteral("mediaErrors"),
  };
  for (const QString &key : keys) {
    if (overview->value(key).isNull() && !detail.value(key).isNull())
      overview->insert(key, detail.value(key));
  }
  if (healthStatusSeverity(detail.value(QStringLiteral("status")).toString()) >
      healthStatusSeverity(overview->value(QStringLiteral("status")).toString())) {
    overview->insert(QStringLiteral("status"), detail.value(QStringLiteral("status")));
    overview->insert(QStringLiteral("statusText"),
                     detail.value(QStringLiteral("statusText")));
    overview->insert(QStringLiteral("message"), detail.value(QStringLiteral("message")));
  }
  overview->insert(QStringLiteral("metrics"), healthMetrics(*overview));
}

QString ataAttributeLabel(int id)
{
  switch (id) {
  case 1: return QStringLiteral("Raw Read Error Rate");
  case 2: return QStringLiteral("Throughput Performance");
  case 3: return QStringLiteral("Spin-Up Time");
  case 4: return QStringLiteral("Start/Stop Cycles");
  case 5: return QStringLiteral("Reallocated Sectors");
  case 7: return QStringLiteral("Seek Error Rate");
  case 8: return QStringLiteral("Seek Time Performance");
  case 9: return QStringLiteral("Power-On Hours");
  case 10: return QStringLiteral("Spin Retries");
  case 11: return QStringLiteral("Calibration Retry Count");
  case 12: return QStringLiteral("Power Cycles");
  case 13: return QStringLiteral("Soft Read Error Rate");
  case 170: return QStringLiteral("Available Reserved Space");
  case 171: return QStringLiteral("Program Fail Count");
  case 172: return QStringLiteral("Erase Fail Count");
  case 173: return QStringLiteral("Wear Leveling Count");
  case 174: return QStringLiteral("Unexpected Power Loss Count");
  case 175: return QStringLiteral("Program Fail Count (Chip)");
  case 176: return QStringLiteral("Erase Fail Count (Chip)");
  case 177: return QStringLiteral("Wear Range Delta");
  case 178: return QStringLiteral("Used Reserved Blocks (Chip)");
  case 179: return QStringLiteral("Used Reserved Blocks (Total)");
  case 180: return QStringLiteral("Unused Reserved Blocks (Total)");
  case 181: return QStringLiteral("Program Fail Count (Total)");
  case 182: return QStringLiteral("Erase Fail Count (Total)");
  case 183: return QStringLiteral("Runtime Bad Blocks");
  case 184: return QStringLiteral("End-to-End Error");
  case 185: return QStringLiteral("Head Stability");
  case 186: return QStringLiteral("Induced Vibration");
  case 187: return QStringLiteral("Reported Uncorrectable");
  case 188: return QStringLiteral("Command Timeout");
  case 189: return QStringLiteral("High Fly Writes");
  case 190: return QStringLiteral("Airflow Temperature");
  case 191: return QStringLiteral("G-Sense Errors");
  case 192: return QStringLiteral("Power-Off Retracts");
  case 193: return QStringLiteral("Load Cycles");
  case 194: return QStringLiteral("Temperature");
  case 195: return QStringLiteral("Hardware ECC Recovered");
  case 196: return QStringLiteral("Reallocated Events");
  case 197: return QStringLiteral("Pending Sectors");
  case 198: return QStringLiteral("Offline Uncorrectable");
  case 199: return QStringLiteral("UDMA CRC Errors");
  case 200: return QStringLiteral("Multi-Zone Error Rate");
  case 201: return QStringLiteral("Soft Read Error Rate");
  case 202: return QStringLiteral("Data Address Mark Errors");
  case 203: return QStringLiteral("Run Out Cancel");
  case 204: return QStringLiteral("Soft ECC Correction");
  case 205: return QStringLiteral("Thermal Asperity Rate");
  case 206: return QStringLiteral("Flying Height");
  case 207: return QStringLiteral("Spin High Current");
  case 208: return QStringLiteral("Spin Buzz");
  case 209: return QStringLiteral("Offline Seek Performance");
  case 220: return QStringLiteral("Disk Shift");
  case 222: return QStringLiteral("Loaded Hours");
  case 223: return QStringLiteral("Load Retries");
  case 224: return QStringLiteral("Load Friction");
  case 225: return QStringLiteral("Load-In Time");
  case 240: return QStringLiteral("Head Flying Hours");
  case 241: return QStringLiteral("Total LBAs Written");
  case 242: return QStringLiteral("Total LBAs Read");
  case 250: return QStringLiteral("Read Error Retry Rate");
  case 254: return QStringLiteral("Free Fall Protection");
  default: return QString();
  }
}

QString prettifyAtaAttributeName(const QString &raw)
{
  QString text = raw;
  text.replace(QLatin1Char('_'), QLatin1Char(' '));
  text.replace(QLatin1Char('-'), QLatin1Char(' '));
  text = text.simplified();
  if (!text.isEmpty())
    text.replace(0, 1, text.left(1).toUpper());
  return text;
}

QJsonArray parseAtaAttributes(const QVariant &value, int *failingCount,
                              int *reportedCount)
{
  if (failingCount != nullptr)
    *failingCount = 0;
  if (reportedCount != nullptr)
    *reportedCount = 0;
  QJsonArray attributes;
  if (!value.isValid() || value.isNull())
    return attributes;
  if (value.metaType().id() != qMetaTypeId<QDBusArgument>())
    return attributes;
  const QDBusArgument array = value.value<QDBusArgument>();
  if (array.currentType() != QDBusArgument::ArrayType)
    return attributes;
  array.beginArray();
  while (!array.atEnd()) {
    array.beginStructure();
    uchar id = 0;
    QString name;
    ushort flags = 0;
    qint32 current = -1;
    qint32 worst = -1;
    qint32 threshold = -1;
    qlonglong pretty = 0;
    qint32 prettyUnit = 0;
    QVariantMap expansion;
    array >> id >> name >> flags >> current >> worst >> threshold >> pretty >>
        prettyUnit >> expansion;
    Q_UNUSED(expansion);
    array.endStructure();

    const bool failing = threshold > 0 && current >= 0 && current <= threshold;
    if (failing && failingCount != nullptr)
      *failingCount += 1;
    if (reportedCount != nullptr)
      *reportedCount += 1;
    QJsonObject row;
    QString label = ataAttributeLabel(int(id));
    if (label.isEmpty()) {
      label = name.isEmpty() ? QString::number(int(id))
                             : prettifyAtaAttributeName(name);
    }
    row.insert(QStringLiteral("id"), int(id));
    row.insert(QStringLiteral("name"), label);
    row.insert(QStringLiteral("flags"), int(flags));
    row.insert(QStringLiteral("value"),
               current >= 0 ? QJsonValue(QString::number(current)) : QJsonValue());
    row.insert(QStringLiteral("worst"),
               worst >= 0 ? QJsonValue(QString::number(worst)) : QJsonValue());
    row.insert(QStringLiteral("threshold"),
               threshold >= 0 ? QJsonValue(QString::number(threshold)) : QJsonValue());
    row.insert(QStringLiteral("pretty"), QString::number(pretty));
    row.insert(QStringLiteral("prettyUnit"), int(prettyUnit));
    QString prettyText;
    if (prettyUnit == 1) {
      prettyText = QString::number(pretty);
    } else if (prettyUnit == 2) {
      prettyText = QString::number(pretty) + QStringLiteral(" ms");
    } else if (prettyUnit == 3) {
      prettyText = QString::number(pretty) +
                   (qAbs(pretty) == 1 ? QStringLiteral(" sector")
                                      : QStringLiteral(" sectors"));
    } else if (prettyUnit == 4) {
      prettyText = formatCelsius(double(pretty) / 1000.0);
    }
    row.insert(QStringLiteral("prettyText"),
               prettyText.isEmpty() ? QJsonValue() : QJsonValue(prettyText));
    row.insert(QStringLiteral("failing"), failing);
    attributes.append(row);
  }
  array.endArray();
  return attributes;
}

struct NvmeAttributeDetails {
  QJsonArray attributes;
  std::optional<qulonglong> percentUsed;
  std::optional<qulonglong> availableSpare;
  std::optional<qulonglong> availableSpareThreshold;
  std::optional<qulonglong> mediaErrors;
};

NvmeAttributeDetails parseNvmeAttributes(const QVariantMap &attrs)
{
  NvmeAttributeDetails details;
  struct Spec {
    const char *key;
    const char *label;
    const char *unit;
  };
  static const Spec specs[] = {
      {"avail_spare", "Available Spare", "%"},
      {"spare_thresh", "Available Spare Threshold", "%"},
      {"percent_used", "Wear Used", "%"},
      {"total_data_read", "Data Read", "bytes"},
      {"total_data_written", "Data Written", "bytes"},
      {"ctrl_busy_time", "Controller Busy Time", "min"},
      {"power_cycles", "Power Cycles", ""},
      {"unsafe_shutdowns", "Unsafe Shutdowns", ""},
      {"media_errors", "Media and Data Integrity Errors", ""},
      {"num_err_log_entries", "Error Log Entries", ""},
      {"wctemp", "Warning Temperature Threshold", "K"},
      {"cctemp", "Critical Temperature Threshold", "K"},
      {"warning_temp_time", "Warning Temperature Time", "min"},
      {"critical_temp_time", "Critical Temperature Time", "min"},
  };
  QSet<QString> known;
  const auto valueText = [&attrs](const QString &key) -> QJsonValue {
    if (!attrs.contains(key))
      return QJsonValue();
    const QVariant value = attrs.value(key);
    if (!value.isValid() || value.isNull())
      return QJsonValue();
    bool ok = false;
    qulonglong number = 0;
    if (value.metaType().id() == qMetaTypeId<QDBusArgument>()) {
      QDBusArgument arg = value.value<QDBusArgument>();
      arg >> number;
      ok = true;
    } else {
      number = value.toULongLong(&ok);
    }
    if (ok)
      return QJsonValue(QString::number(number));
    const QString text = variantText(value).trimmed();
    if (text.isEmpty())
      return QJsonValue();
    return QJsonValue(text);
  };
  // The raw sensor array is noisy and duplicates the main temperature
  // reading. Keep it out of the attribute rows without exposing an orphan
  // unknown field.
  known.insert(QStringLiteral("temp_sensors"));
  for (const Spec &spec : specs) {
    const QString key = QString::fromLatin1(spec.key);
    known.insert(key);
    const bool present = attrs.contains(key) && valueText(key).isString();
    const QJsonValue value = valueText(key);
    QJsonObject row;
    row.insert(QStringLiteral("id"), key);
    row.insert(QStringLiteral("name"), QString::fromLatin1(spec.label));
    row.insert(QStringLiteral("value"), present ? value : QJsonValue());
    row.insert(QStringLiteral("present"), present);
    row.insert(QStringLiteral("unit"), QString::fromLatin1(spec.unit));
    details.attributes.append(row);
  }
  for (auto it = attrs.constBegin(); it != attrs.constEnd(); ++it) {
    if (known.contains(it.key()))
      continue;
    const QJsonValue value = valueText(it.key());
    if (value.isNull())
      continue;
    QJsonObject row;
    row.insert(QStringLiteral("id"), it.key());
    row.insert(QStringLiteral("name"), it.key());
    row.insert(QStringLiteral("value"), value);
    row.insert(QStringLiteral("present"), true);
    row.insert(QStringLiteral("unit"), QString());
    details.attributes.append(row);
  }

  const auto number = [&attrs](const char *key) -> std::optional<qulonglong> {
    return unsignedProperty(attrs, QString::fromLatin1(key));
  };
  details.availableSpare = number("avail_spare");
  details.availableSpareThreshold = number("spare_thresh");
  details.percentUsed = number("percent_used");
  details.mediaErrors = number("media_errors");
  return details;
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

bool gvfsUriMatches(const QString &rootUri, const QString &uri) {
  QString root = rootUri;
  while (root.endsWith(QLatin1Char('/')))
    root.chop(1);
  QString requested = uri;
  while (requested.endsWith(QLatin1Char('/')))
    requested.chop(1);
  return !requested.isEmpty() &&
         (root == requested || root.startsWith(requested + QLatin1Char('/')));
}

QString gvfsMountPathNow(GVolumeMonitor *monitor, const QString &uri) {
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

void gvfsMountReady(GVolumeMonitor *, GMount *mount, gpointer data) {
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

void gvfsAskPassword(GMountOperation *operation, gchar *, gchar *defaultUser,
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

void gvfsMountFinished(GObject *source, GAsyncResult *result, gpointer data) {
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

void gvfsUnmountFinished(GObject *source, GAsyncResult *result, gpointer data) {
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


} // namespace

struct DeviceService::Impl {
  struct HealthDetailCache {
    QString sample;
    QJsonObject detail;
  };
  EventSink events;
  AdminSession admin;
  QObject monitorContext;
  GVolumeMonitor *monitor = nullptr;
  UDisksWatcher *udisks = nullptr;
  QSocketNotifier *mountInfoNotifier = nullptr;
  int mountInfoFd = -1;
  QHash<QString, HealthDetailCache> healthCache;

  void emitDevicesChanged() {
    if (events)
      events(QJsonObject{
          {QStringLiteral("event"), QStringLiteral("devicesChanged")}});
  }

  static void deviceChanged(gpointer data) {
    static_cast<Impl *>(data)->emitDevicesChanged();
  }

  explicit Impl(EventSink sink) : events(std::move(sink)) {
    admin.events = events;
    udisks = new UDisksWatcher(&monitorContext);
    QObject::connect(udisks, &UDisksWatcher::changed, &monitorContext,
                     [this] { emitDevicesChanged(); });
    mountInfoFd = ::open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC);
    if (mountInfoFd >= 0) {
      mountInfoNotifier =
          new QSocketNotifier(mountInfoFd, QSocketNotifier::Exception,
                              &monitorContext);
      QObject::connect(mountInfoNotifier, &QSocketNotifier::activated,
                       &monitorContext, [this] {
                         if (mountInfoFd >= 0)
                           ::lseek(mountInfoFd, 0, SEEK_SET);
                         emitDevicesChanged();
                       });
    }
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
    if (mountInfoFd >= 0) {
      ::close(mountInfoFd);
      mountInfoFd = -1;
    }
  }
};

DeviceService::DeviceService(EventSink events)
    : _impl(std::make_unique<Impl>(std::move(events))) {}

DeviceService::~DeviceService() = default;

bool DeviceService::isAdminPath(const QString &path) {
  QString relative;
  return adminRelativePath(path, &relative);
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
}

Reply DeviceService::diagnostics(const CancelToken &cancel)
{
  QStringList schemes;
  bool available = false;
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The diagnostics read was cancelled"));
  const NetworkSnapshot snapshot = onMonitorThread(
      [this] { return networkSnapshot(_impl->volumeMonitor()); },
      &_impl->monitorContext);
  available = snapshot.available;
  schemes = snapshot.schemes;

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
  glib.state = QStringLiteral("healthy");
  glib.version = QStringLiteral("%1.%2.%3")
                     .arg(glib_major_version)
                     .arg(glib_minor_version)
                     .arg(glib_micro_version);
  glib.message = QStringLiteral("Desktop entries and application launching available.");
  glib.details = {QStringLiteral("The Open with menu and application picker use GIO.")};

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
      vips.details = {QStringLiteral("Image previews and thumbnails are decoded in-process.")};
  } else {
      vips.state = QStringLiteral("missing");
      vips.cause = QStringLiteral("missing-dependency");
      vips.message = QStringLiteral("The image thumbnail backend is unavailable.");
      vips.details = {QStringLiteral("This build was made without libvips.")};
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
          "Video thumbnails and audio cover art are decoded in-process.")};
  } else {
      mediaThumbs.state = QStringLiteral("missing");
      mediaThumbs.cause = QStringLiteral("missing-dependency");
      mediaThumbs.message = QStringLiteral("The media thumbnail backend is unavailable.");
      mediaThumbs.details = {QStringLiteral("This build was made without libffmpegthumbnailer.")};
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

  // One UDisks2 inventory feeds both sections, so mounting does not
  // reclassify a USB volume as a fixed disk.
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  QHash<QString, BlockInfo> blockInfo;
  const QJsonArray unmounted =
      unmountedDevices(cancel, &blockInfo, snapshot);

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
  QSet<QString> mountedPaths;
  // Read mount names before probing capacity. QStorageInfo::mountedVolumes
  // calls statfs on every mount, so an unavailable kernel share can hold
  // inventory and shutdown inside the kernel.
  const QVector<MountEntry> mounts = mountEntries();
  const auto appendMounted = [&](const QString &mount, const QString &devicePath,
                                 const QString &fsType, bool network,
                                 const QStorageInfo &storage) {
    if (mount.isEmpty() || mountedPaths.contains(mount))
      return;
    mountedPaths.insert(mount);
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
    device.insert(QStringLiteral("fstype"), fsType);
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
  };
  for (const MountEntry &entry : mounts) {
    if (cancel.cancelled())
      break;
    const QString mount = QDir::cleanPath(entry.mountPoint);
    const QByteArray type = entry.fsType.toLatin1();
    if (mount.isEmpty() || systemMount(mount, type))
      continue;
    const bool network = networkFilesystem(type);
    const QStorageInfo storage = network ? QStorageInfo() : QStorageInfo(mount);
    if (!network && (!storage.isValid() || !storage.isReady() || storage.rootPath() != mount))
      continue;
    appendMounted(mount, entry.source, entry.fsType, network, storage);
  }
  // UDisks2 reports mounts the kernel table may not expose to this process
  // (for example a fake service or a namespaced mount). Show the same rows.
  for (const UDisksBlockInfo &block : snapshot.blocks) {
    if (cancel.cancelled())
      break;
    for (const QString &mountPoint : block.mountPoints) {
      if (!mountPoint.startsWith(QLatin1Char('/')))
        continue;
      const QString mount = QDir::cleanPath(mountPoint);
      if (mount.isEmpty() || systemMount(mount, block.idType.toLatin1()))
        continue;
      const QStorageInfo storage(mount);
      appendMounted(mount, block.device, block.idType, false, storage);
    }
  }

  for (const QJsonValue &value : unmounted) {
    const QJsonObject device = value.toObject();
    const QString path = device.value(QStringLiteral("device")).toString();
    if (path.isEmpty() || mountedDevices.contains(canonicalBlockPath(path)))
      continue;
    devices.append(device);
  }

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

  QJsonObject result{
      {QStringLiteral("places"), standardPlaces(cancel)},
      {QStringLiteral("devices"), devices},
  };
  if (trashHasEntries)
    result.insert(QStringLiteral("trashEmpty"), !trashHasEntries());
  return Reply::ok(result);
}

// The drive Properties popup is fed from UDisks2 block/drive properties,
// sysfs hardware facts and QStorageInfo for live usage.
Reply DeviceService::deviceInfo(const QJsonObject &request,
                                const CancelToken &cancel) {
  const QString requested =
      request.value(QStringLiteral("device")).toString().trimmed();
  const QString mountHint =
      request.value(QStringLiteral("path")).toString().trimmed();
  if (requested.isEmpty() && mountHint.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A drive is required"));

  QJsonArray lines;
  // Rows with an empty value are left out.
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
  ResolvedHealthTarget healthTarget;
  healthTarget.state = QStringLiteral("unsupported");
  healthTarget.reason = QStringLiteral("SMART health is only available for local drives.");

  if (requested.contains(QStringLiteral("://"))) {
    add(QStringLiteral("Type"), QStringLiteral("Portable or network volume"));
    add(QStringLiteral("Address"), requested);
    add(QStringLiteral("Mounted at"), mountPath);
  } else {
    const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
    healthTarget = healthTargetForReference(snapshot, requested);
    if (healthTarget.state == QLatin1String("unavailable") &&
        snapshot.blocks.isEmpty() && snapshot.drives.isEmpty() &&
        !QDBusConnection::systemBus().isConnected()) {
      healthTarget.reason =
          QStringLiteral("UDisks2 is not available on the system bus.");
    }
    const int index = findBlockIndex(snapshot, requested);
    const UDisksBlockInfo block =
        index >= 0 ? snapshot.blocks.at(index) : UDisksBlockInfo{};
    const UDisksDriveInfo drive = snapshot.drives.value(block.drivePath);
    const QString nodePath = block.device.isEmpty()
                                 ? canonicalBlockPath(requested)
                                 : block.device;
    const QString name = QFileInfo(nodePath).fileName();
    if (name.isEmpty())
      return Reply::fail(QStringLiteral("invalid-argument"),
                         QStringLiteral("A drive is required"));
    const QString sys = QStringLiteral("/sys/class/block/") + name;

    QString label = block.label;
    if (label.isEmpty())
      label = block.partLabel;
    title = !label.isEmpty() ? label : nodePath;
    QString type;
    if (block.hasPartition)
      type = QStringLiteral("Partition");
    else if (block.hasEncrypted ||
             block.idType == QLatin1String("crypto_LUKS") ||
             (block.drivePath.isEmpty() &&
              nodePath.startsWith(QLatin1String("/dev/dm-"))))
      type = QStringLiteral("Encrypted volume");
    else if (block.hasFilesystem)
      type = QStringLiteral("Disk");
    add(QStringLiteral("Type"), type);
    add(QStringLiteral("Device"), nodePath);
    if (!drive.vendor.isEmpty() || !drive.model.isEmpty())
      add(QStringLiteral("Model"),
          (drive.vendor + QLatin1Char(' ') + drive.model).trimmed());
    add(QStringLiteral("Serial"), drive.serial);
    add(QStringLiteral("Revision"), drive.revision);
    add(QStringLiteral("Connection"), drive.connectionBus);
    const QString state = !drive.state.isEmpty()
                              ? drive.state
                              : readSys(sys + QStringLiteral("/device/state"));
    add(QStringLiteral("State"), state);
    const bool removable = block.removable || drive.removable ||
                           drive.mediaRemovable || drive.hotplug ||
                           readSys(sys + QStringLiteral("/removable")) == QLatin1String("1");
    add(QStringLiteral("Removable"), yesNo(removable));
    add(QStringLiteral("Hot-pluggable"),
        yesNo(block.hotplug || drive.hotplug));
    add(QStringLiteral("Rotational"), yesNo(drive.rotational));
    add(QStringLiteral("Read-only"),
        yesNo(block.readOnly || drive.readOnly ||
              readSys(sys + QStringLiteral("/ro")) == QLatin1String("1")));
    // sysfs always counts 512-byte sectors, whatever the drive uses.
    double sizeBytes = block.size;
    if (sizeBytes <= 0) {
      const qint64 sectors =
          readSys(sys + QStringLiteral("/size")).toLongLong();
      if (sectors > 0)
        sizeBytes = double(sectors) * 512.0;
    }
    if (sizeBytes > 0)
      add(QStringLiteral("Size"), bytesText(qint64(sizeBytes)));
    add(QStringLiteral("Filesystem"), block.idType);
    add(QStringLiteral("Label"), block.label);
    add(QStringLiteral("Partition label"), block.partLabel);
    add(QStringLiteral("UUID"), block.uuid);
    add(QStringLiteral("Partition UUID"), block.partUuid);
    const int logical = readSys(sys + QStringLiteral("/queue/logical_block_size")).toInt();
    const int physical = readSys(sys + QStringLiteral("/queue/physical_block_size")).toInt();
    if (logical > 0)
      add(QStringLiteral("Logical sector"), QString::number(logical) + " B");
    if (physical > 0)
      add(QStringLiteral("Physical sector"), QString::number(physical) + " B");
    for (const QString &candidate : block.mountPoints) {
      if (candidate.startsWith(QLatin1Char('/'))) {
        mountPath = candidate;
        break;
      }
    }
    if (mountPath.isEmpty())
      mountPath = mountPointForDevice(nodePath);
    add(QStringLiteral("Mounted at"), mountPath);
    add(QStringLiteral("Sysfs"), sys);
  }

  // Live usage comes from the mount itself, and mount options come from the
  // parsed mount table.
  const QStorageInfo storage(mountPath);
  if (!mountPath.isEmpty() && storage.isValid() && storage.isReady()) {
    add(QStringLiteral("Total size"), bytesText(storage.bytesTotal()));
    add(QStringLiteral("Free space"), bytesText(storage.bytesAvailable()));
  }
  if (!mountPath.isEmpty())
    add(QStringLiteral("Mount options"), mountOptionsForPath(mountPath));

  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The drive probe was cancelled"));
  return Reply::ok(QJsonObject{
      {QStringLiteral("title"), title.isEmpty() ? requested : title},
      {QStringLiteral("device"), requested},
      {QStringLiteral("lines"), lines},
      {QStringLiteral("health"), healthTargetJson(healthTarget)},
  });
}

Reply DeviceService::deviceHealth(const QJsonObject &request,
                                 const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART health request was cancelled"));
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART health request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  } else if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  }
  return Reply::ok(result);
}

Reply DeviceService::deviceHealthAttributes(const QJsonObject &request,
                                            const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART attribute request was cancelled"));
  QJsonObject detail = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART attribute request was cancelled"));
  if (detail.value(QStringLiteral("state")).toString() != QLatin1String("ok")) {
    if (detail.value(QStringLiteral("state")).toString() == QLatin1String("unavailable"))
      _impl->healthCache.remove(context.drive);
    return Reply::ok(detail);
  }
  const QString sample = detail.value(QStringLiteral("sampleUpdated")).toString();

  if (context.family == QLatin1String("ata")) {
    QVariantMap options;
    // Do not spin up a sleeping disk only to show its attributes.
    options.insert(QStringLiteral("nowakeup"), true);
    const UDisksReply reply = callUDisks(
        context.drive, QString::fromLatin1(kUDisksAtaInterface),
        QStringLiteral("SmartGetAttributes"),
        QVariantList{QVariant::fromValue(options)}, cancel, 10000);
    if (cancel.cancelled() || reply.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART attribute request was cancelled"));
    if (!reply.ok) {
      QJsonObject failure = healthErrorResult(
          context, reply, QStringLiteral("Could not read SMART attributes."));
      if (failure.value(QStringLiteral("state")).toString() ==
          QLatin1String("unavailable"))
        _impl->healthCache.remove(context.drive);
      return Reply::ok(failure);
    }
    int failingCount = 0;
    int reportedCount = 0;
    const QVariant attributeValue = reply.arguments.isEmpty()
                                        ? QVariant()
                                        : reply.arguments.at(0);
    detail.insert(QStringLiteral("attributes"),
                  parseAtaAttributes(attributeValue, &failingCount, &reportedCount));
    detail.insert(QStringLiteral("failingAttributeCount"),
                  QString::number(failingCount));

    // The attribute table can disagree with the summary properties. The worse
    // of the two decides the status.
    const qlonglong propertyFailing =
        detail.value(QStringLiteral("failingAttributes")).toString().toLongLong();
    const qlonglong badSectors =
        detail.value(QStringLiteral("badSectors")).toString().toLongLong();
    const qlonglong failedPast =
        detail.value(QStringLiteral("failingAttributesInPast")).toString().toLongLong();
    QString status = detail.value(QStringLiteral("status")).toString();
    QString statusText = detail.value(QStringLiteral("statusText")).toString();
    QString message = detail.value(QStringLiteral("message")).toString();
    if (sample.isEmpty()) {
      status = QStringLiteral("unknown");
      statusText = QStringLiteral("Unknown");
      message = QStringLiteral("SMART data has not been sampled yet.");
    } else if (status == QLatin1String("failing") || propertyFailing > 0 ||
               failingCount > 0) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports failing attributes.");
    } else if (badSectors > 0 || failedPast > 0) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("SMART reports bad sectors or past attribute failures.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    detail.insert(QStringLiteral("status"), status);
    detail.insert(QStringLiteral("statusText"), statusText);
    detail.insert(QStringLiteral("message"), message);
  } else {
    const UDisksReply reply = callUDisks(
        context.drive, QString::fromLatin1(kUDisksNvmeInterface),
        QStringLiteral("SmartGetAttributes"),
        QVariantList{QVariant::fromValue(QVariantMap{})}, cancel, 10000);
    if (cancel.cancelled() || reply.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART attribute request was cancelled"));
    if (!reply.ok) {
      QJsonObject failure = healthErrorResult(
          context, reply, QStringLiteral("Could not read SMART attributes."));
      if (failure.value(QStringLiteral("state")).toString() ==
          QLatin1String("unavailable"))
        _impl->healthCache.remove(context.drive);
      return Reply::ok(failure);
    }
    const QVariantMap attrs = reply.arguments.isEmpty()
                                  ? QVariantMap()
                                  : parsePropertyMap(reply.arguments.at(0));
    const NvmeAttributeDetails parsed = parseNvmeAttributes(attrs);
    detail.insert(QStringLiteral("attributes"), parsed.attributes);
    if (parsed.percentUsed)
      detail.insert(QStringLiteral("wearUsed"),
                    QString::number(*parsed.percentUsed) + QStringLiteral("%"));
    if (parsed.availableSpare)
      detail.insert(QStringLiteral("availableSpare"),
                    QString::number(*parsed.availableSpare) + QStringLiteral("%"));
    if (parsed.availableSpareThreshold)
      detail.insert(QStringLiteral("availableSpareThreshold"),
                    QString::number(*parsed.availableSpareThreshold) +
                        QStringLiteral("%"));
    if (parsed.mediaErrors)
      detail.insert(QStringLiteral("mediaErrors"),
                    QString::number(*parsed.mediaErrors));

    QString status = detail.value(QStringLiteral("status")).toString();
    QString statusText = detail.value(QStringLiteral("statusText")).toString();
    QString message = detail.value(QStringLiteral("message")).toString();
    const QJsonValue warnings = detail.value(QStringLiteral("criticalWarnings"));
    if (sample.isEmpty()) {
      status = QStringLiteral("unknown");
      statusText = QStringLiteral("Unknown");
      message = QStringLiteral("SMART data has not been sampled yet.");
    } else if (warnings.isArray() && !warnings.toArray().isEmpty()) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports critical warnings.");
    } else if (parsed.availableSpare && parsed.availableSpareThreshold &&
               *parsed.availableSpare < *parsed.availableSpareThreshold) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("Available spare is below its threshold.");
    } else if (parsed.mediaErrors && *parsed.mediaErrors > 0) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("SMART reports media errors.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    detail.insert(QStringLiteral("status"), status);
    detail.insert(QStringLiteral("statusText"), statusText);
    detail.insert(QStringLiteral("message"), message);
  }

  detail.insert(QStringLiteral("metrics"), healthMetrics(detail));
  // Keep a bounded cache of details for the last sample of each drive.
  DeviceService::Impl::HealthDetailCache cacheEntry;
  cacheEntry.sample = sample;
  cacheEntry.detail = detail;
  _impl->healthCache.insert(context.drive, cacheEntry);
  if (_impl->healthCache.size() > 32)
    _impl->healthCache.erase(_impl->healthCache.begin());
  return Reply::ok(detail);
}

Reply DeviceService::deviceHealthRefresh(const QJsonObject &request,
                                         const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  if (context.state != QLatin1String("ready")) {
    QJsonObject result = healthBaseResult(context, context.state,
                                          context.reason.isEmpty()
                                              ? QStringLiteral("SMART is not supported for this drive.")
                                              : context.reason);
    result.insert(QStringLiteral("message"), result.value(QStringLiteral("reason")));
    return Reply::ok(result);
  }
  if (context.family != QLatin1String("ata") &&
      context.family != QLatin1String("nvme")) {
    QJsonObject result = readHealthOverview(context, cancel);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART refresh request was cancelled"));
    return Reply::ok(result);
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), true);
  if (context.family == QLatin1String("ata"))
    options.insert(QStringLiteral("nowakeup"), true);
  const QString interfaceName = context.family == QLatin1String("ata")
                                    ? QString::fromLatin1(kUDisksAtaInterface)
                                    : QString::fromLatin1(kUDisksNvmeInterface);
  const UDisksReply reply = callUDisks(
      context.drive, interfaceName, QStringLiteral("SmartUpdate"),
      QVariantList{QVariant::fromValue(options)}, cancel, 15000);
  if (cancel.cancelled() || reply.cancelled)
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  if (!reply.ok)
    return Reply::ok(healthErrorResult(
        context, reply, QStringLiteral("Could not update SMART data.")));
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  } else if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  }
  result.insert(QStringLiteral("refreshed"), true);
  return Reply::ok(result);
}

Reply DeviceService::deviceHealthSample(const QJsonObject &request,
                                        const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  if (context.family != QLatin1String("nvme")) {
    if (context.family == QLatin1String("ata")) {
      QJsonObject result = healthBaseResult(
          context, QStringLiteral("unsupported"),
          QStringLiteral("One-second hardware sampling is only available for NVMe drives."));
      return Reply::ok(result);
    }
    QJsonObject result = readHealthOverview(context, cancel);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The NVMe sample request was cancelled"));
    return Reply::ok(result);
  }
  if (context.state != QLatin1String("ready")) {
    QJsonObject result = healthBaseResult(context, context.state, context.reason);
    return Reply::ok(result);
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), true);
  const UDisksReply reply = callUDisks(
      context.drive, QString::fromLatin1(kUDisksNvmeInterface),
      QStringLiteral("SmartUpdate"),
      QVariantList{QVariant::fromValue(options)}, cancel, 10000);
  if (cancel.cancelled() || reply.cancelled)
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  if (!reply.ok) {
    QJsonObject result = healthErrorResult(
        context, reply, QStringLiteral("Could not sample NVMe SMART data."));
    if (result.value(QStringLiteral("state")).toString() ==
        QLatin1String("permission-denied")) {
      const QString reason = QStringLiteral(
          "NVMe hardware sampling was denied or requires interactive authorization.");
      result.insert(QStringLiteral("reason"), reason);
      result.insert(QStringLiteral("message"), reason);
      result.insert(QStringLiteral("samplingDenied"), true);
    }
    if (result.value(QStringLiteral("state")).toString() ==
        QLatin1String("unavailable"))
      _impl->healthCache.remove(context.drive);
    return Reply::ok(result);
  }
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  } else if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  }
  result.insert(QStringLiteral("sampled"), true);
  return Reply::ok(result);
}

// ------------------------------------------------------------ mount point D-Bus types
//
// QtDBus needs registered meta types with explicit signatures to marshal
// structs and arrays of structs in UDisks2 and systemd method calls.

struct MountPointFstabItem {
  QString type;
  QVariantMap properties;
};
struct MountPointSystemdProperty {
  QString name;
  QDBusVariant value;
};
using MountPointSystemdProperties = QList<MountPointSystemdProperty>;
struct MountPointAuxUnit {
  QString name;
  MountPointSystemdProperties properties;
};
using MountPointAuxUnits = QList<MountPointAuxUnit>;

Q_DECLARE_METATYPE(MountPointFstabItem)
Q_DECLARE_METATYPE(MountPointSystemdProperty)
Q_DECLARE_METATYPE(MountPointSystemdProperties)
Q_DECLARE_METATYPE(MountPointAuxUnit)
Q_DECLARE_METATYPE(MountPointAuxUnits)

QDBusArgument &operator<<(QDBusArgument &arg, const MountPointFstabItem &item)
{
  arg.beginStructure();
  arg << item.type << item.properties;
  arg.endStructure();
  return arg;
}
const QDBusArgument &operator>>(const QDBusArgument &arg, MountPointFstabItem &item)
{
  arg.beginStructure();
  arg >> item.type >> item.properties;
  arg.endStructure();
  return arg;
}
QDBusArgument &operator<<(QDBusArgument &arg, const MountPointSystemdProperty &prop)
{
  arg.beginStructure();
  arg << prop.name << prop.value;
  arg.endStructure();
  return arg;
}
const QDBusArgument &operator>>(const QDBusArgument &arg, MountPointSystemdProperty &prop)
{
  arg.beginStructure();
  arg >> prop.name >> prop.value;
  arg.endStructure();
  return arg;
}
QDBusArgument &operator<<(QDBusArgument &arg, const MountPointAuxUnit &aux)
{
  arg.beginStructure();
  arg << aux.name << aux.properties;
  arg.endStructure();
  return arg;
}
const QDBusArgument &operator>>(const QDBusArgument &arg, MountPointAuxUnit &aux)
{
  arg.beginStructure();
  arg >> aux.name >> aux.properties;
  arg.endStructure();
  return arg;
}

void registerMountPointDBusTypes()
{
  static const bool done = [] {
    qDBusRegisterMetaType<MountPointFstabItem>();
    qDBusRegisterMetaType<MountPointSystemdProperty>();
    qDBusRegisterMetaType<MountPointSystemdProperties>();
    qDBusRegisterMetaType<MountPointAuxUnit>();
    qDBusRegisterMetaType<MountPointAuxUnits>();
    QDBusMetaType::registerCustomType(QMetaType::fromType<MountPointFstabItem>(), "(sa{sv})");
    QDBusMetaType::registerCustomType(QMetaType::fromType<MountPointSystemdProperty>(), "(sv)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<MountPointSystemdProperties>(), "a(sv)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<MountPointAuxUnit>(), "(sa(sv))");
    QDBusMetaType::registerCustomType(QMetaType::fromType<MountPointAuxUnits>(), "a(sa(sv))");
    return true;
  }();
  Q_UNUSED(done);
}

namespace {

constexpr const char *kSystemdService = "org.freedesktop.systemd1";
constexpr const char *kSystemdRoot = "/org/freedesktop/systemd1";
constexpr const char *kSystemdManagerInterface = "org.freedesktop.systemd1.Manager";
constexpr const char *kSystemdUnitInterface = "org.freedesktop.systemd1.Unit";
constexpr const char *kSystemdMountInterface = "org.freedesktop.systemd1.Mount";
constexpr const char *kSystemdAutomountInterface = "org.freedesktop.systemd1.Automount";
constexpr const char *kDBusPropertiesInterface = "org.freedesktop.DBus.Properties";
constexpr const char *kDBusService = "org.freedesktop.DBus";
constexpr const char *kDBusRoot = "/org/freedesktop/DBus";
constexpr const char *kDBusInterface = "org.freedesktop.DBus";

int envTimeout(const char *name, int fallback)
{
  bool ok = false;
  const int value = qEnvironmentVariableIntValue(name, &ok);
  return ok && value >= 10 ? value : fallback;
}

int mountAuthTimeout()
{
  return envTimeout("VB_FILE_MANAGER_MOUNT_TIMEOUT_MS", 180000);
}

int mountJobTimeout()
{
  return envTimeout("VB_FILE_MANAGER_MOUNT_JOB_TIMEOUT_MS", 55000);
}

struct DBusCallResult {
  bool ok = false;
  bool cancelled = false;
  bool timedOut = false;
  QString errorName;
  QString error;
  QVariantList args;
};

DBusCallResult callDBusAsync(const QString &service, const QString &path,
                             const QString &interface, const QString &method,
                             const QVariantList &arguments, int timeoutMs,
                             const CancelToken *cancel = nullptr,
                             bool allowCancellation = false)
{
  DBusCallResult result;
  if (!QDBusConnection::systemBus().isConnected()) {
    result.errorName = QStringLiteral("org.freedesktop.DBus.Error.Disconnected");
    result.error = QStringLiteral("The system bus is not available");
    return result;
  }
  if (allowCancellation && cancel != nullptr
      && (cancel->cancelled() || QThread::currentThread()->isInterruptionRequested())) {
    result.cancelled = true;
    result.error = QStringLiteral("The request was cancelled");
    return result;
  }
  QDBusMessage message = QDBusMessage::createMethodCall(service, path, interface, method);
  message.setArguments(arguments);
  // systemd's polkit checks refuse interactive prompts unless the D-Bus
  // caller opts in with this flag.  UDisks2 still honors its own
  // auth.no_user_interaction option for its configuration methods.
  message.setInteractiveAuthorizationAllowed(true);
  QDBusPendingCall pending = QDBusConnection::systemBus().asyncCall(message, timeoutMs);
  QElapsedTimer timer;
  timer.start();
  while (!pending.isFinished()) {
    if (allowCancellation
        && ((cancel != nullptr && cancel->cancelled())
            || QThread::currentThread()->isInterruptionRequested())) {
      result.cancelled = true;
      result.error = QStringLiteral("The request was cancelled");
      return result;
    }
    if (timer.elapsed() >= timeoutMs) {
      result.timedOut = true;
      result.errorName = QStringLiteral("org.freedesktop.DBus.Error.NoReply");
      result.error = QStringLiteral("The request timed out");
      return result;
    }
    QThread::msleep(10);
  }
  if (pending.isError()) {
    const QDBusError error = pending.error();
    result.errorName = error.name();
    result.error = error.message().trimmed();
    if (result.error.isEmpty())
      result.error = result.errorName;
    if (result.error.isEmpty())
      result.error = QStringLiteral("The system request failed");
    if (result.errorName.contains(QLatin1String("NoReply"), Qt::CaseInsensitive)
        || result.errorName.contains(QLatin1String("Timeout"), Qt::CaseInsensitive)
        || result.error.contains(QLatin1String("timed out"), Qt::CaseInsensitive))
      result.timedOut = true;
    return result;
  }
  const QDBusMessage reply = pending.reply();
  if (reply.type() == QDBusMessage::ErrorMessage) {
    result.errorName = reply.errorName();
    result.error = reply.errorMessage().trimmed();
    if (result.error.isEmpty())
      result.error = result.errorName;
    return result;
  }
  if (reply.type() != QDBusMessage::ReplyMessage) {
    result.error = QStringLiteral("The system request returned no answer");
    return result;
  }
  result.ok = true;
  result.args = reply.arguments();
  return result;
}

struct ClassifiedDBusError {
  QString code;
  QString message;
  bool authorization = false;
  bool timeout = false;
  bool dismissed = false;
  bool denied = false;
  bool busy = false;
};

ClassifiedDBusError classifyDBusError(const DBusCallResult &reply,
                                      const QString &stage,
                                      const QString &fallback)
{
  ClassifiedDBusError out;
  const QString name = reply.errorName;
  const QString text = reply.error;
  const auto containsAny = [](const QString &haystack, std::initializer_list<const char *> needles) {
    for (const char *needle : needles) {
      if (haystack.contains(QString::fromLatin1(needle), Qt::CaseInsensitive))
        return true;
    }
    return false;
  };
  if (containsAny(name, {"Cancelled", "Canceled", "Dismissed"})
      || containsAny(text, {"dismissed", "cancelled", "canceled", "authentication dialog was closed"})) {
    out.code = QStringLiteral("authorization-dismissed");
    out.message = QStringLiteral("Authorization was dismissed.");
    out.authorization = true;
    out.dismissed = true;
    return out;
  }
  if (reply.timedOut
      || containsAny(name, {"NoReply", "Timeout", "TimedOut"})
      || containsAny(text, {"timed out", "timeout"})) {
    out.code = QStringLiteral("timeout");
    out.message = QStringLiteral("The request timed out while waiting for authorization or the system service.");
    out.timeout = true;
    return out;
  }
  if (containsAny(name, {"AccessDenied", "NotAuthorized", "NotAuthorised", "AuthFailed",
                        "PermissionDenied", "PolicyKit"})
      || containsAny(text, {"not authorized", "not authorised", "permission denied", "access denied",
                            "authentication is required", "interactive authentication",
                            "authentication required", "authorization failed"})) {
    out.code = QStringLiteral("authorization-denied");
    out.message = QStringLiteral("Authorization was denied.");
    out.authorization = true;
    out.denied = true;
    return out;
  }
  if (containsAny(name, {"ServiceUnknown", "Disconnected", "NoServer"})
      || containsAny(text, {"not available on the system bus", "service unknown"})) {
    out.code = QStringLiteral("unavailable");
    out.message = QStringLiteral("UDisks2 or systemd is not available on the system bus.");
    return out;
  }
  if ((stage == QLatin1String("config") || stage == QLatin1String("unmount"))
      && (containsAny(name, {"UnknownObject", "DeviceNotFound", "NoSuchDevice"})
          || containsAny(text, {"no longer available", "device not found", "unknown object"}))) {
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("The selected device is no longer available.");
    return out;
  }
  if (containsAny(name, {"DeviceBusy"}) || containsAny(text, {"busy"})) {
    out.busy = true;
    if (stage == QLatin1String("unmount")) {
      out.code = QStringLiteral("unmount-failed");
      out.message = QStringLiteral("The device is busy.");
    } else {
      out.code = QStringLiteral("busy");
      out.message = QStringLiteral("The device is busy.");
    }
    return out;
  }
  if (stage == QLatin1String("reload")) {
    out.code = QStringLiteral("reload-failed");
  } else if (stage == QLatin1String("mount")) {
    out.code = QStringLiteral("mount-failed");
  } else if (stage == QLatin1String("unmount")) {
    out.code = QStringLiteral("unmount-failed");
  } else if (stage == QLatin1String("config")) {
    out.code = QStringLiteral("config-failed");
  } else if (stage == QLatin1String("restore")) {
    out.code = QStringLiteral("restore-failed");
  } else {
    out.code = QStringLiteral("system-error");
  }
  out.message = text.isEmpty() ? fallback : text.left(400);
  if (out.message.isEmpty())
    out.message = fallback;
  return out;
}

QJsonObject structuredFailure(const QString &code, const QString &message,
                              bool saved, const QJsonObject &extra = {})
{
  QJsonObject result = extra;
  result.insert(QStringLiteral("ok"), false);
  result.insert(QStringLiteral("code"), code);
  result.insert(QStringLiteral("message"), message);
  result.insert(QStringLiteral("saved"), saved);
  return result;
}

Reply structuredFailureReply(const QString &code, const QString &message,
                             bool saved, const QJsonObject &extra = {})
{
  if (saved || !extra.isEmpty())
    return Reply::ok(structuredFailure(code, message, saved, extra));
  return Reply::fail(code, message);
}

QVariantMap propertyMapReply(const DBusCallResult &reply)
{
  if (!reply.ok || reply.args.isEmpty())
    return {};
  return parsePropertyMap(reply.args.at(0));
}

QString propertyText(const QVariantMap &props, const char *key)
{
  return variantText(props.value(QString::fromLatin1(key))).trimmed();
}

DBusCallResult getAllProperties(const QString &path, const QString &interface,
                                int timeoutMs, const CancelToken *cancel = nullptr,
                                bool allowCancellation = false)
{
  return callDBusAsync(QString::fromLatin1(kSystemdService), path,
                       QString::fromLatin1(kDBusPropertiesInterface),
                       QStringLiteral("GetAll"), QVariantList{interface},
                       timeoutMs, cancel, allowCancellation);
}

QByteArray nulTerminatedBytes(const QString &value)
{
  QByteArray bytes = value.toUtf8();
  bytes.append('\0');
  return bytes;
}

struct FstabEntryData {
  QString fsname;
  QString dir;
  QString fsType;
  QString opts;
  int freq = 0;
  int passno = 0;
};

bool fstabDataFromConfig(const UDisksConfigItem &item, FstabEntryData *out)
{
  if (!item.fstab || !item.valid || out == nullptr)
    return false;
  out->fsname = item.fsname;
  out->dir = item.dir;
  out->fsType = item.fsType;
  out->opts = item.opts;
  out->freq = item.freq;
  out->passno = item.passno;
  return true;
}

bool sameFstabData(const FstabEntryData &left, const FstabEntryData &right)
{
  return left.fsname == right.fsname && left.dir == right.dir
      && left.fsType == right.fsType && left.opts == right.opts
      && left.freq == right.freq && left.passno == right.passno;
}

QVariantMap fstabPropertyMap(const FstabEntryData &entry)
{
  QVariantMap props;
  props.insert(QStringLiteral("fsname"), QVariant::fromValue(nulTerminatedBytes(entry.fsname)));
  props.insert(QStringLiteral("dir"), QVariant::fromValue(nulTerminatedBytes(entry.dir)));
  props.insert(QStringLiteral("type"), QVariant::fromValue(nulTerminatedBytes(entry.fsType)));
  props.insert(QStringLiteral("opts"), QVariant::fromValue(nulTerminatedBytes(entry.opts)));
  props.insert(QStringLiteral("freq"), entry.freq);
  props.insert(QStringLiteral("passno"), entry.passno);
  return props;
}

MountPointFstabItem dbusFstabItem(const FstabEntryData &entry)
{
  MountPointFstabItem item;
  item.type = QStringLiteral("fstab");
  item.properties = fstabPropertyMap(entry);
  return item;
}

bool fstabUsesStableUuid(const QString &fsname, const QString &uuid)
{
  return fsname == mountpoint::stableFilesystemName(uuid)
      || fsname == QStringLiteral("/dev/disk/by-uuid/") + uuid;
}

struct MountConfigAnalysis {
  bool hasManaged = false;
  UDisksConfigItem managedItem;
  FstabEntryData managed;
  bool conflict = false;
  QString code;
  QString message;
};

MountConfigAnalysis analyzeMountConfig(const UDisksSnapshot &snapshot, int blockIndex,
                                       const QString &target, bool strictDevice)
{
  MountConfigAnalysis out;
  if (blockIndex < 0 || blockIndex >= snapshot.blocks.size()) {
    out.conflict = true;
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("The selected device is no longer available.");
    return out;
  }
  const UDisksBlockInfo &block = snapshot.blocks.at(blockIndex);
  if (!mountpoint::validUuid(block.uuid)) {
    out.conflict = true;
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("The filesystem needs a stable UUID.");
    return out;
  }
  // Entries written by this app carry a marker. At most one may exist, and
  // all others belong to the user.
  int selectedFstabCount = 0;
  int managedCount = 0;
  for (const UDisksConfigItem &item : block.configuration) {
    if (!item.fstab)
      continue;
    ++selectedFstabCount;
    if (!item.valid) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("An existing fstab entry for this filesystem is invalid.");
      return out;
    }
    if (mountpoint::hasManagedMarker(item.opts)) {
      ++managedCount;
      if (managedCount > 1) {
        out.conflict = true;
        out.code = QStringLiteral("fstab-conflict");
        out.message = QStringLiteral("Multiple mount configurations exist for this filesystem.");
        return out;
      }
      out.managedItem = item;
      out.hasManaged = true;
    }
  }
  if (out.hasManaged) {
    if (!fstabDataFromConfig(out.managedItem, &out.managed)) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("The saved mount configuration is invalid.");
      return out;
    }
    if (!mountpoint::validDestinationPath(out.managed.dir)) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("The saved mount path is not allowed.");
      return out;
    }
    if (out.managed.fsType != block.idType) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("The saved mount configuration no longer matches this filesystem.");
      return out;
    }
    if (!fstabUsesStableUuid(out.managed.fsname, block.uuid)) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("The saved mount configuration does not use a stable filesystem identifier.");
      return out;
    }
    mountpoint::MountSettings settings;
    QString parseError;
    if (!mountpoint::parseManagedOptions(out.managed.opts, block.idType, &settings, &parseError)) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = parseError;
      return out;
    }
  }
  // Saving must not add a second entry next to one the user wrote.
  if (strictDevice) {
    const int allowed = out.hasManaged ? 1 : 0;
    if (selectedFstabCount > allowed) {
      out.conflict = true;
      out.code = QStringLiteral("fstab-conflict");
      out.message = QStringLiteral("The filesystem is configured in /etc/fstab.");
      return out;
    }
  }
  // Look for other devices that claim the target path or this UUID.
  const QString stable = mountpoint::stableFilesystemName(block.uuid);
  const QString stablePath = QStringLiteral("/dev/disk/by-uuid/") + block.uuid;
  for (int bi = 0; bi < snapshot.blocks.size(); ++bi) {
    for (const UDisksConfigItem &item : snapshot.blocks.at(bi).configuration) {
      if (!item.fstab || !item.valid)
        continue;
      const bool sameOldManaged = out.hasManaged && bi == blockIndex
          && item.type == out.managedItem.type && item.dir == out.managedItem.dir
          && item.fsname == out.managedItem.fsname && item.opts == out.managedItem.opts
          && item.freq == out.managedItem.freq && item.passno == out.managedItem.passno;
      if (!target.isEmpty() && item.dir == target && !sameOldManaged) {
        out.conflict = true;
        out.code = QStringLiteral("fstab-conflict");
        out.message = QStringLiteral("The destination is configured in /etc/fstab.");
        return out;
      }
      if (bi != blockIndex && (item.fsname == stable || item.fsname == stablePath)) {
        out.conflict = true;
        out.code = QStringLiteral("fstab-conflict");
        out.message = QStringLiteral("The filesystem is already configured in /etc/fstab.");
        return out;
      }
    }
  }
  return out;
}

struct ResolvedMountDevice {
  bool ok = false;
  bool cancelled = false;
  int blockIndex = -1;
  UDisksBlockInfo block;
  QString stable;
  QString code;
  QString message;
};

ResolvedMountDevice resolveMountDevice(const QJsonObject &request, const CancelToken &cancel)
{
  ResolvedMountDevice out;
  const QString deviceRef = request.value(QStringLiteral("device")).toString().trimmed();
  if (!mountpoint::validDeviceReference(deviceRef)
      && !deviceRef.startsWith(QLatin1String("/org/freedesktop/UDisks2/block_devices/"))) {
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("Select an available local block device.");
    return out;
  }
  if (cancel.cancelled() || QThread::currentThread()->isInterruptionRequested()) {
    out.cancelled = true;
    out.code = QStringLiteral("cancelled");
    out.message = QStringLiteral("Mount point setup was cancelled.");
    return out;
  }
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled() || QThread::currentThread()->isInterruptionRequested()) {
    out.cancelled = true;
    out.code = QStringLiteral("cancelled");
    out.message = QStringLiteral("Mount point setup was cancelled.");
    return out;
  }
  if (snapshot.blocks.isEmpty()) {
    const DBusCallResult owner = callDBusAsync(
        QString::fromLatin1(kDBusService), QString::fromLatin1(kDBusRoot),
        QString::fromLatin1(kDBusInterface), QStringLiteral("NameHasOwner"),
        QVariantList{QStringLiteral("org.freedesktop.UDisks2")}, 3000, &cancel, true);
    if (owner.cancelled) {
      out.cancelled = true;
      out.code = QStringLiteral("cancelled");
      out.message = QStringLiteral("Mount point setup was cancelled.");
      return out;
    }
    if (!QDBusConnection::systemBus().isConnected() || !owner.ok
        || owner.args.isEmpty() || !owner.args.at(0).toBool()) {
      out.code = QStringLiteral("unavailable");
      out.message = QStringLiteral("UDisks2 is not available on the system bus.");
      return out;
    }
  }
  const int index = findBlockIndex(snapshot, deviceRef);
  if (index < 0) {
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("The selected device is no longer available.");
    return out;
  }
  const UDisksBlockInfo &block = snapshot.blocks.at(index);
  if (!block.hasFilesystem || !mountpoint::isSupportedFilesystem(block.idType)) {
    out.code = QStringLiteral("unsupported-filesystem");
    out.message = QStringLiteral("This filesystem cannot be configured here.");
    return out;
  }
  if (!mountpoint::validUuid(block.uuid)) {
    out.code = QStringLiteral("invalid-device");
    out.message = QStringLiteral("The filesystem needs a stable UUID.");
    return out;
  }
  int uuidMatches = 0;
  int deviceMatches = 0;
  const QString canonicalDevice = canonicalBlockPath(block.device);
  for (const UDisksBlockInfo &candidate : snapshot.blocks) {
    if (candidate.uuid == block.uuid)
      ++uuidMatches;
    if (!canonicalDevice.isEmpty() && canonicalBlockPath(candidate.device) == canonicalDevice)
      ++deviceMatches;
  }
  if (uuidMatches != 1 || deviceMatches > 1) {
    out.code = QStringLiteral("ambiguous-device");
    out.message = QStringLiteral("The filesystem UUID cannot identify this device uniquely.");
    return out;
  }
  const QString byUuid = QStringLiteral("/dev/disk/by-uuid/") + block.uuid;
  const QFileInfo uuidLink(byUuid);
  if (uuidLink.exists() || uuidLink.isSymLink()) {
    const QString target = canonicalBlockPath(byUuid);
    if (!target.isEmpty() && target != canonicalDevice) {
      out.code = QStringLiteral("ambiguous-device");
      out.message = QStringLiteral("The filesystem UUID cannot identify this device uniquely.");
      return out;
    }
  }
  out.ok = true;
  out.blockIndex = index;
  out.block = block;
  out.stable = mountpoint::stableFilesystemName(block.uuid);
  return out;
}

struct PathCheck {
  bool ok = true;
  QString code;
  QString message;
};

PathCheck pathFailure(const QString &code, const QString &message)
{
  PathCheck out;
  out.ok = false;
  out.code = code;
  out.message = message;
  return out;
}

PathCheck checkTrustedDestination(const QString &target, bool mountedHere)
{
  if (!mountpoint::validDestinationPath(target))
    return pathFailure(QStringLiteral("invalid-path"),
                       QStringLiteral("Choose a destination outside the system directories using ordinary directory names."));
  const QStringList parts = target.split(QLatin1Char('/'), Qt::SkipEmptyParts);
  QString prefix;
  for (int i = 0; i < parts.size(); ++i) {
    prefix += QLatin1Char('/') + parts.at(i);
    const bool leaf = i == parts.size() - 1;
    if (leaf && mountedHere)
      break;
    struct stat info {};
    const QByteArray encoded = QFile::encodeName(prefix);
    if (::lstat(encoded.constData(), &info) != 0) {
      if (leaf && errno == ENOENT)
        break;
      return pathFailure(QStringLiteral("invalid-path"),
                         QStringLiteral("Parent directory does not exist: %1").arg(prefix));
    }
    if (!S_ISDIR(info.st_mode) || info.st_uid != 0 || (info.st_mode & 0022) != 0)
      return pathFailure(QStringLiteral("invalid-path"),
                         QStringLiteral("Unsafe or symbolic mount directory: %1").arg(prefix));
    if (leaf) {
      const QDir directory(prefix);
      const QStringList entries = directory.entryList(
          QDir::AllEntries | QDir::Hidden | QDir::System | QDir::NoDotAndDotDot);
      if (!entries.isEmpty())
        return pathFailure(QStringLiteral("occupied"),
                           QStringLiteral("The mount directory is not empty."));
    }
  }
  return {};
}

PathCheck checkMoveSourcePath(const QString &path)
{
  if (!mountpoint::validMoveSourcePath(path))
    return pathFailure(QStringLiteral("unsafe-old-mount"),
                       QStringLiteral("The existing mount cannot be moved safely: %1").arg(path));
  const QStringList parts = path.split(QLatin1Char('/'), Qt::SkipEmptyParts);
  const bool runMedia = parts.size() >= 3 && parts.at(0) == QLatin1String("run")
      && parts.at(1) == QLatin1String("media");
  QString prefix;
  for (int i = 0; i < parts.size(); ++i) {
    prefix += QLatin1Char('/') + parts.at(i);
    const bool leaf = i == parts.size() - 1;
    struct stat info {};
    const QByteArray encoded = QFile::encodeName(prefix);
    if (::lstat(encoded.constData(), &info) != 0) {
      if (errno == ENOENT)
        break;
      return pathFailure(QStringLiteral("unsafe-old-mount"),
                         QStringLiteral("The existing mount cannot be moved safely: %1").arg(path));
    }
    if (!S_ISDIR(info.st_mode) || (info.st_mode & 0022) != 0)
      return pathFailure(QStringLiteral("unsafe-old-mount"),
                         QStringLiteral("The existing mount cannot be moved safely: %1").arg(path));
    if (!leaf) {
      const bool allowedOwner = info.st_uid == 0
          || (runMedia && i >= 2 && info.st_uid == geteuid());
      if (!allowedOwner)
        return pathFailure(QStringLiteral("unsafe-old-mount"),
                           QStringLiteral("The existing mount cannot be moved safely: %1").arg(path));
    }
  }
  return {};
}

bool mountSourceMatchesDevice(const MountEntry &entry, const UDisksBlockInfo &block)
{
  QString source = entry.source;
  const int bracket = source.indexOf(QLatin1Char('['));
  if (bracket > 0)
    source.truncate(bracket);
  source = source.trimmed();
  if (!source.startsWith(QLatin1String("/dev/")) || block.device.isEmpty())
    return false;
  if (source == block.device)
    return true;
  const QString canonicalSource = canonicalBlockPath(source);
  const QString canonicalDevice = canonicalBlockPath(block.device);
  return !canonicalSource.isEmpty() && canonicalSource == canonicalDevice;
}

struct MountInspection {
  bool ok = true;
  QString code;
  QString message;
  bool mountedAtTarget = false;
  bool mountedElsewhere = false;
  QString mountedPath;
  QVector<MountEntry> deviceMounts;
  QVector<MountEntry> targetMounts;
};

MountInspection inspectMountState(const QString &target, const UDisksBlockInfo &block)
{
  MountInspection out;
  const QVector<MountEntry> entries = mountEntries();
  for (const MountEntry &entry : entries) {
    const QString mountPoint = QDir::cleanPath(entry.mountPoint);
    if (mountPoint == target)
      out.targetMounts.append(entry);
    if (mountSourceMatchesDevice(entry, block))
      out.deviceMounts.append(entry);
  }
  if (out.targetMounts.size() > 1
      || (out.targetMounts.size() == 1 && !mountSourceMatchesDevice(out.targetMounts.at(0), block))) {
    out.ok = false;
    out.code = QStringLiteral("occupied");
    out.message = QStringLiteral("Another filesystem is mounted at the destination.");
    return out;
  }
  if (out.deviceMounts.size() > 1) {
    out.ok = false;
    out.code = QStringLiteral("ambiguous-mount");
    out.message = QStringLiteral("The filesystem has multiple active mounts.");
    return out;
  }
  if (out.deviceMounts.size() == 1) {
    out.mountedPath = QDir::cleanPath(out.deviceMounts.at(0).mountPoint);
    out.mountedAtTarget = out.mountedPath == target;
    out.mountedElsewhere = !out.mountedAtTarget;
  }
  return out;
}

QString restoreMountOptions(const MountEntry &entry)
{
  QStringList seen;
  QStringList tokens;
  for (const QString &source : {entry.superOptions, entry.options}) {
    for (const QString &raw : source.split(QLatin1Char(','))) {
      const QString token = raw.trimmed();
      if (token.isEmpty() || token.contains(QChar::Null)
          || token.contains(QLatin1Char('\n')) || token.contains(QLatin1Char('\r'))
          || token.contains(QLatin1Char(' ')) || token.contains(QLatin1Char('\t')))
        continue;
      if (seen.contains(token))
        continue;
      seen.append(token);
      tokens.append(token);
    }
  }
  while (tokens.size() > 1 && tokens.join(QLatin1Char(',')).size() > 2048)
    tokens.removeLast();
  return tokens.isEmpty() ? QStringLiteral("defaults") : tokens.join(QLatin1Char(','));
}

struct SystemdUnitState {
  bool ok = true;
  bool exists = false;
  bool cancelled = false;
  bool timedOut = false;
  QString errorName;
  QString error;
  QString unitPath;
  QString loadState;
  QString activeState;
  QString subState;
  QString fragmentPath;
  QString sourcePath;
  QVariantMap mountProps;
  QVariantMap automountProps;
};

SystemdUnitState querySystemdUnit(const QString &unitName, const CancelToken *cancel = nullptr,
                                 bool allowCancellation = false)
{
  SystemdUnitState out;
  const DBusCallResult reply = callDBusAsync(
      QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
      QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("LoadUnit"),
      QVariantList{unitName}, 5000, cancel, allowCancellation);
  if (reply.cancelled) {
    out.ok = false;
    out.cancelled = true;
    out.errorName = QStringLiteral("cancelled");
    out.error = QStringLiteral("The request was cancelled");
    return out;
  }
  if (!reply.ok) {
    const QString lower = reply.error.toLower();
    if (reply.errorName.contains(QLatin1String("NoSuchUnit"), Qt::CaseInsensitive)
        || reply.errorName.contains(QLatin1String("NoSuchObject"), Qt::CaseInsensitive)
        || lower.contains(QLatin1String("no such unit"))) {
      out.loadState = QStringLiteral("not-found");
      out.exists = false;
      return out;
    }
    out.ok = false;
    out.errorName = reply.errorName;
    out.error = reply.error;
    out.timedOut = reply.timedOut;
    return out;
  }
  out.unitPath = reply.args.isEmpty() ? QString() : variantText(reply.args.at(0)).trimmed();
  if (!out.unitPath.startsWith(QLatin1Char('/'))) {
    out.ok = false;
    out.error = QStringLiteral("systemd returned an invalid unit path.");
    return out;
  }
  const DBusCallResult propsReply = getAllProperties(
      out.unitPath, QString::fromLatin1(kSystemdUnitInterface), 5000, cancel, allowCancellation);
  if (propsReply.cancelled) {
    out.ok = false;
    out.cancelled = true;
    out.errorName = QStringLiteral("cancelled");
    out.error = QStringLiteral("The request was cancelled");
    return out;
  }
  if (!propsReply.ok) {
    if (propsReply.errorName.contains(QLatin1String("UnknownObject"), Qt::CaseInsensitive)
        || propsReply.errorName.contains(QLatin1String("NoSuchObject"), Qt::CaseInsensitive)) {
      out.loadState = QStringLiteral("not-found");
      out.exists = false;
      return out;
    }
    out.ok = false;
    out.errorName = propsReply.errorName;
    out.error = propsReply.error;
    out.timedOut = propsReply.timedOut;
    return out;
  }
  const QVariantMap props = propertyMapReply(propsReply);
  out.loadState = propertyText(props, "LoadState");
  out.activeState = propertyText(props, "ActiveState");
  out.subState = propertyText(props, "SubState");
  out.fragmentPath = propertyText(props, "FragmentPath");
  out.sourcePath = propertyText(props, "SourcePath");
  out.exists = !out.loadState.isEmpty() && out.loadState != QLatin1String("not-found");
  if (out.exists) {
    const DBusCallResult mountReply = getAllProperties(
        out.unitPath, QString::fromLatin1(kSystemdMountInterface), 5000, cancel, allowCancellation);
    if (mountReply.cancelled) {
      out.ok = false;
      out.cancelled = true;
      out.errorName = QStringLiteral("cancelled");
      out.error = QStringLiteral("The request was cancelled");
      return out;
    }
    if (mountReply.ok)
      out.mountProps = propertyMapReply(mountReply);
    const DBusCallResult automountReply = getAllProperties(
        out.unitPath, QString::fromLatin1(kSystemdAutomountInterface), 5000, cancel,
        allowCancellation);
    if (automountReply.cancelled) {
      out.ok = false;
      out.cancelled = true;
      out.errorName = QStringLiteral("cancelled");
      out.error = QStringLiteral("The request was cancelled");
      return out;
    }
    if (automountReply.ok)
      out.automountProps = propertyMapReply(automountReply);
  }
  return out;
}

struct SystemdListedUnit {
  QString name;
  QString loadState;
  QString activeState;
  QString subState;
  QString unitPath;
};

bool listSystemdUnits(QVector<SystemdListedUnit> *out, const CancelToken *cancel,
                      bool allowCancellation, DBusCallResult *failure)
{
  if (out != nullptr)
    out->clear();
  const DBusCallResult reply = callDBusAsync(
      QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
      QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("ListUnits"),
      QVariantList{}, 10000, cancel, allowCancellation);
  if (!reply.ok) {
    if (failure != nullptr)
      *failure = reply;
    return false;
  }
  if (reply.args.isEmpty() || out == nullptr)
    return true;
  const QVariant value = reply.args.at(0);
  if (value.metaType().id() != qMetaTypeId<QDBusArgument>())
    return false;
  const QDBusArgument array = value.value<QDBusArgument>();
  if (array.currentType() != QDBusArgument::ArrayType)
    return false;
  array.beginArray();
  while (!array.atEnd()) {
    array.beginStructure();
    QString name, description, loadState, activeState, subState, following, jobType;
    QDBusObjectPath unitPath, jobPath;
    uint jobId = 0;
    array >> name >> description >> loadState >> activeState >> subState >> following
          >> unitPath >> jobId >> jobType >> jobPath;
    array.endStructure();
    SystemdListedUnit unit;
    unit.name = name;
    unit.loadState = loadState;
    unit.activeState = activeState;
    unit.subState = subState;
    unit.unitPath = unitPath.path();
    out->append(unit);
  }
  array.endArray();
  return true;
}

bool whatMatchesDevice(const QString &what, const UDisksBlockInfo &block,
                       const QString &uuid)
{
  QString value = what.trimmed();
  if (value.isEmpty())
    return false;
  if (value == mountpoint::stableFilesystemName(uuid)
      || value == QStringLiteral("/dev/disk/by-uuid/") + uuid)
    return true;
  const int bracket = value.indexOf(QLatin1Char('['));
  if (bracket > 0)
    value.truncate(bracket);
  if (!value.startsWith(QLatin1String("/dev/")))
    return false;
  if (value == block.device)
    return true;
  const QString canonicalValue = canonicalBlockPath(value);
  const QString canonicalDevice = canonicalBlockPath(block.device);
  return !canonicalValue.isEmpty() && canonicalValue == canonicalDevice;
}

struct ExistingMountUnit {
  QString name;
  QString where;
  QString options;
  QString type;
  bool enabled = false;
};

struct ExistingMountUnitSearch {
  QVector<ExistingMountUnit> units;
  bool cancelled = false;
};

QStringList systemdUnitDirectories()
{
  const QString override = qEnvironmentVariable("VB_FILE_MANAGER_SYSTEMD_UNIT_DIRS");
  if (!override.isEmpty())
    return override.split(QLatin1Char(':'), Qt::SkipEmptyParts);
  return {QStringLiteral("/etc/systemd/system"),
          QStringLiteral("/run/systemd/system"),
          QStringLiteral("/usr/local/lib/systemd/system"),
          QStringLiteral("/usr/lib/systemd/system")};
}

bool unitFileEnabled(const QString &unitName)
{
  for (const QString &directory : systemdUnitDirectories()) {
    const QDir dir(directory);
    const QStringList entries = dir.entryList(QDir::Dirs | QDir::NoDotAndDotDot);
    for (const QString &entry : entries) {
      if (!entry.endsWith(QLatin1String(".wants"))
          && !entry.endsWith(QLatin1String(".requires")))
        continue;
      const QFileInfo link(dir.filePath(entry + QLatin1Char('/') + unitName));
      if (link.exists() || link.isSymLink())
        return true;
    }
  }
  return false;
}

struct UnitFileMountFields {
  QString what;
  QString where;
  QString options;
  QString type;
};

UnitFileMountFields parseUnitFileMountFields(const QString &contents)
{
  UnitFileMountFields out;
  QString section;
  for (const QString &line : contents.split(QLatin1Char('\n'))) {
    const QString trimmed = line.trimmed();
    if (trimmed.isEmpty() || trimmed.startsWith(QLatin1Char('#'))
        || trimmed.startsWith(QLatin1Char(';')))
      continue;
    if (trimmed.startsWith(QLatin1Char('[')) && trimmed.endsWith(QLatin1Char(']'))) {
      section = trimmed.mid(1, trimmed.size() - 2).trimmed();
      continue;
    }
    if (section != QLatin1String("Mount"))
      continue;
    const int eq = trimmed.indexOf(QLatin1Char('='));
    if (eq <= 0)
      continue;
    const QString key = trimmed.left(eq).trimmed();
    QString value = trimmed.mid(eq + 1).trimmed();
    if (value.size() >= 2
        && ((value.startsWith(QLatin1Char('"')) && value.endsWith(QLatin1Char('"')))
            || (value.startsWith(QLatin1Char('\'')) && value.endsWith(QLatin1Char('\'')))))
      value = value.mid(1, value.size() - 2);
    if (key == QLatin1String("What"))
      out.what = value;
    else if (key == QLatin1String("Where"))
      out.where = value;
    else if (key == QLatin1String("Options"))
      out.options = value;
    else if (key == QLatin1String("Type"))
      out.type = value;
  }
  return out;
}

// Finds native systemd mount units for this filesystem from the unit files,
// without the units generated from /etc/fstab. Reading the files keeps the
// inspect request fast and makes no systemd D-Bus calls. Inspect uses these
// units to prefill unmounted disks that have no active kernel mount and no
// app-managed fstab entry.
ExistingMountUnitSearch existingMountUnits(const UDisksBlockInfo &block,
                                           const CancelToken *cancel,
                                           bool allowCancellation)
{
  ExistingMountUnitSearch out;
  QHash<QString, ExistingMountUnit> found;
  QSet<QString> seen;
  const auto stopped = [&]() {
    if (out.cancelled)
      return true;
    if (allowCancellation
        && ((cancel != nullptr && cancel->cancelled())
            || QThread::currentThread()->isInterruptionRequested())) {
      out.cancelled = true;
      return true;
    }
    return false;
  };
  for (const QString &directory : systemdUnitDirectories()) {
    if (stopped())
      return out;
    const QDir dir(directory);
    const QStringList files = dir.entryList(
        QStringList{QStringLiteral("*.mount")},
        QDir::Files | QDir::Hidden | QDir::System | QDir::NoDotAndDotDot);
    for (const QString &name : files) {
      if (seen.contains(name) || stopped())
        continue;
      seen.insert(name);
      QFile file(dir.filePath(name));
      if (!file.open(QIODevice::ReadOnly))
        continue;
      const UnitFileMountFields fields =
          parseUnitFileMountFields(QString::fromUtf8(file.read(8192)));
      if (!whatMatchesDevice(fields.what, block, block.uuid))
        continue;
      ExistingMountUnit unit;
      unit.name = name;
      unit.where = fields.where;
      unit.options = fields.options;
      unit.type = fields.type;
      unit.enabled = unitFileEnabled(name);
      found.insert(name, unit);
    }
  }
  QStringList names = found.keys();
  names.sort();
  out.units.reserve(names.size());
  for (const QString &name : names)
    out.units.append(found.value(name));
  return out;
}

PathCheck systemdFailure(const QString &unitName, const QString &errorName,
                         const QString &error, bool cancelled, bool timedOut)
{
  if (cancelled)
    return pathFailure(QStringLiteral("cancelled"), QStringLiteral("Mount point setup was cancelled."));
  if (timedOut)
    return pathFailure(QStringLiteral("timeout"),
                       QStringLiteral("The request timed out while checking systemd units."));
  if (errorName.contains(QLatin1String("ServiceUnknown"), Qt::CaseInsensitive)
      || errorName.contains(QLatin1String("Disconnected"), Qt::CaseInsensitive)
      || errorName.contains(QLatin1String("NoServer"), Qt::CaseInsensitive)
      || error.contains(QLatin1String("not available"), Qt::CaseInsensitive)
      || error.contains(QLatin1String("service unknown"), Qt::CaseInsensitive))
    return pathFailure(QStringLiteral("unavailable"),
                       QStringLiteral("systemd is not available on the system bus."));
  return pathFailure(QStringLiteral("unit-conflict"),
                     QStringLiteral("An existing systemd unit conflicts with %1.").arg(unitName));
}

PathCheck checkSystemdConflicts(const QString &targetUnitName, const QString &oldUnitName,
                                const QString &target, const UDisksBlockInfo &block,
                                const FstabEntryData *oldManaged, const CancelToken *cancel)
{
  const QString targetAutomount = targetUnitName.left(targetUnitName.size() - 6)
      + QStringLiteral(".automount");
  SystemdUnitState targetState = querySystemdUnit(targetUnitName, cancel, true);
  if (!targetState.ok)
    return systemdFailure(targetUnitName, targetState.errorName, targetState.error,
                          targetState.cancelled, targetState.timedOut);
  if (targetState.exists) {
    const bool ours = oldManaged != nullptr && oldManaged->dir == target
        && oldUnitName == targetUnitName && targetState.sourcePath == QLatin1String("/etc/fstab")
        && targetState.fragmentPath.contains(QLatin1String("/run/systemd/generator"));
    if (!ours)
      return pathFailure(QStringLiteral("unit-conflict"),
                         QStringLiteral("An existing systemd unit owns the destination."));
  }
  const SystemdUnitState automountState = querySystemdUnit(targetAutomount, cancel, true);
  if (!automountState.ok)
    return systemdFailure(targetAutomount, automountState.errorName, automountState.error,
                          automountState.cancelled, automountState.timedOut);
  if (automountState.exists)
    return pathFailure(QStringLiteral("unit-conflict"),
                       QStringLiteral("An existing automount unit owns the destination."));

  QVector<SystemdListedUnit> listed;
  DBusCallResult listFailure;
  if (listSystemdUnits(&listed, cancel, true, &listFailure)) {
    for (const SystemdListedUnit &unit : listed) {
      if (unit.name == targetUnitName || unit.name == targetAutomount)
        continue;
      if (oldManaged != nullptr && !oldUnitName.isEmpty() && unit.name == oldUnitName)
        continue;
      if (unit.name.endsWith(QLatin1String(".mount"))) {
        if (unit.unitPath.isEmpty())
          continue;
        const DBusCallResult reply = getAllProperties(
            unit.unitPath, QString::fromLatin1(kSystemdMountInterface), 5000, cancel, true);
        if (reply.cancelled)
          return pathFailure(QStringLiteral("cancelled"),
                             QStringLiteral("Mount point setup was cancelled."));
        if (!reply.ok)
          continue;
        const QVariantMap props = propertyMapReply(reply);
        const QString where = propertyText(props, "Where");
        const QString what = propertyText(props, "What");
        if ((!where.isEmpty() && QDir::cleanPath(where) == target)
            || whatMatchesDevice(what, block, block.uuid))
          return pathFailure(QStringLiteral("unit-conflict"),
                             QStringLiteral("Another systemd mount unit conflicts with this filesystem or destination."));
      } else if (unit.name.endsWith(QLatin1String(".automount"))) {
        if (unit.unitPath.isEmpty())
          continue;
        const DBusCallResult reply = getAllProperties(
            unit.unitPath, QString::fromLatin1(kSystemdAutomountInterface), 5000, cancel, true);
        if (reply.cancelled)
          return pathFailure(QStringLiteral("cancelled"),
                             QStringLiteral("Mount point setup was cancelled."));
        if (!reply.ok)
          continue;
        const QString where = propertyText(propertyMapReply(reply), "Where");
        if (!where.isEmpty() && QDir::cleanPath(where) == target)
          return pathFailure(QStringLiteral("unit-conflict"),
                             QStringLiteral("An existing automount unit owns the destination."));
      }
    }
  } else if (listFailure.cancelled) {
    return pathFailure(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  }

  for (const QString &directory : systemdUnitDirectories()) {
    const QDir dir(directory);
    const QStringList files = dir.entryList(
        QStringList{QStringLiteral("*.mount")},
        QDir::Files | QDir::Hidden | QDir::System | QDir::NoDotAndDotDot);
    for (const QString &name : files) {
      if (name == targetUnitName)
        return pathFailure(QStringLiteral("unit-conflict"),
                           QStringLiteral("An existing systemd unit owns the destination."));
      QFile file(dir.filePath(name));
      if (!file.open(QIODevice::ReadOnly))
        continue;
      const QString contents = QString::fromUtf8(file.read(8192));
      for (const QString &line : contents.split(QLatin1Char('\n'))) {
        const QString trimmed = line.trimmed();
        if (!trimmed.startsWith(QLatin1String("What=")))
          continue;
        const QString what = trimmed.mid(5).trimmed();
        if (whatMatchesDevice(what, block, block.uuid))
          return pathFailure(QStringLiteral("unit-conflict"),
                             QStringLiteral("Another mount unit configures this filesystem."));
      }
    }
  }
  return {};
}

bool parseMountSettings(const QJsonObject &request, mountpoint::MountSettings *out,
                        QString *error)
{
  auto boolField = [&](const char *key, bool *field) {
    const QJsonValue value = request.value(QLatin1String(key));
    if (!value.isBool()) {
      if (error != nullptr)
        *error = QStringLiteral("Invalid mount option switch.");
      return false;
    }
    *field = value.toBool();
    return true;
  };
  if (!boolField("readOnly", &out->readOnly)
      || !boolField("executable", &out->executable)
      || !boolField("suid", &out->suid)
      || !boolField("deviceNodes", &out->deviceNodes)
      || !boolField("startup", &out->startup))
    return false;
  const QJsonValue allowUserMount = request.value(QStringLiteral("allowUserMount"));
  if (!allowUserMount.isUndefined() && !allowUserMount.isBool()) {
    if (error != nullptr)
      *error = QStringLiteral("Invalid mount option switch.");
    return false;
  }
  out->allowUserMount = allowUserMount.toBool(false);
  const QJsonValue options = request.value(QStringLiteral("options"));
  if (!options.isUndefined() && !options.isString()) {
    if (error != nullptr)
      *error = QStringLiteral("Invalid mount options.");
    return false;
  }
  out->options = options.isString() ? options.toString() : QString();
  if (out->options.size() > 512) {
    if (error != nullptr)
      *error = QStringLiteral("Mount options are too long.");
    return false;
  }
  return true;
}

bool requestHasMountSettings(const QJsonObject &request)
{
  for (const char *key : {"readOnly", "executable", "suid", "deviceNodes", "startup",
                          "allowUserMount", "options"}) {
    if (request.contains(QLatin1String(key)))
      return true;
  }
  return false;
}

bool mountVerifiedAt(const UDisksBlockInfo &block, const QString &target)
{
  const MountInspection state = inspectMountState(target, block);
  return state.ok && state.mountedAtTarget;
}

struct MountStartResult {
  bool mounted = false;
  bool timedOut = false;
  QString code;
  QString message;
};

uint systemdJobId(const QString &jobPath)
{
  const int slash = jobPath.lastIndexOf(QLatin1Char('/'));
  if (slash < 0 || slash + 1 >= jobPath.size())
    return 0;
  bool ok = false;
  const uint id = jobPath.mid(slash + 1).toUInt(&ok);
  return ok ? id : 0;
}

MountStartResult waitForSystemdMount(const QString &unitName, const QString &jobPath,
                                     const UDisksBlockInfo &block, const QString &target)
{
  MountStartResult result;
  if (mountVerifiedAt(block, target)) {
    result.mounted = true;
    return result;
  }
  QElapsedTimer timer;
  timer.start();
  const qint64 deadline = mountJobTimeout();
  bool jobGone = jobPath.isEmpty();
  qint64 settleUntil = -1;
  while (timer.elapsed() < deadline) {
    if (mountVerifiedAt(block, target)) {
      result.mounted = true;
      return result;
    }
    if (!jobPath.isEmpty() && !jobGone) {
      const uint id = systemdJobId(jobPath);
      if (id == 0) {
        jobGone = true;
      } else {
        const DBusCallResult job = callDBusAsync(
            QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
            QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("GetJob"),
            QVariantList{QVariant::fromValue(id)}, 3000);
        if (job.ok) {
          const QString path = job.args.isEmpty() ? QString() : variantText(job.args.at(0)).trimmed();
          if (path.isEmpty() || path == QLatin1String("/"))
            jobGone = true;
        } else if (!job.timedOut) {
          jobGone = true;
        }
      }
    } else if (jobPath.isEmpty()) {
      if (timer.elapsed() > 1000) {
        const SystemdUnitState state = querySystemdUnit(unitName);
        if (state.ok && (!state.exists || state.activeState == QLatin1String("failed")
                         || state.subState == QLatin1String("failed")))
          jobGone = true;
      }
    }
    if (jobGone) {
      if (settleUntil < 0)
        settleUntil = timer.elapsed() + 500;
      if (timer.elapsed() >= settleUntil) {
        if (mountVerifiedAt(block, target)) {
          result.mounted = true;
          return result;
        }
        const SystemdUnitState state = querySystemdUnit(unitName);
        if (state.ok && state.exists
            && (state.activeState == QLatin1String("failed")
                || state.subState == QLatin1String("failed")
                || state.loadState == QLatin1String("error"))) {
          result.code = QStringLiteral("mount-failed");
          result.message = QStringLiteral("The mount unit failed.");
        } else {
          result.code = QStringLiteral("mount-unverified");
          result.message = QStringLiteral("The mount unit finished, but the filesystem mount could not be verified.");
        }
        return result;
      }
    }
    QThread::msleep(100);
  }
  if (mountVerifiedAt(block, target)) {
    result.mounted = true;
    return result;
  }
  result.timedOut = true;
  result.code = QStringLiteral("timeout");
  result.message = QStringLiteral("The mount operation did not finish in time.");
  return result;
}

struct MountStartOutcome {
  bool mounted = false;
  bool timedOut = false;
  bool authorization = false;
  bool dismissed = false;
  bool denied = false;
  QString code;
  QString message;
};

MountStartOutcome startGeneratedMount(const QString &unitName, const UDisksBlockInfo &block,
                                      const QString &target)
{
  MountStartOutcome out;
  const DBusCallResult start = callDBusAsync(
      QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
      QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("StartUnit"),
      QVariantList{unitName, QStringLiteral("fail")}, mountAuthTimeout());
  if (start.ok) {
    const QString jobPath = start.args.isEmpty() ? QString()
                                                : variantText(start.args.at(0)).trimmed();
    const MountStartResult wait = waitForSystemdMount(unitName, jobPath, block, target);
    out.mounted = wait.mounted;
    out.timedOut = wait.timedOut;
    out.code = wait.code;
    out.message = wait.message;
    return out;
  }
  if (start.timedOut || start.errorName.contains(QLatin1String("NoReply"), Qt::CaseInsensitive)) {
    for (int i = 0; i < 10; ++i) {
      if (mountVerifiedAt(block, target)) {
        out.mounted = true;
        return out;
      }
      QThread::msleep(50);
    }
  }
  if (mountVerifiedAt(block, target)) {
    out.mounted = true;
    return out;
  }
  const ClassifiedDBusError classified = classifyDBusError(
      start, QStringLiteral("mount"), QStringLiteral("The mount unit could not be started."));
  out.code = classified.code;
  out.message = classified.message;
  out.timedOut = classified.timeout;
  out.authorization = classified.authorization;
  out.dismissed = classified.dismissed;
  out.denied = classified.denied;
  return out;
}

struct MountRestoreOutcome {
  bool restored = false;
  QString message;
};

MountRestoreOutcome restorePreviousMount(const QString &oldPath, const UDisksBlockInfo &block,
                                         const QString &restoreType, const QString &restoreOptions)
{
  MountRestoreOutcome out;
  if (mountVerifiedAt(block, oldPath)) {
    out.restored = true;
    return out;
  }
  registerMountPointDBusTypes();
  const QString unitName = mountpoint::escapeMountUnitName(oldPath);
  if (unitName.isEmpty()) {
    out.message = QStringLiteral("the previous mount path has no valid systemd unit name.");
    return out;
  }
  MountPointSystemdProperties props;
  const auto addProp = [&props](const char *name, const QString &value) {
    MountPointSystemdProperty prop;
    prop.name = QString::fromLatin1(name);
    prop.value = QDBusVariant(value);
    props.append(prop);
  };
  addProp("Description", QStringLiteral("Restored previous mount by Vibranium File Manager"));
  addProp("What", mountpoint::stableFilesystemName(block.uuid));
  addProp("Where", oldPath);
  addProp("Type", restoreType.isEmpty() ? block.idType : restoreType);
  addProp("Options", restoreOptions.isEmpty() ? QStringLiteral("defaults") : restoreOptions);
  MountPointAuxUnits aux;
  const auto startTransient = [&]() {
    return callDBusAsync(
        QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
        QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("StartTransientUnit"),
        QVariantList{unitName, QStringLiteral("fail"), QVariant::fromValue(props),
                     QVariant::fromValue(aux)}, mountAuthTimeout());
  };
  DBusCallResult start = startTransient();
  const auto loadedUnitConflict = [](const DBusCallResult &reply) {
    return !reply.ok && !reply.timedOut && !reply.cancelled
        && (reply.errorName.contains(QLatin1String("UnitExists"), Qt::CaseInsensitive)
            || reply.error.contains(QLatin1String("already loaded"), Qt::CaseInsensitive)
            || reply.error.contains(QLatin1String("fragment file"), Qt::CaseInsensitive));
  };
  if (loadedUnitConflict(start)) {
    // Changing fstab leaves the old generated mount unit loaded in systemd
    // after its filesystem was unmounted.  A daemon reload flushes that stale
    // inactive unit so the old path can be recreated as a transient unit.
    const DBusCallResult reload = callDBusAsync(
        QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
        QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("Reload"),
        QVariantList{}, mountAuthTimeout());
    if (reload.ok || reload.timedOut) {
      start = startTransient();
      if (!reload.ok && !start.ok) {
        const ClassifiedDBusError classified = classifyDBusError(
            reload, QStringLiteral("restore"),
            QStringLiteral("the previous mount could not be restored."));
        out.message = classified.message;
        if (mountVerifiedAt(block, oldPath)) {
          out.restored = true;
          out.message.clear();
        }
        return out;
      }
    } else {
      const ClassifiedDBusError classified = classifyDBusError(
          reload, QStringLiteral("restore"),
          QStringLiteral("the previous mount could not be restored."));
      out.message = classified.message;
      if (mountVerifiedAt(block, oldPath)) {
        out.restored = true;
        out.message.clear();
      }
      return out;
    }
  }
  if (start.ok) {
    const QString jobPath = start.args.isEmpty() ? QString()
                                                : variantText(start.args.at(0)).trimmed();
    const MountStartResult wait = waitForSystemdMount(unitName, jobPath, block, oldPath);
    if (wait.mounted) {
      out.restored = true;
      return out;
    }
    out.message = wait.message;
  } else {
    if (start.timedOut || start.errorName.contains(QLatin1String("NoReply"), Qt::CaseInsensitive)) {
      for (int i = 0; i < 20; ++i) {
        if (mountVerifiedAt(block, oldPath)) {
          out.restored = true;
          return out;
        }
        QThread::msleep(50);
      }
    }
    const ClassifiedDBusError classified = classifyDBusError(
        start, QStringLiteral("restore"), QStringLiteral("the previous mount could not be restored."));
    out.message = classified.message;
  }
  if (mountVerifiedAt(block, oldPath)) {
    out.restored = true;
    out.message.clear();
  }
  return out;
}

bool fstabConfigPresent(const UDisksBlockInfo &originalBlock, const FstabEntryData &desired)
{
  CancelToken none;
  const UDisksSnapshot snapshot = readUDisksSnapshot(none);
  for (const UDisksBlockInfo &block : snapshot.blocks) {
    if (block.objectPath != originalBlock.objectPath
        && canonicalBlockPath(block.device) != canonicalBlockPath(originalBlock.device))
      continue;
    for (const UDisksConfigItem &item : block.configuration) {
      FstabEntryData data;
      if (fstabDataFromConfig(item, &data) && sameFstabData(data, desired))
        return true;
    }
  }
  return false;
}

bool waitForFstabConfig(const UDisksBlockInfo &block, const FstabEntryData &desired,
                        int attempts, int delayMs)
{
  for (int i = 0; i < attempts; ++i) {
    if (fstabConfigPresent(block, desired))
      return true;
    if (i + 1 < attempts)
      QThread::msleep(delayMs);
  }
  return false;
}

struct ConfigWriteOutcome {
  bool ok = false;
  bool saved = false;
  QString code;
  QString message;
};

ConfigWriteOutcome saveFstabConfiguration(const UDisksBlockInfo &block,
                                          const MountConfigAnalysis &analysis,
                                          const FstabEntryData &desired)
{
  ConfigWriteOutcome out;
  registerMountPointDBusTypes();
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  QString method;
  QVariantList args;
  if (analysis.hasManaged) {
    method = QStringLiteral("UpdateConfigurationItem");
    args = QVariantList{QVariant::fromValue(dbusFstabItem(analysis.managed)),
                        QVariant::fromValue(dbusFstabItem(desired)), options};
  } else {
    method = QStringLiteral("AddConfigurationItem");
    args = QVariantList{QVariant::fromValue(dbusFstabItem(desired)), options};
  }
  const DBusCallResult reply = callDBusAsync(
      QString::fromLatin1(kUDisksService), block.objectPath,
      QString::fromLatin1(kUDisksBlockInterface), method, args, mountAuthTimeout());
  if (reply.ok) {
    if (fstabConfigPresent(block, desired)
        || waitForFstabConfig(block, desired, 10, 100)) {
      out.ok = true;
      out.saved = true;
      return out;
    }
    out.code = QStringLiteral("config-unverified");
    out.message = QStringLiteral("The configuration request finished, but the saved fstab entry could not be verified.");
    return out;
  }
  if (fstabConfigPresent(block, desired)
      || waitForFstabConfig(block, desired, 10, 100)) {
    out.ok = true;
    out.saved = true;
    return out;
  }
  const ClassifiedDBusError classified = classifyDBusError(
      reply, QStringLiteral("config"),
      QStringLiteral("The mount configuration could not be saved."));
  out.code = classified.code;
  out.message = classified.message;
  return out;
}

QStringList normalizedMountOptionTokens(const QString &options)
{
  QStringList tokens;
  for (const QString &raw : options.split(QLatin1Char(','))) {
    const QString token = raw.trimmed();
    if (token.isEmpty() || token == QLatin1String(mountpoint::kManagedMarker))
      continue;
    tokens.append(token);
  }
  tokens.sort();
  return tokens;
}

bool mountOptionsEquivalent(const QString &left, const QString &right)
{
  return normalizedMountOptionTokens(left) == normalizedMountOptionTokens(right);
}

bool generatedUnitMatches(const SystemdUnitState &state, const QString &target,
                         const UDisksBlockInfo &block, const QString &desiredOptions,
                         bool requireOptions)
{
  if (!state.ok || !state.exists || state.loadState.isEmpty()
      || state.loadState == QLatin1String("not-found")
      || state.loadState == QLatin1String("masked")
      || state.loadState == QLatin1String("error"))
    return false;
  if (state.activeState == QLatin1String("failed")
      || state.subState == QLatin1String("failed"))
    return false;
  if (state.sourcePath != QLatin1String("/etc/fstab"))
    return false;
  if (!state.fragmentPath.contains(QLatin1String("/run/systemd/generator")))
    return false;
  const QString where = propertyText(state.mountProps, "Where");
  if (where.isEmpty() || QDir::cleanPath(where) != target)
    return false;
  const QString what = propertyText(state.mountProps, "What");
  if (!whatMatchesDevice(what, block, block.uuid))
    return false;
  const QString type = propertyText(state.mountProps, "Type");
  if (!type.isEmpty() && type != block.idType)
    return false;
  if (requireOptions) {
    const QString options = propertyText(state.mountProps, "Options");
    if (options.isEmpty() || !mountOptionsEquivalent(options, desiredOptions))
      return false;
  }
  return true;
}

bool verifyGeneratedUnit(const QString &unitName, const QString &target,
                         const UDisksBlockInfo &block, const QString &desiredOptions,
                         bool requireOptions, int attempts, int delayMs)
{
  for (int i = 0; i < attempts; ++i) {
    const SystemdUnitState state = querySystemdUnit(unitName);
    if (generatedUnitMatches(state, target, block, desiredOptions, requireOptions))
      return true;
    if (i + 1 < attempts)
      QThread::msleep(delayMs);
  }
  return false;
}

struct ReloadOutcome {
  bool ok = false;
  QString code;
  QString message;
};

ReloadOutcome reloadSystemdAndVerify(const QString &unitName, const QString &target,
                                     const UDisksBlockInfo &block,
                                     const QString &desiredOptions, bool beforeExisted)
{
  ReloadOutcome out;
  const DBusCallResult reload = callDBusAsync(
      QString::fromLatin1(kSystemdService), QString::fromLatin1(kSystemdRoot),
      QString::fromLatin1(kSystemdManagerInterface), QStringLiteral("Reload"),
      QVariantList{}, mountAuthTimeout());
  if (reload.ok) {
    if (verifyGeneratedUnit(unitName, target, block, desiredOptions, false, 20, 100)) {
      out.ok = true;
      return out;
    }
    out.code = QStringLiteral("reload-failed");
    out.message = QStringLiteral("The mount configuration was saved, but systemd did not generate the mount unit.");
    return out;
  }
  const ClassifiedDBusError classified = classifyDBusError(
      reload, QStringLiteral("reload"),
      QStringLiteral("The mount configuration was saved, but systemd could not reload."));
  const bool uncertain = reload.timedOut
      || reload.errorName.contains(QLatin1String("NoReply"), Qt::CaseInsensitive);
  if (verifyGeneratedUnit(unitName, target, block, desiredOptions, beforeExisted,
                          uncertain ? 15 : 3, 100)) {
    out.ok = true;
    return out;
  }
  out.code = classified.code;
  out.message = classified.message;
  return out;
}

struct UnmountOutcome {
  bool ok = false;
  QString code;
  QString message;
};

UnmountOutcome unmountForMove(const UDisksBlockInfo &block)
{
  UnmountOutcome out;
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const DBusCallResult reply = callDBusAsync(
      QString::fromLatin1(kUDisksService), block.objectPath,
      QString::fromLatin1(kUDisksFilesystemInterface), QStringLiteral("Unmount"),
      QVariantList{options}, mountAuthTimeout());
  const auto hasActiveMount = [&block]() {
    const QVector<MountEntry> entries = mountEntries();
    for (const MountEntry &entry : entries) {
      if (mountSourceMatchesDevice(entry, block))
        return true;
    }
    return false;
  };
  const auto waitUnmounted = [&](int timeoutMs) {
    QElapsedTimer timer;
    timer.start();
    while (true) {
      if (!hasActiveMount())
        return true;
      if (timer.elapsed() >= timeoutMs)
        return false;
      QThread::msleep(50);
    }
  };
  if (reply.ok) {
    if (waitUnmounted(2000)) {
      out.ok = true;
      return out;
    }
    out.code = QStringLiteral("unmount-failed");
    out.message = QStringLiteral("The disk is still mounted after the unmount request.");
    return out;
  }
  const bool uncertain = reply.timedOut
      || reply.errorName.contains(QLatin1String("NoReply"), Qt::CaseInsensitive);
  if (waitUnmounted(uncertain ? 2000 : 500)) {
    out.ok = true;
    return out;
  }
  const ClassifiedDBusError classified = classifyDBusError(
      reply, QStringLiteral("unmount"), QStringLiteral("The disk could not be unmounted."));
  out.code = classified.code;
  out.message = classified.message;
  return out;
}

} // namespace

Reply DeviceService::setMountPoint(const QJsonObject &request, const CancelToken &cancel)
{
  const auto interrupted = [&]() {
    return cancel.cancelled() || QThread::currentThread()->isInterruptionRequested();
  };
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const QString operation = request.value(QStringLiteral("operation")).toString().trimmed();
  if (operation != QLatin1String("inspect") && operation != QLatin1String("save")
      && operation != QLatin1String("move"))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Unknown mount point operation."));

  ResolvedMountDevice resolved = resolveMountDevice(request, cancel);
  if (!resolved.ok) {
    if (resolved.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    return Reply::fail(resolved.code, resolved.message);
  }
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));

  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  int index = snapshot.byPath.value(resolved.block.objectPath, -1);
  if (index < 0)
    index = findBlockIndex(snapshot, resolved.block.device);
  if (index < 0)
    return Reply::fail(QStringLiteral("invalid-device"),
                       QStringLiteral("The selected device is no longer available."));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasFilesystem || !mountpoint::isSupportedFilesystem(block.idType))
    return Reply::fail(QStringLiteral("unsupported-filesystem"),
                       QStringLiteral("This filesystem cannot be configured here."));
  if (!mountpoint::validUuid(block.uuid) || block.uuid != resolved.block.uuid
      || block.idType != resolved.block.idType)
    return Reply::fail(QStringLiteral("invalid-device"),
                       QStringLiteral("The filesystem changed. Reopen Set mount point."));
  // fstab names the filesystem by UUID, so a cloned disk with the same UUID
  // would make the entry ambiguous.
  int uuidMatches = 0;
  for (const UDisksBlockInfo &candidate : snapshot.blocks) {
    if (candidate.uuid == block.uuid)
      ++uuidMatches;
  }
  if (uuidMatches != 1)
    return Reply::fail(QStringLiteral("ambiguous-device"),
                       QStringLiteral("The filesystem UUID cannot identify this device uniquely."));

  const QString target = request.value(QStringLiteral("target")).toString();
  const QString oldPath = request.value(QStringLiteral("oldPath")).toString();

  // inspect only reads the current setup to fill in the dialog.
  if (operation == QLatin1String("inspect")) {
    const MountConfigAnalysis analysis = analyzeMountConfig(snapshot, index, QString(), false);
    if (analysis.conflict)
      return Reply::ok(structuredFailure(analysis.code, analysis.message, false));
    const bool managed = analysis.hasManaged;
    mountpoint::MountSettings settings;
    if (managed) {
      QString parseError;
      if (!mountpoint::parseManagedOptions(analysis.managedItem.opts, block.idType,
                                           &settings, &parseError))
        return Reply::ok(structuredFailure(QStringLiteral("fstab-conflict"), parseError, false));
    }
    const ExistingMountUnitSearch existing = existingMountUnits(block, &cancel, true);
    if (existing.cancelled || interrupted())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (existing.units.size() > 1)
      return Reply::ok(structuredFailure(
          QStringLiteral("unit-conflict"),
          QStringLiteral("Multiple systemd mount units configure this filesystem."), false));
    if (managed && !existing.units.isEmpty())
      return Reply::ok(structuredFailure(
          QStringLiteral("unit-conflict"),
          QStringLiteral("An existing systemd unit configures this filesystem."), false));
    const ExistingMountUnit *existingUnit =
        !managed && existing.units.size() == 1 ? &existing.units.first() : nullptr;
    if (existingUnit != nullptr) {
      settings = mountpoint::mountedOptionsSettings(
          existingUnit->options, QString(), block.idType);
      settings.startup = existingUnit->enabled;
    }
    // The active kernel mount is the authority for current options and the
    // mount path, even when the app has a saved fstab entry or an existing
    // systemd unit. Startup and user mount policy exist only in fstab or the
    // unit, so those stay from the saved configuration.
    MountEntry liveMount;
    int liveCount = 0;
    for (const MountEntry &entry : mountEntries()) {
      if (!mountSourceMatchesDevice(entry, block))
        continue;
      liveMount = entry;
      ++liveCount;
    }
    QString suggestedTarget;
    if (liveCount == 1) {
      const mountpoint::MountSettings live = mountpoint::mountedOptionsSettings(
          liveMount.options, liveMount.superOptions, block.idType);
      settings.readOnly = live.readOnly;
      settings.executable = live.executable;
      settings.suid = live.suid;
      settings.deviceNodes = live.deviceNodes;
      settings.options = live.options;
      if (!managed && existingUnit == nullptr)
        settings.allowUserMount = live.allowUserMount;
      const QString livePath = QDir::cleanPath(liveMount.mountPoint);
      if (mountpoint::validDestinationPath(livePath))
        suggestedTarget = livePath;
    }
    if (suggestedTarget.isEmpty()) {
      if (managed) {
        suggestedTarget = analysis.managed.dir;
      } else if (existingUnit != nullptr
                 && mountpoint::validDestinationPath(QDir::cleanPath(existingUnit->where))) {
        suggestedTarget = QDir::cleanPath(existingUnit->where);
      } else {
        const QString hint = request.value(QStringLiteral("target")).toString();
        if (mountpoint::validDestinationPath(hint)) {
          suggestedTarget = hint;
        } else {
          for (const QString &candidate : block.mountPoints) {
            if (mountpoint::validDestinationPath(candidate)) {
              suggestedTarget = candidate;
              break;
            }
          }
        }
      }
    }
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), managed);
    result.insert(QStringLiteral("managed"), managed);
    result.insert(QStringLiteral("target"), suggestedTarget);
    result.insert(QStringLiteral("device"), block.device);
    result.insert(QStringLiteral("fstype"), block.idType);
    result.insert(QStringLiteral("uuid"), block.uuid);
    result.insert(QStringLiteral("readOnly"), settings.readOnly);
    result.insert(QStringLiteral("executable"), settings.executable);
    result.insert(QStringLiteral("suid"), settings.suid);
    result.insert(QStringLiteral("deviceNodes"), settings.deviceNodes);
    result.insert(QStringLiteral("startup"), settings.startup);
    result.insert(QStringLiteral("allowUserMount"), settings.allowUserMount);
    result.insert(QStringLiteral("options"), settings.options);
    return Reply::ok(result);
  }

  if (!mountpoint::validDestinationPath(target))
    return Reply::fail(QStringLiteral("invalid-path"),
                       QStringLiteral("Choose a destination outside the system directories using ordinary directory names."));
  const QString unitName = mountpoint::escapeMountUnitName(target);
  if (unitName.isEmpty())
    return Reply::fail(QStringLiteral("invalid-path"),
                       QStringLiteral("Could not derive a systemd name for that path."));

  QString desiredOptions;
  FstabEntryData desired;
  QString requestedOptions;
  mountpoint::MountSettings settings;
  if (operation == QLatin1String("save")) {
    QString error;
    if (!parseMountSettings(request, &settings, &error))
      return Reply::fail(QStringLiteral("invalid-options"), error);
    if (!mountpoint::buildMountOptions(settings, block.idType, &desiredOptions, &error))
      return Reply::fail(QStringLiteral("invalid-options"), error);
    desired = FstabEntryData{resolved.stable, target, block.idType, desiredOptions, 0, 0};
  } else {
    if (!mountpoint::validMoveSourcePath(oldPath))
      return Reply::fail(QStringLiteral("invalid-path"),
                         QStringLiteral("The previous mount path cannot be moved safely."));
    if (oldPath == target)
      return Reply::fail(QStringLiteral("invalid-path"),
                         QStringLiteral("The destination is the current mount path."));
    if (requestHasMountSettings(request)) {
      QString error;
      if (!parseMountSettings(request, &settings, &error))
        return Reply::fail(QStringLiteral("invalid-options"), error);
      if (!mountpoint::buildMountOptions(settings, block.idType, &requestedOptions, &error))
        return Reply::fail(QStringLiteral("invalid-options"), error);
    }
  }

  const MountConfigAnalysis analysis = analyzeMountConfig(snapshot, index, target, true);
  if (analysis.conflict)
    return Reply::fail(analysis.code, analysis.message);

  if (operation == QLatin1String("move")) {
    const auto moveFailure = [&](const QString &code, const QString &message,
                                 const QJsonObject &extra = QJsonObject()) {
      QJsonObject fields = extra;
      fields.insert(QStringLiteral("target"), target);
      if (!oldPath.isEmpty())
        fields.insert(QStringLiteral("oldPath"), oldPath);
      QString text = message;
      if (!text.contains(QLatin1String("saved"), Qt::CaseInsensitive))
        text += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(code, text, true, fields);
    };
    if (!analysis.hasManaged || analysis.managed.dir != target)
      return Reply::fail(QStringLiteral("config-changed"),
                         QStringLiteral("The saved mount configuration changed. Reopen Set mount point."));
    if (!requestedOptions.isEmpty()
        && !mountOptionsEquivalent(requestedOptions, analysis.managed.opts))
      return Reply::fail(QStringLiteral("config-changed"),
                         QStringLiteral("The saved mount settings changed. Reopen Set mount point."));
    desiredOptions = analysis.managed.opts;
    desired = analysis.managed;
    if (interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    // Check everything that can fail before the old mount is taken down.
    const MountInspection oldState = inspectMountState(oldPath, block);
    if (!oldState.ok)
      return Reply::fail(oldState.code, oldState.message);
    if (!oldState.mountedAtTarget || oldState.deviceMounts.size() != 1
        || oldState.mountedPath != oldPath)
      return Reply::fail(QStringLiteral("mount-changed"),
                         QStringLiteral("The previous mount changed. Reopen Set mount point."));
    const MountInspection targetState = inspectMountState(target, block);
    if (!targetState.ok)
      return Reply::fail(targetState.code, targetState.message);
    if (targetState.mountedAtTarget)
      return Reply::fail(QStringLiteral("mount-changed"),
                         QStringLiteral("The destination is already mounted. Reopen Set mount point."));
    const PathCheck destPath = checkTrustedDestination(target, false);
    if (!destPath.ok)
      return moveFailure(destPath.code, destPath.message);
    const PathCheck oldPathCheck = checkMoveSourcePath(oldPath);
    if (!oldPathCheck.ok)
      return moveFailure(oldPathCheck.code, oldPathCheck.message);
    const SystemdUnitState targetUnit = querySystemdUnit(unitName, &cancel, true);
    if (targetUnit.cancelled || interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (!targetUnit.ok) {
      const PathCheck failure = systemdFailure(unitName, targetUnit.errorName,
                                               targetUnit.error, targetUnit.cancelled,
                                               targetUnit.timedOut);
      return moveFailure(failure.code, failure.message);
    }
    if (!targetUnit.exists)
      return moveFailure(QStringLiteral("unit-unavailable"),
                         QStringLiteral("The saved mount unit is not available. Reopen Set mount point."));
    if (!generatedUnitMatches(targetUnit, target, block, desiredOptions, false))
      return moveFailure(QStringLiteral("unit-conflict"),
                         QStringLiteral("An existing systemd unit owns the destination."));
    const QString automountUnit = unitName.left(unitName.size() - 6)
        + QStringLiteral(".automount");
    const SystemdUnitState automountState = querySystemdUnit(automountUnit, &cancel, true);
    if (automountState.cancelled || interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (!automountState.ok) {
      const PathCheck failure = systemdFailure(automountUnit, automountState.errorName,
                                               automountState.error, automountState.cancelled,
                                               automountState.timedOut);
      return moveFailure(failure.code, failure.message);
    }
    if (automountState.exists)
      return moveFailure(QStringLiteral("unit-conflict"),
                         QStringLiteral("An existing automount unit owns the destination."));
    const QString restoreType = oldState.deviceMounts.at(0).fsType.isEmpty()
        ? block.idType : oldState.deviceMounts.at(0).fsType;
    const QString restoreOptions = restoreMountOptions(oldState.deviceMounts.at(0));
    if (interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    const UnmountOutcome unmounted = unmountForMove(block);
    if (!unmounted.ok)
      return moveFailure(unmounted.code, unmounted.message);
    if (interrupted()) {
      const MountRestoreOutcome restored = restorePreviousMount(oldPath, block, restoreType,
                                                               restoreOptions);
      QString message = QStringLiteral("Mount point setup was cancelled before the new mount was started.");
      if (restored.restored) {
        message += QStringLiteral(" The previous mount at %1 was restored.").arg(oldPath);
      } else {
        message += QStringLiteral(" The previous mount at %1 could not be restored.").arg(oldPath);
        if (!restored.message.isEmpty())
          message += QLatin1Char(' ') + restored.message;
      }
      message += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      QJsonObject extra;
      extra.insert(QStringLiteral("target"), target);
      extra.insert(QStringLiteral("oldPath"), oldPath);
      extra.insert(QStringLiteral("restored"), restored.restored);
      return Reply::ok(structuredFailure(QStringLiteral("cancelled"), message, true, extra));
    }
    const MountStartOutcome started = startGeneratedMount(unitName, block, target);
    if (started.mounted) {
      QJsonObject result;
      result.insert(QStringLiteral("ok"), true);
      result.insert(QStringLiteral("saved"), true);
      result.insert(QStringLiteral("outcome"), QStringLiteral("mounted"));
      result.insert(QStringLiteral("target"), target);
      result.insert(QStringLiteral("oldPath"), oldPath);
      return Reply::ok(result);
    }
    // The new mount failed, so put the old one back.
    const MountRestoreOutcome restored = restorePreviousMount(oldPath, block, restoreType,
                                                             restoreOptions);
    QString message = started.message.isEmpty()
        ? QStringLiteral("The new mount unit failed.") : started.message;
    if (restored.restored) {
      message += QStringLiteral(" The previous mount at %1 was restored. The saved configuration remains for %2.")
                     .arg(oldPath, target);
    } else {
      message += QStringLiteral(" The previous mount at %1 could not be restored. The saved configuration remains for %2.")
                     .arg(oldPath, target);
      if (!restored.message.isEmpty())
        message += QLatin1Char(' ') + restored.message;
    }
    QJsonObject extra;
    extra.insert(QStringLiteral("target"), target);
    extra.insert(QStringLiteral("oldPath"), oldPath);
    extra.insert(QStringLiteral("restored"), restored.restored);
    const QString code = started.code.isEmpty() ? QStringLiteral("mount-failed") : started.code;
    return Reply::ok(structuredFailure(code, message, true, extra));
  }

  const MountInspection initialMount = inspectMountState(target, block);
  if (!initialMount.ok)
    return Reply::fail(initialMount.code, initialMount.message);
  const PathCheck destPath = checkTrustedDestination(target, initialMount.mountedAtTarget);
  if (!destPath.ok)
    return Reply::fail(destPath.code, destPath.message);
  if (initialMount.mountedElsewhere) {
    const PathCheck oldPathCheck = checkMoveSourcePath(initialMount.mountedPath);
    if (!oldPathCheck.ok)
      return Reply::fail(oldPathCheck.code, oldPathCheck.message);
  }
  const QString managedOldPath = analysis.hasManaged ? analysis.managed.dir : QString();
  const QString oldUnitName = managedOldPath.isEmpty()
      ? QString() : mountpoint::escapeMountUnitName(managedOldPath);
  const PathCheck unitConflict = checkSystemdConflicts(
      unitName, oldUnitName, target, block,
      analysis.hasManaged ? &analysis.managed : nullptr, &cancel);
  if (!unitConflict.ok)
    return Reply::fail(unitConflict.code, unitConflict.message);
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const SystemdUnitState beforeUnit = querySystemdUnit(unitName, &cancel, true);
  if (beforeUnit.cancelled || interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const bool beforeExisted = beforeUnit.ok && beforeUnit.exists;
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  // Saving unchanged settings must not ask for authorization again. The
  // existing managed fstab entry is the authority; only write and reload when
  // the saved entry or the generated systemd unit differs from the request.
  const bool configUnchanged = analysis.hasManaged && sameFstabData(analysis.managed, desired);
  ConfigWriteOutcome written;
  if (configUnchanged) {
    written.ok = true;
    written.saved = true;
  } else {
    written = saveFstabConfiguration(block, analysis, desired);
    if (!written.ok) {
      if (written.saved)
        return structuredFailureReply(written.code, written.message, true,
                                      QJsonObject{{QStringLiteral("target"), target}});
      return Reply::fail(written.code, written.message);
    }
  }
  // From here on the configuration is saved, and every failure says so.
  if (interrupted()) {
    return structuredFailureReply(
        QStringLiteral("cancelled"),
        QStringLiteral("Mount point setup was cancelled after the configuration was saved. The saved configuration remains for %1.").arg(target),
        true, QJsonObject{{QStringLiteral("target"), target}});
  }
  const bool unitCurrent = configUnchanged && beforeUnit.ok && beforeUnit.exists
      && generatedUnitMatches(beforeUnit, target, block, desiredOptions, true);
  ReloadOutcome reload;
  if (unitCurrent) {
    reload.ok = true;
  } else {
    reload = reloadSystemdAndVerify(unitName, target, block, desiredOptions, beforeExisted);
    if (!reload.ok) {
      QString message = reload.message;
      if (!message.contains(QLatin1String("saved"), Qt::CaseInsensitive))
        message += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(reload.code, message, true,
                                    QJsonObject{{QStringLiteral("target"), target}});
    }
  }
  const MountInspection afterMount = inspectMountState(target, block);
  if (!afterMount.ok) {
    const QString message = afterMount.message
        + QStringLiteral(" The saved configuration remains for %1.").arg(target);
    return structuredFailureReply(afterMount.code, message, true,
                                  QJsonObject{{QStringLiteral("target"), target}});
  }
  if (afterMount.mountedAtTarget) {
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("unchanged"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), managedOldPath);
    return Reply::ok(result);
  }
  if (interrupted()) {
    QString message = QStringLiteral("Mount point setup was cancelled. The saved configuration remains for %1.").arg(target);
    if (afterMount.mountedElsewhere)
      message += QStringLiteral(" The disk is still mounted at %1.").arg(afterMount.mountedPath);
    else
      message += QStringLiteral(" The disk is not mounted at the new path.");
    return structuredFailureReply(QStringLiteral("cancelled"), message, true,
                                  QJsonObject{{QStringLiteral("target"), target}});
  }
  if (afterMount.mountedElsewhere) {
    const QString currentOldPath = afterMount.mountedPath;
    const PathCheck oldPathCheck = checkMoveSourcePath(currentOldPath);
    if (!oldPathCheck.ok) {
      const QString message = oldPathCheck.message
          + QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(oldPathCheck.code, message, true,
                                    QJsonObject{{QStringLiteral("target"), target}});
    }
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("confirmMove"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), currentOldPath);
    return Reply::ok(result);
  }
  const MountStartOutcome started = startGeneratedMount(unitName, block, target);
  if (started.mounted) {
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("mounted"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), managedOldPath);
    return Reply::ok(result);
  }
  QString message = started.message.isEmpty()
      ? QStringLiteral("The mount unit failed.") : started.message;
  message += QStringLiteral(" No previous mount was restored. The saved configuration remains for %1.").arg(target);
  QJsonObject extra;
  extra.insert(QStringLiteral("target"), target);
  extra.insert(QStringLiteral("restored"), false);
  const QString code = started.code.isEmpty() ? QStringLiteral("mount-failed") : started.code;
  return Reply::ok(structuredFailure(code, message, true, extra));
}

Reply DeviceService::mount(const QJsonObject &request,
                           const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A device is required"));
  if (device.startsWith(QLatin1String("admin://"))) {
    QString error;
    if (!ensureAdminMounted(_impl->admin, &error, cancel))
      return Reply::fail(cancel.cancelled() ? QStringLiteral("cancelled")
                                            : QStringLiteral("mount-failed"),
                         error);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("path"), adminVirtualRoot()},
        {QStringLiteral("mountPath"), adminVirtualRoot()},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("gvfs"), true},
        {QStringLiteral("admin"), true},
    });
  }
  // Network and portable volumes are mounted by GVfs, not UDisks.
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    QString error;
    const QString mountPath = gvfsMountUri(
        device,
        request.value(QStringLiteral("username")).toString(),
        request.value(QStringLiteral("password")).toString(),
        cancel, &error);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The mount request was cancelled"));
    if (mountPath.isEmpty())
      return Reply::fail(QStringLiteral("mount-failed"),
                         error.isEmpty()
                             ? QStringLiteral("Could not mount %1").arg(device)
                             : error);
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
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The mount request was cancelled"));
  if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("UDisks2 is not available on the system bus"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasFilesystem)
    return Reply::fail(QStringLiteral("mount-failed"),
                       QStringLiteral("The device has no mountable filesystem"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
      QStringLiteral("Mount"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The mount request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("mount-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not mount %1").arg(device)));
  QString mountPath = reply.arguments.isEmpty()
                          ? QString()
                          : variantText(reply.arguments.at(0)).trimmed();
  if (!mountPath.startsWith(QLatin1Char('/')))
    mountPath.clear();
  // UDisks can succeed without naming the path. Ask the mount table, then
  // read the devices again.
  if (mountPath.isEmpty())
    mountPath = mountPointForDevice(device);
  if (mountPath.isEmpty()) {
    const UDisksSnapshot refreshed = readUDisksSnapshot(cancel);
    const int refreshedIndex = findBlockIndex(refreshed, device);
    if (refreshedIndex >= 0) {
      for (const QString &candidate : refreshed.blocks.at(refreshedIndex).mountPoints) {
        if (candidate.startsWith(QLatin1Char('/'))) {
          mountPath = candidate;
          break;
        }
      }
    }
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
  // Every way out of this function wipes its copies of the passphrase.
  QString secret = request.value(QStringLiteral("secret")).toString();
  if (!device.startsWith(QLatin1String("/dev/")) ||
      device.contains(QChar::Null)) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  }
  if (secret.isEmpty()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A passphrase is required"));
  }
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unlock request was cancelled"));
  }
  const int index = findBlockIndex(snapshot, device);
  if (index < 0) {
    secret.fill(QChar(0));
    if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
      return Reply::fail(QStringLiteral("unavailable"),
                         QStringLiteral("UDisks2 is not available on the system bus"));
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  }
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasEncrypted) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("unlock-failed"),
                       QStringLiteral("This device is not encrypted"));
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  QByteArray passphrase = secret.toUtf8();
  secret.fill(QChar(0));
  QVariantList arguments;
  arguments.append(QString::fromUtf8(passphrase));
  arguments.append(QVariant::fromValue(options));
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksEncryptedInterface),
      QStringLiteral("Unlock"), arguments, cancel);
  passphrase.fill('\0');
  for (QVariant &argument : arguments) {
    if (argument.metaType().id() == QMetaType::QString)
      argument = QVariant(QString());
  }
  arguments.clear();
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unlock request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("unlock-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not unlock %1").arg(device)));

  // UDisks answers with the unlocked device. Read the devices again to find
  // it, then try to mount it.
  QString cleartextRef = reply.arguments.isEmpty()
                             ? QString()
                             : variantText(reply.arguments.at(0)).trimmed();
  const UDisksSnapshot refreshed = readUDisksSnapshot(cancel);
  if (cleartextRef.isEmpty())
    cleartextRef = block.cleartextDevice;
  const int childIndex = findBlockIndex(refreshed, cleartextRef);
  QString cleartextDevice;
  bool mounted = false;
  QString mountPath;
  if (childIndex >= 0) {
    const UDisksBlockInfo &clear = refreshed.blocks.at(childIndex);
    cleartextDevice = clear.device;
    if (clear.hasFilesystem) {
      const UDisksReply mountReply = callUDisks(
          clear.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
          QStringLiteral("Mount"), QVariantList{QVariant::fromValue(options)},
          cancel);
      if (!mountReply.cancelled && mountReply.ok) {
        mountPath = mountReply.arguments.isEmpty()
                        ? QString()
                        : variantText(mountReply.arguments.at(0)).trimmed();
        if (mountPath.startsWith(QLatin1Char('/'))) {
          mounted = true;
        } else {
          mountPath.clear();
        }
      } else if (mountReply.cancelled || cancel.cancelled()) {
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The unlock request was cancelled"));
      }
      // It may have been mounted already, for example by an automounter.
      if (!mounted) {
        for (const QString &candidate : clear.mountPoints) {
          if (candidate.startsWith(QLatin1Char('/'))) {
            mountPath = candidate;
            mounted = true;
            break;
          }
        }
      }
    }
  } else if (cleartextRef.startsWith(QLatin1String("/dev/"))) {
    cleartextDevice = cleartextRef;
  }
  if (mountPath.isEmpty() && !cleartextDevice.isEmpty())
    mountPath = mountPointForDevice(cleartextDevice);
  if (mountPath.isEmpty() && !cleartextDevice.isEmpty())
    mountPath = mountPointForDevice(device);
  if (!mountPath.isEmpty())
    mounted = true;
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("cleartextDevice"), cleartextDevice},
      {QStringLiteral("unlocked"), true},
      {QStringLiteral("mounted"), mounted},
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
  if (device.startsWith(QLatin1String("admin://"))) {
    unmountAdmin(_impl->admin);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    QString error;
    if (!gvfsUnmountUri(device, cancel, &error)) {
      if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The unmount request was cancelled"));
      return Reply::fail(
          QStringLiteral("unmount-failed"),
          error.isEmpty() ? QStringLiteral("Could not unmount %1").arg(device)
                          : error);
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
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unmount request was cancelled"));
  if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("UDisks2 is not available on the system bus"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
      QStringLiteral("Unmount"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unmount request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("unmount-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not unmount %1").arg(device)));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("mounted"), false},
  });
}

Reply DeviceService::lock(const QJsonObject &request,
                          const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (!device.startsWith(QLatin1String("/dev/")) ||
      device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The lock request was cancelled"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  UDisksBlockInfo encrypted = snapshot.blocks.at(index);
  if (!encrypted.hasEncrypted) {
    for (const UDisksBlockInfo &candidate : snapshot.blocks) {
      if (!candidate.hasEncrypted || candidate.cleartextDevice.isEmpty())
        continue;
      if (candidate.cleartextDevice == encrypted.objectPath ||
          candidate.cleartextDevice == encrypted.device) {
        encrypted = candidate;
        break;
      }
    }
  }
  if (!encrypted.hasEncrypted)
    return Reply::fail(QStringLiteral("lock-failed"),
                       QStringLiteral("This device is not encrypted"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      encrypted.objectPath, QString::fromLatin1(kUDisksEncryptedInterface),
      QStringLiteral("Lock"), QVariantList{QVariant::fromValue(options)}, cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The lock request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("lock-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not lock %1").arg(device)));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("locked"), true},
  });
}

Reply DeviceService::powerOff(const QJsonObject &request,
                              const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  const QString requestedDrive =
      request.value(QStringLiteral("drive")).toString().trimmed();
  if ((device.isEmpty() && requestedDrive.isEmpty()) ||
      device.contains(QChar::Null) || requestedDrive.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A drive is required"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The power-off request was cancelled"));
  QString drivePath = requestedDrive;
  if (drivePath.isEmpty() && device.startsWith(QLatin1String("/dev/"))) {
    const int index = findBlockIndex(snapshot, device);
    if (index >= 0)
      drivePath = snapshot.blocks.at(index).drivePath;
  }
  if (drivePath.isEmpty() && snapshot.drives.contains(device))
    drivePath = device;
  if (drivePath.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("The drive was not found"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      drivePath, QString::fromLatin1(kUDisksDriveInterface),
      QStringLiteral("PowerOff"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The power-off request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("power-off-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not power off the drive")));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device.isEmpty() ? drivePath : device},
      {QStringLiteral("drive"), drivePath},
      {QStringLiteral("poweredOff"), true},
  });
}

vb::Result<ListingResult> DeviceService::adminList(const QString &path, bool showHidden,
                                                    const CancelToken &cancel) {
  return adminListResult(_impl->admin, path, showHidden, cancel);
}

vb::Result<StatResult> DeviceService::adminStat(const QString &path,
                                                const CancelToken &cancel) {
  return adminStatResult(_impl->admin, path, cancel);
}

vb::Result<CapabilitiesResult> DeviceService::adminCapabilities(
    const QString &path, const CancelToken &cancel) {
  return adminCapabilitiesResult(_impl->admin, path, cancel);
}

vb::Result<SetExecutableResult> DeviceService::adminSetExecutable(
    const QString &path, bool executable, const CancelToken &cancel) {
  return adminSetExecutableResult(_impl->admin, path, executable, cancel);
}

vb::Result<UsageResult> DeviceService::adminUsage(const QString &path,
                                                  const CancelToken &cancel) {
  return adminUsageResult(_impl->admin, path, cancel);
}

Reply DeviceService::adminSearch(const QString &path, const QString &query,
                                 bool showHidden, int limit,
                                 const CancelToken &cancel) {
  return adminSearchResult(_impl->admin, path, query, showHidden, limit,
                           cancel);
}

Reply DeviceService::adminOpen(const QString &path, const CancelToken &cancel) {
  QString error;
  if (!adminOpenPath(_impl->admin, path, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("path"), path}});
}

vb::Result<EntryOperationResult> DeviceService::adminMkdir(
    const QString &path, const CancelToken &cancel) {
  return adminMkdirResult(_impl->admin, path, cancel);
}

vb::Result<EntryOperationResult> DeviceService::adminNewFile(
    const QString &path, const CancelToken &cancel) {
  return adminNewFileResult(_impl->admin, path, cancel);
}

vb::Result<EntryOperationResult> DeviceService::adminRename(
    const QString &path, const QString &name, const CancelToken &cancel) {
  return adminRenameResult(_impl->admin, path, name, cancel);
}

vb::Result<DeleteResult> DeviceService::adminRemove(const DeleteRequest &request,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel) {
  return adminRemoveResult(_impl->admin, request, id, cancel);
}

vb::Result<TransferResult> DeviceService::adminCopy(const TransferRequest &request,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel) {
  return adminCopyResult(_impl->admin, request, id, cancel);
}
