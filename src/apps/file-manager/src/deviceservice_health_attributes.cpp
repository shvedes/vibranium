#include "deviceservice_common.h"

namespace vb::filemanager::deviceinternal {

static QString ataAttributeLabel(int id)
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

static QString prettifyAtaAttributeName(const QString &raw)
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

} // namespace vb::filemanager::deviceinternal
