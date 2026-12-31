#include "mountinfo.h"

#include <QByteArray>
#include <QTextStream>

using vb::filemanager::MountEntry;
using vb::filemanager::decodeMountField;
using vb::filemanager::parseMountInfo;

int main()
{
  const QString spaced = decodeMountField(QByteArrayLiteral("/media/My\\040Disk"));
  if (spaced != QStringLiteral("/media/My Disk"))
    return 1;
  const QString escaped =
      decodeMountField(QByteArrayLiteral("/mnt/tab\\011name\\012line\\134slash"));
  if (escaped != QStringLiteral("/mnt/tab\tname\nline\\slash"))
    return 2;
  const QString literal =
      decodeMountField(QByteArrayLiteral("/mnt/keep\\q\\40"));
  if (literal != QStringLiteral("/mnt/keep\\q\\40"))
    return 3;

  const QByteArray data =
      "36 35 98:0 / / rw,noatime shared:1 - ext4 /dev/root rw\n"
      "72 36 8:1 / /media/My\\040Disk rw,relatime shared:31 - "
      "ext4 /dev/sdb1 rw,errors=remount-ro\n"
      "bad line\n"
      "80 72 0:42 / /run/user/1000/doc rw shared:44 - fuse "
      "gvfsd-fuse rw,user_id=1000\n";
  const QVector<MountEntry> entries = parseMountInfo(data);
  if (entries.size() != 3)
    return 4;
  if (entries.at(1).mountPoint != QStringLiteral("/media/My Disk") ||
      entries.at(1).source != QStringLiteral("/dev/sdb1") ||
      entries.at(1).fsType != QStringLiteral("ext4") ||
      entries.at(1).options != QStringLiteral("rw,relatime") ||
      entries.at(1).superOptions != QStringLiteral("rw,errors=remount-ro"))
    return 5;
  if (entries.at(2).mountPoint != QStringLiteral("/run/user/1000/doc") ||
      entries.at(2).fsType != QStringLiteral("fuse") ||
      entries.at(2).source != QStringLiteral("gvfsd-fuse"))
    return 6;

  MountEntry empty;
  if (parseMountInfoLine(QByteArray(), &empty) ||
      parseMountInfoLine(QByteArrayLiteral("1 2 3:4 / /mnt rw - ext4"), &empty))
    return 7;

  QTextStream(stdout) << "escapes, spaces and optional fields decode\n";
  return 0;
}
