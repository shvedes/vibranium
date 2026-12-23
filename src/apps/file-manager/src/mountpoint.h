#pragma once

#include <QByteArray>
#include <QRegularExpression>
#include <QString>
#include <QStringList>

namespace vb::filemanager::mountpoint {

// Custom fstab option recognised by this app. Options beginning with "x-" are
// reserved for fstab-maintaining programs by fstab(5) and ignored by mount(8).
inline constexpr const char *kManagedMarker = "x-vibranium-managed";

inline bool isSupportedFilesystem(const QString &type)
{
    static const QStringList supported{
        QStringLiteral("ext2"), QStringLiteral("ext3"), QStringLiteral("ext4"),
        QStringLiteral("btrfs"), QStringLiteral("xfs"), QStringLiteral("f2fs"),
        QStringLiteral("vfat"), QStringLiteral("exfat"), QStringLiteral("ntfs"),
        QStringLiteral("ntfs3"), QStringLiteral("iso9660"), QStringLiteral("udf"),
    };
    return supported.contains(type);
}

inline bool supportsMaskOptions(const QString &type)
{
    return type == QLatin1String("vfat") || type == QLatin1String("exfat")
        || type == QLatin1String("ntfs") || type == QLatin1String("ntfs3");
}

inline bool validMountPathComponent(const QString &part)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9._ -]+$"));
    return !part.isEmpty() && part == part.trimmed() && part != QLatin1String(".")
        && part != QLatin1String("..") && pattern.match(part).hasMatch();
}

// Top-level directories reserved by the Linux Filesystem Hierarchy Standard.
// Mounting at or below them could hide system files or break the running
// system. /mnt and /media are the exceptions: they exist to hold mounts, so
// their children are allowed but the directories themselves are not targets.
inline bool isReservedFilesystemRoot(const QString &root)
{
    static const QStringList reserved{
        QStringLiteral("bin"), QStringLiteral("boot"), QStringLiteral("dev"),
        QStringLiteral("etc"), QStringLiteral("home"), QStringLiteral("lib"),
        QStringLiteral("lib32"), QStringLiteral("lib64"), QStringLiteral("libx32"),
        QStringLiteral("lost+found"), QStringLiteral("opt"), QStringLiteral("proc"),
        QStringLiteral("root"), QStringLiteral("run"), QStringLiteral("sbin"),
        QStringLiteral("snap"), QStringLiteral("srv"), QStringLiteral("sys"),
        QStringLiteral("tmp"), QStringLiteral("usr"), QStringLiteral("var"),
    };
    return reserved.contains(root);
}

// Checks the shape of a destination without touching the filesystem. Any
// absolute path outside the Linux Filesystem Hierarchy Standard is accepted;
// /mnt and /media remain valid parents, but their roots are not targets.
// Traversal, repeated or trailing separators, control characters and the
// characters that make fstab/systemd unit syntax ambiguous are rejected.
inline bool validDestinationPath(const QString &path)
{
    if (path.isEmpty() || path.size() > 1024 || !path.startsWith(QLatin1Char('/'))
        || path.endsWith(QLatin1Char('/')) || path.contains(QChar::Null))
        return false;
    const QStringList parts = path.split(QLatin1Char('/'));
    if (parts.size() < 2 || parts.at(0) != QString())
        return false;
    for (int i = 1; i < parts.size(); ++i) {
        if (!validMountPathComponent(parts.at(i)))
            return false;
    }
    const QString root = parts.at(1);
    if (root == QLatin1String("mnt") || root == QLatin1String("media"))
        return parts.size() >= 3;
    return !isReservedFilesystemRoot(root);
}

// Existing mounts may live at any safe destination path or under udisks's
// /run/media tree. The old path is read, never created, so /run/media is the
// only reserved root that is accepted as a move source.
inline bool validMoveSourcePath(const QString &path)
{
    if (path.isEmpty() || path.size() > 1024 || !path.startsWith(QLatin1Char('/'))
        || path.endsWith(QLatin1Char('/')) || path.contains(QChar::Null))
        return false;
    const QStringList parts = path.split(QLatin1Char('/'));
    if (parts.size() < 2 || parts.at(0) != QString())
        return false;
    const QString root = parts.at(1);
    const bool runMedia = root == QLatin1String("run") && parts.size() >= 4
        && parts.at(2) == QLatin1String("media");
    int first = 1;
    if (runMedia) {
        first = 3;
    } else if (root == QLatin1String("mnt") || root == QLatin1String("media")) {
        if (parts.size() < 3)
            return false;
        first = 2;
    } else if (isReservedFilesystemRoot(root)) {
        return false;
    }
    for (int i = 1; i < parts.size(); ++i) {
        if (i < first)
            continue;
        if (!validMountPathComponent(parts.at(i)))
            return false;
    }
    return true;
}

