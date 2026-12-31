#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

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

static UDisksErrorKind classifyUDisksError(const UDisksReply &reply)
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

static QString criticalWarningLabel(const QString &warning)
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

static QString criticalWarningsText(const QJsonValue &value)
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
    const vb::filemanager::deviceinternal::ResolvedHealthTarget target = vb::filemanager::deviceinternal::healthTargetForReference(snapshot, device);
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
    const vb::filemanager::deviceinternal::ResolvedHealthTarget target = vb::filemanager::deviceinternal::healthTargetForReference(snapshot, reference);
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

static int healthStatusSeverity(const QString &status)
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

} // namespace vb::filemanager::deviceinternal
