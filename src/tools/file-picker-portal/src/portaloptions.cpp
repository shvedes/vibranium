#include "portaloptions.h"

#include <QDBusArgument>
#include <QDebug>
#include <QVariant>

// The choices tuple (ssa(ss)s) with a demarshalling operator, so the whole
// option can be read with one typed extraction.
struct PortalChoiceTuple {
    QString id;
    QString label;
    QList<PortalStringPair> options;
    QString selected;
};

Q_DECLARE_METATYPE(PortalChoiceTuple)
Q_DECLARE_METATYPE(QList<PortalChoiceTuple>)

const QDBusArgument &operator>>(const QDBusArgument &argument, PortalChoiceTuple &value)
{
    argument.beginStructure();
    argument >> value.id >> value.label >> value.options >> value.selected;
    argument.endStructure();
    return argument;
}


namespace {

bool debugEnabled()
{
    static const bool enabled = !qEnvironmentVariableIsEmpty("VB_FILE_PICKER_PORTAL_DEBUG");
    return enabled;
}

QString asString(const QVariant &value)
{
    if (value.userType() == QMetaType::QString)
        return value.toString();
    if (value.canConvert<QString>())
        return value.toString();
    return {};
}

QByteArray asBytes(const QVariant &value)
{
    if (value.userType() == QMetaType::QByteArray)
        return value.toByteArray();
    if (value.canConvert<QString>())
        return value.toString().toUtf8();
    return {};
}

bool stripTrailingNul(QByteArray *bytes)
{
    // Byte-string options are NUL-terminated by contract. Only the
    // terminator itself is stripped; an interior NUL means the caller
    // sent something that is not one path, and the caller of this helper
    // marks the whole request malformed instead of guessing a prefix.
    while (!bytes->isEmpty() && (*bytes).constData()[bytes->size() - 1] == '\0')
        bytes->chop(1);
    return bytes->contains('\0');
}

// Typed extraction of one option. QtDBus demarshals composite values in a
//{sv} into QDBusArgument holders; reading them typed (never through a
// generic QVariant extraction, which is unsafe on those holders) is the
// only supported route. A Qt sender that registered the same metatypes
// arrives as the typed containers directly, handled first.
template <typename T>
bool takeTyped(const QVariant &value, T *out)
{
    if (value.userType() == qMetaTypeId<T>()) {
        *out = value.value<T>();
        return true;
    }
    if (value.userType() == qMetaTypeId<QDBusArgument>()) {
        const QDBusArgument argument = value.value<QDBusArgument>();
        argument >> *out;
        return true;
    }
    return false;
}

} // namespace

PortalOptions parsePortalOptions(const QVariantMap &options, const QString &method)
{
    PortalOptions parsed;
    parsed.acceptLabel = asString(options.value(QStringLiteral("accept_label")));
    if (options.contains(QStringLiteral("modal")))
        parsed.modal = options.value(QStringLiteral("modal")).toBool();
    if (method == QLatin1String("OpenFile")) {
        parsed.multiple = options.value(QStringLiteral("multiple")).toBool();
        parsed.directory = options.value(QStringLiteral("directory")).toBool();
    }

    QList<PortalFilter> filters;
    if (takeTyped(options.value(QStringLiteral("filters")), &filters)) {
        for (PortalFilter &filter : filters) {
            if (filter.patterns.size() > 64)
                filter.patterns.resize(64);
        }
        if (filters.size() > 64)
            filters.resize(64);
        parsed.filters = filters;
    }

    PortalFilter current;
    if (takeTyped(options.value(QStringLiteral("current_filter")), &current)) {
        parsed.hasCurrentFilter = true;
        parsed.currentFilter = current;
        // The frontend-side convention (and the GTK backend's heuristic):
        // match by name against the offered list.
        for (int i = 0; i < parsed.filters.size(); ++i) {
            if (parsed.filters.at(i).name == current.name) {
                parsed.currentFilterIndex = i;
                break;
            }
        }
    }

    QList<PortalChoiceTuple> choices;
    if (takeTyped(options.value(QStringLiteral("choices")), &choices)) {
        for (const PortalChoiceTuple &tuple : choices) {
            if (parsed.choices.size() >= 32)
                break;
            if (tuple.id.isEmpty())
                continue;
            parsed.choices.append({tuple.id, tuple.label, tuple.options, tuple.selected});
        }
    }

    parsed.currentFolder = asBytes(options.value(QStringLiteral("current_folder")));
    if (stripTrailingNul(&parsed.currentFolder))
        parsed.malformed = true;
    parsed.currentName = asString(options.value(QStringLiteral("current_name")));
    parsed.currentFile = asBytes(options.value(QStringLiteral("current_file")));
    if (stripTrailingNul(&parsed.currentFile))
        parsed.malformed = true;

    QList<QByteArray> files;
    if (takeTyped(options.value(QStringLiteral("files")), &files)) {
        for (QByteArray name : files) {
            if (parsed.files.size() >= 4096)
                break;
            if (stripTrailingNul(&name))
                parsed.malformed = true;
            if (!name.isEmpty())
                parsed.files.append(name);
        }
    }

    if (debugEnabled()) {
        qWarning("file-picker portal options for %s: accept=%s multiple=%s directory=%s "
                 "filters=%d choices=%d folder=%s name=%s files=%d",
                 qPrintable(method), qPrintable(parsed.acceptLabel),
                 parsed.multiple ? "yes" : "no", parsed.directory ? "yes" : "no",
                 int(parsed.filters.size()), int(parsed.choices.size()),
                 parsed.currentFolder.constData(), qPrintable(parsed.currentName),
                 int(parsed.files.size()));
    }
    return parsed;
}

QString fileUriForPath(const QByteArray &rawPath)
{
    static const char hex[] = "0123456789ABCDEF";
    QString uri = QStringLiteral("file://");
    for (const unsigned char ch : rawPath) {
        const bool unreserved = (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')
            || (ch >= '0' && ch <= '9') || ch == '-' || ch == '.' || ch == '_'
            || ch == '~' || ch == '/';
        if (unreserved) {
            uri.append(QChar(ch));
        } else {
            uri.append('%');
            uri.append(hex[(ch >> 4) & 0xf]);
            uri.append(hex[ch & 0xf]);
        }
    }
    if (uri == QLatin1String("file://"))
        uri += QLatin1Char('/');
    return uri;
}