// systemd-escape --path --suffix=mount. Paths are simplified like
// systemd-escape: duplicate and trailing slashes and "." components disappear,
// leading ".." is discarded, and any remaining ".." is an error. A literal
// "-" becomes \x2d so it cannot be confused with the separator for "/". Only
// ASCII alphanumerics, ":", "_" and "." stay literal; an initial "." in the
// escaped string is escaped as well. Returns an empty string for an invalid
// path or a unit name longer than the 255-byte filename limit.
inline QString escapeMountUnitName(const QString &rawPath)
{
    if (rawPath.isEmpty() || !rawPath.startsWith(QLatin1Char('/'))
        || rawPath.contains(QChar::Null))
        return {};
    QStringList components;
    for (const QString &part : rawPath.split(QLatin1Char('/'), Qt::SkipEmptyParts)) {
        if (part == QLatin1String("."))
            continue;
        if (part == QLatin1String("..")) {
            if (components.isEmpty())
                continue;
            // Internal ".." is not simplified away by systemd-escape --path.
            components.append(part);
            continue;
        }
        components.append(part);
    }
    if (components.contains(QStringLiteral("..")))
        return {};
    if (components.isEmpty())
        return QStringLiteral("-.mount");

    const QByteArray path = components.join(QLatin1Char('/')).toUtf8();
    QByteArray escaped;
    bool first = true;
    for (const char ch : path) {
        const unsigned char byte = static_cast<unsigned char>(ch);
        auto escapeByte = [&escaped, byte]() {
            escaped += "\\x";
            static const char hex[] = "0123456789abcdef";
            escaped.append(hex[(byte >> 4) & 0x0f]);
            escaped.append(hex[byte & 0x0f]);
        };
        const bool alphanumeric = (byte >= 'A' && byte <= 'Z') || (byte >= 'a' && byte <= 'z')
            || (byte >= '0' && byte <= '9');
        // A dot is only escaped when it opens the unit name.
        const bool leadingDot = byte == '.' && first && escaped.isEmpty();
        if (byte == '/') {
            escaped += '-';
            first = false;
        } else if (byte == '-' ) {
            escaped += "\\x2d";
            first = false;
        } else if (alphanumeric || byte == ':' || byte == '_' || (byte == '.' && !leadingDot)) {
            escaped += char(byte);
            first = false;
        } else if (leadingDot) {
            escaped += "\\x2e";
            first = false;
        } else {
            escapeByte();
            first = false;
        }
    }
    escaped += ".mount";
    if (escaped.size() > 255)
        return {};
    return QString::fromLatin1(escaped);
}

struct MountSettings {
    bool readOnly = false;
    bool executable = true;
    bool suid = false;
    bool deviceNodes = false;
    bool startup = false;
    bool allowUserMount = false;
    QString options;
};

inline bool isMaskOptionKey(const QString &key)
{
    return key == QLatin1String("uid") || key == QLatin1String("gid")
        || key == QLatin1String("umask") || key == QLatin1String("dmask")
        || key == QLatin1String("fmask");
}

inline bool isReservedMountOption(const QString &key)
{
    static const QStringList reserved{
        QStringLiteral("ro"), QStringLiteral("rw"),
        QStringLiteral("exec"), QStringLiteral("noexec"),
        QStringLiteral("suid"), QStringLiteral("nosuid"),
        QStringLiteral("dev"), QStringLiteral("nodev"),
        QStringLiteral("auto"), QStringLiteral("noauto"),
        QStringLiteral("nofail"), QStringLiteral("fail"),
        QStringLiteral("defaults"),
        QStringLiteral("user"), QStringLiteral("users"),
        QStringLiteral("owner"), QStringLiteral("group"),
        QStringLiteral("nouser"), QStringLiteral("noowner"), QStringLiteral("nogrp"),
        QStringLiteral("bind"), QStringLiteral("rbind"),
        QStringLiteral("move"), QStringLiteral("remount"),
        QStringLiteral("loop"), QStringLiteral("offset"),
        QStringLiteral("sizelimit"), QStringLiteral("source"), QStringLiteral("target"),
        QStringLiteral("x-vibranium-managed"),
    };
    return reserved.contains(key) || key.startsWith(QLatin1String("x-systemd."));
}

