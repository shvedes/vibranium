#include "deviceservice_common.h"

Q_DECLARE_METATYPE(vb::filemanager::deviceinternal::MountPointFstabItem)
Q_DECLARE_METATYPE(vb::filemanager::deviceinternal::MountPointSystemdProperty)
Q_DECLARE_METATYPE(vb::filemanager::deviceinternal::MountPointSystemdProperties)
Q_DECLARE_METATYPE(vb::filemanager::deviceinternal::MountPointAuxUnit)
Q_DECLARE_METATYPE(vb::filemanager::deviceinternal::MountPointAuxUnits)


namespace vb::filemanager::deviceinternal {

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

static int envTimeout(const char *name, int fallback)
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

DBusCallResult callDBusAsync(const QString &service, const QString &path,
                             const QString &interface, const QString &method,
                             const QVariantList &arguments, int timeoutMs,
                             const CancelToken *cancel,
                             bool allowCancellation)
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
                              bool saved, const QJsonObject &extra)
{
  QJsonObject result = extra;
  result.insert(QStringLiteral("ok"), false);
  result.insert(QStringLiteral("code"), code);
  result.insert(QStringLiteral("message"), message);
  result.insert(QStringLiteral("saved"), saved);
  return result;
}

Reply structuredFailureReply(const QString &code, const QString &message,
                             bool saved, const QJsonObject &extra)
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
                                int timeoutMs, const CancelToken *cancel,
                                bool allowCancellation)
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
  item.properties = vb::filemanager::deviceinternal::fstabPropertyMap(entry);
  return item;
}

static bool fstabUsesStableUuid(const QString &fsname, const QString &uuid)
{
  return fsname == mountpoint::stableFilesystemName(uuid)
      || fsname == QStringLiteral("/dev/disk/by-uuid/") + uuid;
}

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
    if (!vb::filemanager::deviceinternal::fstabDataFromConfig(out.managedItem, &out.managed)) {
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


} // namespace vb::filemanager::deviceinternal
