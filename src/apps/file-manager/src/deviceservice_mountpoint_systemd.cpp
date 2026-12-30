#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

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

SystemdUnitState querySystemdUnit(const QString &unitName, const CancelToken *cancel,
                                 bool allowCancellation)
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

static QStringList systemdUnitDirectories()
{
  const QString override = qEnvironmentVariable("VB_FILE_MANAGER_SYSTEMD_UNIT_DIRS");
  if (!override.isEmpty())
    return override.split(QLatin1Char(':'), Qt::SkipEmptyParts);
  return {QStringLiteral("/etc/systemd/system"),
          QStringLiteral("/run/systemd/system"),
          QStringLiteral("/usr/local/lib/systemd/system"),
          QStringLiteral("/usr/lib/systemd/system")};
}

static bool unitFileEnabled(const QString &unitName)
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

static UnitFileMountFields parseUnitFileMountFields(const QString &contents)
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

} // namespace vb::filemanager::deviceinternal
