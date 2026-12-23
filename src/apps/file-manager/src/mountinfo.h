#pragma once

#include <QByteArray>
#include <QList>
#include <QString>
#include <QVector>

namespace vb::filemanager {

struct MountEntry {
  QString mountPoint;
  QString source;
  QString fsType;
  QString options;
  QString superOptions;
};

// Decode the kernel's octal escapes for spaces, tabs, newlines and backslashes
// in /proc/self/mountinfo fields (for example \040 or \134).
inline QString decodeMountField(const QByteArray &field)
{
  QByteArray out;
  out.reserve(field.size());
  qsizetype i = 0;
  while (i < field.size()) {
    if (field.at(i) == '\\' && i + 3 < field.size()) {
      const char a = field.at(i + 1);
      const char b = field.at(i + 2);
      const char c = field.at(i + 3);
      if (a >= '0' && a <= '7' && b >= '0' && b <= '7' &&
          c >= '0' && c <= '7') {
        out.append(char((a - '0') * 64 + (b - '0') * 8 + (c - '0')));
        i += 4;
        continue;
      }
    }
    out.append(field.at(i++));
  }
  return QString::fromLocal8Bit(out);
}

inline bool parseMountInfoLine(const QByteArray &line, MountEntry *entry)
{
  if (line.isEmpty() || entry == nullptr)
    return false;
  const QList<QByteArray> fields = line.split(' ');
  const int separator = fields.indexOf(QByteArrayLiteral("-"));
  if (separator < 6 || separator + 3 >= fields.size())
    return false;
  entry->mountPoint = decodeMountField(fields.at(4));
  entry->options = decodeMountField(fields.at(5));
  entry->fsType = decodeMountField(fields.at(separator + 1));
  entry->source = decodeMountField(fields.at(separator + 2));
  entry->superOptions = decodeMountField(fields.at(separator + 3));
  return true;
}

inline QVector<MountEntry> parseMountInfo(const QByteArray &data)
{
  QVector<MountEntry> entries;
  for (const QByteArray &line : data.split('\n')) {
    MountEntry entry;
    if (parseMountInfoLine(line, &entry))
      entries.append(entry);
  }
  return entries;
}

} // namespace vb::filemanager
