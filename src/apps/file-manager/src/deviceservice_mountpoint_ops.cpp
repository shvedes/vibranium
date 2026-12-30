#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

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

} // namespace vb::filemanager::deviceinternal