// Validates one free-form mount option token. The dialog switches own the
// ro/rw, exec, suid, dev, auto/nofail and marker options; only the extra
// filesystem tuning options pass through here. uid, gid and the three mask
// options keep their strict numeric validation and remain limited to the
// filesystems that implement them.
inline bool validateMountOptionToken(const QString &entry, const QString &filesystem,
                                     QString *keyOut, QString *error)
{
    static const QRegularExpression keyPattern(
        QStringLiteral("^[A-Za-z0-9_][A-Za-z0-9_.-]*$"));
    static const QRegularExpression valuePattern(
        QStringLiteral("^[A-Za-z0-9._:@+/-]+$"));
    static const QRegularExpression idPattern(QStringLiteral("^[0-9]{1,10}$"));
    static const QRegularExpression maskPattern(QStringLiteral("^[0-7]{3,4}$"));
    const int eq = entry.indexOf(QLatin1Char('='));
    const QString key = eq >= 0 ? entry.left(eq) : entry;
    const QString value = eq >= 0 ? entry.mid(eq + 1) : QString();
    const bool hasValue = eq >= 0;
    if (!keyPattern.match(key).hasMatch()
        || (hasValue && !valuePattern.match(value).hasMatch())
        || isReservedMountOption(key)) {
        if (error != nullptr)
            *error = QStringLiteral("Unsupported or conflicting option: %1").arg(entry);
        return false;
    }
    if (isMaskOptionKey(key)) {
        if (!supportsMaskOptions(filesystem)) {
            if (error != nullptr)
                *error = QStringLiteral("This filesystem does not support uid, gid or mask options.");
            return false;
        }
        bool valid = false;
        if (hasValue && (key == QLatin1String("uid") || key == QLatin1String("gid"))) {
            if (idPattern.match(value).hasMatch()) {
                bool ok = false;
                const qulonglong number = value.toULongLong(&ok);
                valid = ok && number < 4294967295ULL;
            }
        } else if (hasValue) {
            valid = maskPattern.match(value).hasMatch();
        }
        if (!valid) {
            if (error != nullptr)
                *error = QStringLiteral("Unsupported or conflicting option: %1").arg(entry);
            return false;
        }
    }
    if (keyOut != nullptr)
        *keyOut = key;
    return true;
}

// Accepts comma- or semicolon-separated extra mount options and returns the
// normalized comma-separated form stored in fstab. Empty tokens, duplicates
// and options that conflict with the generated switches are rejected.
inline bool normalizeMountOptions(const QString &raw, const QString &filesystem,
                                  QString *normalized, QString *error)
{
    if (normalized != nullptr)
        normalized->clear();
    if (raw.size() > 512) {
        if (error != nullptr)
            *error = QStringLiteral("Mount options are too long.");
        return false;
    }
    if (raw.trimmed().isEmpty())
        return true;
    QStringList out;
    QStringList seen;
    bool sawUmask = false;
    bool sawDmask = false;
    bool sawFmask = false;
    const QString separated = QString(raw).replace(QLatin1Char(';'), QLatin1Char(','));
    for (const QString &rawEntry : separated.split(QLatin1Char(','))) {
        const QString entry = rawEntry.trimmed();
        if (entry.isEmpty()) {
            if (error != nullptr)
                *error = QStringLiteral("Invalid mount options.");
            return false;
        }
        QString key;
        if (!validateMountOptionToken(entry, filesystem, &key, error))
            return false;
        if (seen.contains(key)) {
            if (error != nullptr)
                *error = QStringLiteral("Unsupported or conflicting option: %1").arg(entry);
            return false;
        }
        seen.append(key);
        sawUmask = sawUmask || key == QLatin1String("umask");
        sawDmask = sawDmask || key == QLatin1String("dmask");
        sawFmask = sawFmask || key == QLatin1String("fmask");
        out.append(entry);
    }
    if (sawUmask && (sawDmask || sawFmask)) {
        if (error != nullptr)
            *error = QStringLiteral("Use umask or explicit file and directory masks.");
        return false;
    }
    if (normalized != nullptr)
        *normalized = out.join(QLatin1Char(','));
    return true;
}

