#include "mountpoint.h"

#include <QCoreApplication>
#include <QString>
#include <QStringList>
#include <QTextStream>

#include <cstdio>

using namespace vb::filemanager::mountpoint;

namespace {

int failures = 0;

void check(bool condition, const char *label)
{
    if (condition)
        return;
    std::fprintf(stderr, "FAIL: %s\n", label);
    ++failures;
}

void checkEq(const QString &actual, const QString &expected, const char *label)
{
    if (actual == expected)
        return;
    std::fprintf(stderr, "FAIL: %s\n  expected=[%s]\n  actual  =[%s]\n",
                 label, expected.toUtf8().constData(), actual.toUtf8().constData());
    ++failures;
}

void testPaths()
{
    for (const char *value : {"/mnt/Data", "/media/My Disk", "/mnt/A.B_c-d",
                              "/mnt/Example Disk/Sub", "/media/usb", "/data",
                              "/data/My Disk", "/srv-data/disk", "/MNT/data"}) {
        check(validDestinationPath(QString::fromLatin1(value)), value);
    }
    for (const char *value : {"", "/", "/mnt", "/media", "/etc", "/etc/data",
                              "/usr/local", "/home/user", "/tmp/foo", "/var/lib/foo",
                              "/run/media/user/Disk", "/opt/app", "/srv/data",
                              "/proc/foo", "/sys/foo", "/dev/foo", "/boot/foo",
                              "/bin/foo", "/sbin/foo", "/root/foo", "/snap/foo",
                              "/lost+found/x", "/lib/foo", "/lib32/foo", "/lib64/foo",
                              "/libx32/foo", "/mnt/", "/data/", "/mnt//data",
                              "/mnt/../etc", "/mnt/./data", "/data/../etc",
                              "/mnt/ disk", "/mnt/disk ", "/mnt/a\nb",
                              "/mnt/a\rb", "/mnt/a\tb", "/mnt/a%b", "/mnt/a#b",
                              "/mnt/a\\b", "mnt/data", "/mnt/foo/.."}) {
        check(!validDestinationPath(QString::fromLatin1(value)), value);
    }
    const QString tooLong = QStringLiteral("/mnt/") + QString(1020, QLatin1Char('a'));
    check(!validDestinationPath(tooLong), "overlong destination");
    const QString maxLength = QStringLiteral("/mnt/") + QString(1019, QLatin1Char('a'));
    check(validDestinationPath(maxLength), "1024-byte destination");

    for (const char *value : {"/run/media/user/Disk", "/media/user/Disk",
                              "/mnt/Data", "/run/media/user/My Disk", "/data",
                              "/data/My Disk", "/srv-data/disk"}) {
        check(validMoveSourcePath(QString::fromLatin1(value)), value);
    }
    for (const char *value : {"", "/", "/mnt", "/media", "/home/user/Disk",
                              "/run/user/1000/doc", "/run/media", "/run/media/../x",
                              "/run/foo/bar", "/mnt/../x", "/run/media/user/Disk/",
                              "/etc/foo", "/tmp/disk", "/var/lib/disk", "/data/"}) {
        check(!validMoveSourcePath(QString::fromLatin1(value)), value);
    }
    check(validMountPathComponent(QStringLiteral("My Disk")), "mount component");
    check(!validMountPathComponent(QStringLiteral("..")), "dot-dot component");
    check(!validMountPathComponent(QStringLiteral("a/b")), "slash component");
}

void testEscaping()
{
    struct Case {
        const char *path;
        const char *unit;
    };
    const Case cases[] = {
        {"/mnt/Example Disk", "mnt-Example\\x20Disk.mount"},
        {"/media/foo", "media-foo.mount"},
        {"/mnt/a-b", "mnt-a\\x2db.mount"},
        {"/mnt/-", "mnt-\\x2d.mount"},
        {"/mnt/.hidden", "mnt-.hidden.mount"},
        {"/mnt/foo.bar", "mnt-foo.bar.mount"},
        {"/mnt/foo_bar", "mnt-foo_bar.mount"},
        {"/mnt/a:b", "mnt-a:b.mount"},
        {"/mnt/foo//bar", "mnt-foo-bar.mount"},
        {"/mnt/./foo", "mnt-foo.mount"},
        {"/mnt/foo/", "mnt-foo.mount"},
        {"/", "-.mount"},
        {"//mnt/foo", "mnt-foo.mount"},
        {"/../foo", "foo.mount"},
        {"/..", "-.mount"},
        {"/mnt/..", ""},
        {"/mnt/../foo", ""},
        {"/mnt/foo/../bar", ""},
        {"/mnt/caf\xc3\xa9", "mnt-caf\\xc3\\xa9.mount"},
        {"/mnt/100%", "mnt-100\\x25.mount"},
        {"/mnt/a\\b", "mnt-a\\x5cb.mount"},
        {"/mnt/foo\tbar", "mnt-foo\\x09bar.mount"},
        {"/mnt/.", "mnt.mount"},
        {"/mnt/...", "mnt-....mount"},
    };
    for (const Case &entry : cases)
        checkEq(escapeMountUnitName(QString::fromUtf8(entry.path)),
                QString::fromLatin1(entry.unit), entry.path);

    check(escapeMountUnitName(QString()).isEmpty(), "empty path");
    check(escapeMountUnitName(QStringLiteral("relative/path")).isEmpty(), "relative path");
    check(escapeMountUnitName(QStringLiteral("/mnt/bad%1"))
                  .isEmpty() == false, "percent path still escapes");
    QString withNul = QStringLiteral("/mnt/a");
    withNul.append(QChar::Null);
    check(escapeMountUnitName(withNul).isEmpty(), "NUL path");
    const QString longPath = QStringLiteral("/mnt/") + QString(260, QLatin1Char('a'));
    check(escapeMountUnitName(longPath).isEmpty(), "overlong unit name");
}

void testOptions()
{
    MountSettings defaults;
    QString options;
    QString error;
    check(buildMountOptions(defaults, QStringLiteral("ext4"), &options, &error),
          "default ext4 options build");
    checkEq(options, QStringLiteral("rw,exec,nosuid,nodev,noauto,x-vibranium-managed"),
            "default ext4 options");

    MountSettings vfat;
    vfat.readOnly = true;
    vfat.executable = true;
    vfat.suid = true;
    vfat.deviceNodes = true;
    vfat.startup = true;
    vfat.options = QStringLiteral("uid=1000, gid=1000, umask=022;compress=zstd;noatime");
    check(buildMountOptions(vfat, QStringLiteral("vfat"), &options, &error),
          "vfat options build");
    checkEq(options,
            QStringLiteral("ro,exec,suid,dev,nofail,uid=1000,gid=1000,umask=022,compress=zstd,noatime,x-vibranium-managed"),
            "vfat options");
    check(hasManagedMarker(options), "marker present");
    check(!hasManagedMarker(QStringLiteral("rw,noauto")), "marker absent");

    MountSettings userMount;
    userMount.allowUserMount = true;
    userMount.executable = true;
    userMount.suid = true;
    userMount.deviceNodes = true;
    userMount.startup = true;
    check(buildMountOptions(userMount, QStringLiteral("ext4"), &options, &error),
          "user mount options build");
    checkEq(options,
            QStringLiteral("rw,user,exec,suid,dev,nofail,x-vibranium-managed"),
            "user option placed before explicit switches");
    MountSettings parsedUser;
    check(parseManagedOptions(options, QStringLiteral("ext4"), &parsedUser, &error),
          "parse managed user options");
    check(parsedUser.allowUserMount && parsedUser.executable && parsedUser.suid
              && parsedUser.deviceNodes && parsedUser.startup && parsedUser.options.isEmpty(),
          "user option round-trips as a switch");

    MountSettings semicolon;
    semicolon.options = QStringLiteral("compress=zstd;noatime");
    check(buildMountOptions(semicolon, QStringLiteral("ext4"), &options, &error),
          "semicolon options build");
    checkEq(options,
            QStringLiteral("rw,exec,nosuid,nodev,noauto,compress=zstd,noatime,x-vibranium-managed"),
            "semicolon options normalized");

    MountSettings parsed;
    check(parseManagedOptions(options, QStringLiteral("ext4"), &parsed, &error),
          "parse managed ext4 extra options");
    checkEq(parsed.options, QStringLiteral("compress=zstd,noatime"),
            "parsed ext4 extra options");

    MountSettings parsedVfat;
    vfat.options = QStringLiteral("uid=1000, gid=1000, umask=022;compress=zstd;noatime");
    check(buildMountOptions(vfat, QStringLiteral("vfat"), &options, &error)
              && parseManagedOptions(options, QStringLiteral("vfat"), &parsedVfat, &error),
          "parse managed vfat options");
    check(parsedVfat.readOnly && parsedVfat.executable && parsedVfat.suid
              && parsedVfat.deviceNodes && parsedVfat.startup
              && parsedVfat.options == QLatin1String("uid=1000,gid=1000,umask=022,compress=zstd,noatime"),
          "parsed vfat settings round-trip");

    MountSettings parsedExt4;
    check(parseManagedOptions(
              QStringLiteral("rw,noexec,nosuid,nodev,relatime,noauto,x-vibranium-managed"),
              QStringLiteral("ext4"), &parsedExt4, &error),
          "parse legacy ext4 managed options");
    check(!parsedExt4.startup && !parsedExt4.readOnly
              && parsedExt4.options == QLatin1String("relatime"),
          "legacy relatime parsed as option");

    const MountSettings liveExt4 = mountedOptionsSettings(
        QStringLiteral("ro,noexec,nosuid,nodev,relatime"),
        QStringLiteral("rw,errors=remount-ro"), QStringLiteral("ext4"));
    check(liveExt4.readOnly && !liveExt4.executable && !liveExt4.suid
              && !liveExt4.deviceNodes && !liveExt4.startup
              && !liveExt4.allowUserMount
              && liveExt4.options == QLatin1String("relatime,errors=remount-ro"),
          "live ext4 options prefilled");
    const MountSettings liveVfat = mountedOptionsSettings(
        QStringLiteral("rw,relatime"),
        QStringLiteral("rw,uid=1000,uid=2000,dmask=0022,fmask=0133,"
                       "iocharset=utf8,noauto,uid=bad"),
        QStringLiteral("vfat"));
    check(!liveVfat.readOnly && liveVfat.executable && liveVfat.suid
              && liveVfat.deviceNodes
              && liveVfat.options == QLatin1String("relatime,uid=1000,dmask=0022,"
                                                   "fmask=0133,iocharset=utf8"),
          "live vfat options prefilled and unsafe tokens skipped");
    const MountSettings liveDup = mountedOptionsSettings(
        QStringLiteral("rw,relatime"), QStringLiteral("rw,relatime"),
        QStringLiteral("ext4"));
    check(liveDup.options == QLatin1String("relatime"), "live options deduplicated");
    const MountSettings liveUser = mountedOptionsSettings(
        QStringLiteral("rw,user"), QString(), QStringLiteral("ext4"));
    check(liveUser.allowUserMount && liveUser.options.isEmpty(),
          "live user option detected");
    const MountSettings liveMasks = mountedOptionsSettings(
        QStringLiteral("rw,umask=022,dmask=022"), QString(), QStringLiteral("vfat"));
    check(liveMasks.options == QLatin1String("umask=022"),
          "live conflicting masks keep first option");

    MountSettings bad = defaults;
    bad.options = QStringLiteral("ro");
    check(!buildMountOptions(bad, QStringLiteral("ext4"), &options, &error),
          "reserved option rejected");
    bad.options = QStringLiteral("x-vibranium-managed");
    check(!buildMountOptions(bad, QStringLiteral("ext4"), &options, &error),
          "managed marker rejected in input");
    check(!buildMountOptions(defaults, QStringLiteral("crypto_LUKS"), &options, &error),
          "unsupported filesystem rejected");
    bad = defaults;
    bad.options = QStringLiteral("uid=1000");
    check(!buildMountOptions(bad, QStringLiteral("ext4"), &options, &error),
          "mask option rejected on ext4");
    for (const char *raw : {"exec", "uid=1,uid=2", "umask=022,dmask=022",
                            "dmask=999", "uid=4294967295", "uid=-1",
                            "x-systemd.automount", "uid=1\nType=x",
                            "uid=1,", ",uid=1", "uid=4294967294",
                            "gid=1000,fmask=027", "compress=zstd:3", "subvol=/@",
                            "ro", "bind", "user", "users", "x-vibranium-managed",
                            "foo=bar baz"}) {
        bad = defaults;
        bad.options = QString::fromLatin1(raw);
        const bool expect = QString::fromLatin1(raw) == QLatin1String("uid=4294967294")
            || QString::fromLatin1(raw) == QLatin1String("gid=1000,fmask=027")
            || QString::fromLatin1(raw) == QLatin1String("compress=zstd:3")
            || QString::fromLatin1(raw) == QLatin1String("subvol=/@");
        check(buildMountOptions(bad, QStringLiteral("vfat"), &options, &error) == expect,
              raw);
    }

    for (const char *raw : {"rw,noexec,nosuid,nodev,noauto",
                            "rw,noexec,nosuid,nodev,noauto,unknown",
                            "rw,noexec,nosuid,nodev,noauto,x-vibranium-managed,x-systemd.automount",
                            "rw,noexec,nosuid,nodev,noauto,x-vibranium-managed,bind",
                            "rw,noexec,nosuid,nodev,noauto,x-vibranium-managed,uid=1,uid=2",
                            "rw,noexec,nosuid,nodev,noauto,x-vibranium-managed,umask=022,dmask=022",
                            "rw,noexec,nosuid,nodev,noauto,,x-vibranium-managed"}) {
        check(!parseManagedOptions(QString::fromLatin1(raw), QStringLiteral("vfat"),
                                   &parsed, &error),
              raw);
    }
    check(parseManagedOptions(
              QStringLiteral("defaults,rw,noexec,nosuid,nodev,noauto,x-vibranium-managed"),
              QStringLiteral("ext4"), &parsed, &error)
              && parsed.options.isEmpty(),
          "defaults token tolerated");
    check(parseManagedOptions(
              QStringLiteral("rw,nosuid,nodev,noauto,x-vibranium-managed"),
              QStringLiteral("ext4"), &parsed, &error)
              && parsed.executable,
          "managed options without exec or noexec allow executing programs");

    check(isSupportedFilesystem(QStringLiteral("ext4")), "ext4 supported");
    check(isSupportedFilesystem(QStringLiteral("ntfs3")), "ntfs3 supported");
    check(!isSupportedFilesystem(QStringLiteral("tmpfs")), "tmpfs unsupported");
    check(supportsMaskOptions(QStringLiteral("exfat")), "exfat mask options");
    check(!supportsMaskOptions(QStringLiteral("ext4")), "ext4 has no mask options");
}

void testIdentity()
{
    checkEq(stableFilesystemName(QStringLiteral("abcd-1234")),
            QStringLiteral("UUID=abcd-1234"), "stable identifier");
    for (const char *value : {"uuid-backup", "ABCD-0102", "a", "a.b_c-d"})
        check(validUuid(QString::fromLatin1(value)), value);
    for (const char *value : {"", "-bad", "has space", "a/b", "a=b", "a,b",
                              "a\nb", QString(129, QLatin1Char('a')).toLatin1().constData()})
        check(!validUuid(QString::fromLatin1(value)), value);
    for (const char *value : {"/dev/sdb1", "/dev/disk/by-uuid/abcd", "/dev/fake0"})
        check(validDeviceReference(QString::fromLatin1(value)), value);
    for (const char *value : {"", "/dev/", "sdb1", "/dev/../sda", "/dev/a b",
                              "/dev/a\nb", "/etc/passwd"})
        check(!validDeviceReference(QString::fromLatin1(value)), value);
}

} // namespace

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    if (argc > 1 && QString::fromLatin1(argv[1]) == QLatin1String("--escape")) {
        QTextStream out(stdout);
        for (int i = 2; i < argc; ++i)
            out << escapeMountUnitName(QString::fromUtf8(argv[i])) << '\n';
        return 0;
    }
    testPaths();
    testEscaping();
    testOptions();
    testIdentity();
    if (failures != 0)
        return 1;
    std::printf("OK\n");
    return 0;
}