inline bool buildMountOptions(const MountSettings &settings, const QString &filesystem,
                              QString *options, QString *error)
{
    if (options != nullptr)
        options->clear();
    if (!isSupportedFilesystem(filesystem)) {
        if (error != nullptr)
            *error = QStringLiteral("This filesystem cannot be configured here.");
        return false;
    }
    QString extra;
    QString optionError;
    if (!normalizeMountOptions(settings.options, filesystem, &extra, &optionError)) {
        if (error != nullptr)
            *error = optionError;
        return false;
    }
    QStringList parts;
    parts.append(settings.readOnly ? QStringLiteral("ro") : QStringLiteral("rw"));
    // fstab's user option implies noexec/nosuid/nodev; place it before the
    // explicit switches so the selected checkboxes override those defaults.
    if (settings.allowUserMount)
        parts.append(QStringLiteral("user"));
    parts.append(settings.executable ? QStringLiteral("exec") : QStringLiteral("noexec"));
    parts.append(settings.suid ? QStringLiteral("suid") : QStringLiteral("nosuid"));
    parts.append(settings.deviceNodes ? QStringLiteral("dev") : QStringLiteral("nodev"));
    parts.append(settings.startup ? QStringLiteral("nofail") : QStringLiteral("noauto"));
    if (!extra.isEmpty())
        parts.append(extra);
    parts.append(QString::fromLatin1(kManagedMarker));
    if (options != nullptr)
        *options = parts.join(QLatin1Char(','));
    return true;
}

inline bool hasManagedMarker(const QString &options)
{
    for (const QString &token : options.split(QLatin1Char(','))) {
        if (token.trimmed() == QLatin1String(kManagedMarker))
            return true;
    }
    return false;
}

// Parses an app-managed fstab options string back into the dialog switches.
// Unknown or malformed options are rejected instead of being silently dropped
// when the entry is edited and saved again.
inline bool parseManagedOptions(const QString &options, const QString &filesystem,
                                MountSettings *settings, QString *error)
{
    if (settings == nullptr)
        return false;
    MountSettings out;
    out.executable = true; // kernel default; only noexec removes execute access
    out.startup = true; // absence of noauto means mounting at boot
    bool sawManaged = false;
    bool sawUmask = false;
    bool sawDmask = false;
    bool sawFmask = false;
    QStringList parsed;
    QStringList seen;
    for (const QString &rawToken : options.split(QLatin1Char(','))) {
        const QString token = rawToken.trimmed();
        if (token.isEmpty()) {
            if (error != nullptr)
                *error = QStringLiteral("The saved mount options are invalid.");
            return false;
        }
        if (token == QLatin1String("ro")) {
            out.readOnly = true;
        } else if (token == QLatin1String("rw")) {
            out.readOnly = false;
        } else if (token == QLatin1String("exec")) {
            out.executable = true;
        } else if (token == QLatin1String("noexec")) {
            out.executable = false;
        } else if (token == QLatin1String("suid")) {
            out.suid = true;
        } else if (token == QLatin1String("nosuid")) {
            out.suid = false;
        } else if (token == QLatin1String("dev")) {
            out.deviceNodes = true;
        } else if (token == QLatin1String("nodev")) {
            out.deviceNodes = false;
        } else if (token == QLatin1String("noauto")) {
            out.startup = false;
        } else if (token == QLatin1String("nofail")) {
            // Saved startup mount; no separate dialog control.
        } else if (token == QLatin1String("user")) {
            out.allowUserMount = true;
        } else if (token == QLatin1String("defaults")) {
            // Tolerated for hand-written values; the explicit defaults match.
        } else if (token == QLatin1String(kManagedMarker)) {
            sawManaged = true;
        } else {
            QString key;
            QString optionError;
            if (!validateMountOptionToken(token, filesystem, &key, &optionError)) {
                if (error != nullptr)
                    *error = optionError.contains(QLatin1String("does not support"))
                        ? optionError
                        : QStringLiteral("The saved mount options contain an unsupported option.");
                return false;
            }
            if (seen.contains(key)) {
                if (error != nullptr)
                    *error = QStringLiteral("The saved mount options conflict.");
                return false;
            }
            seen.append(key);
            sawUmask = sawUmask || key == QLatin1String("umask");
            sawDmask = sawDmask || key == QLatin1String("dmask");
            sawFmask = sawFmask || key == QLatin1String("fmask");
            parsed.append(token);
        }
    }
    if (!sawManaged || !isSupportedFilesystem(filesystem)) {
        if (error != nullptr)
            *error = QStringLiteral("The saved mount options are invalid.");
        return false;
    }
    if (sawUmask && (sawDmask || sawFmask)) {
        if (error != nullptr)
            *error = QStringLiteral("The saved mount options conflict.");
        return false;
    }
    out.options = parsed.join(QLatin1Char(','));
    *settings = out;
    return true;
}

// Reads the effective flags and filesystem options of an active mount. The
// dialog uses this for every active mount, so a mounted filesystem shows its
// current settings even when the app has a saved fstab entry. Kernel defaults
// are inferred (exec, suid and dev are allowed unless no* appears), and unknown
// or unsafe tokens are skipped so the prefilled field stays valid.
inline MountSettings mountedOptionsSettings(const QString &mountOptions,
                                            const QString &superOptions,
                                            const QString &filesystem)
{
    MountSettings out;
    out.executable = true;
    out.suid = true;
    out.deviceNodes = true;
    bool sawReadOnly = false;
    bool sawUmask = false;
    bool sawDmask = false;
    bool sawFmask = false;
    QStringList parsed;
    QStringList seen;
    for (const QString &source : {mountOptions, superOptions}) {
        for (const QString &rawToken : source.split(QLatin1Char(','))) {
            const QString token = rawToken.trimmed();
            if (token.isEmpty())
                continue;
            if (token == QLatin1String("ro")) {
                sawReadOnly = true;
                continue;
            }
            if (token == QLatin1String("rw") || token == QLatin1String("exec")
                || token == QLatin1String("suid") || token == QLatin1String("dev"))
                continue;
            if (token == QLatin1String("noexec")) {
                out.executable = false;
                continue;
            }
            if (token == QLatin1String("nosuid")) {
                out.suid = false;
                continue;
            }
            if (token == QLatin1String("nodev")) {
                out.deviceNodes = false;
                continue;
            }
            if (token == QLatin1String("user") || token == QLatin1String("users")) {
                out.allowUserMount = true;
                continue;
            }
            if (token == QLatin1String("nouser") || token == QLatin1String("noowner")
                || token == QLatin1String("nogrp")) {
                out.allowUserMount = false;
                continue;
            }
            QString key;
            QString optionError;
            if (!validateMountOptionToken(token, filesystem, &key, &optionError))
                continue;
            if (seen.contains(key))
                continue;
            if (key == QLatin1String("umask")) {
                if (sawDmask || sawFmask)
                    continue;
                sawUmask = true;
            } else if (key == QLatin1String("dmask")) {
                if (sawUmask)
                    continue;
                sawDmask = true;
            } else if (key == QLatin1String("fmask")) {
                if (sawUmask)
                    continue;
                sawFmask = true;
            }
            seen.append(key);
            parsed.append(token);
        }
    }
    out.readOnly = sawReadOnly;
    out.options = parsed.join(QLatin1Char(','));
    return out;
}

inline QString stableFilesystemName(const QString &uuid)
{
    // UDisks2 documents UUID=... as the default stable fstab identifier when
    // fsname is omitted. Use it explicitly so updates and fakes need no udev
    // symlink.
    return QStringLiteral("UUID=") + uuid;
}

inline bool validUuid(const QString &uuid)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"));
    return pattern.match(uuid).hasMatch();
}

inline bool validDeviceReference(const QString &device)
{
    if (!device.startsWith(QLatin1String("/dev/")) || device.size() > 1024
        || device.contains(QChar::Null) || device.contains(QLatin1Char('\n')))
        return false;
    static const QRegularExpression partPattern(QStringLiteral("^[A-Za-z0-9._+-]+$"));
    const QStringList parts = device.split(QLatin1Char('/'));
    if (parts.size() < 3 || parts.at(0) != QString() || parts.at(1) != QLatin1String("dev"))
        return false;
    for (int i = 2; i < parts.size(); ++i) {
        if (!partPattern.match(parts.at(i)).hasMatch() || parts.at(i) == QLatin1String(".."))
            return false;
    }
    return true;
}

} // namespace vb::filemanager::mountpoint
