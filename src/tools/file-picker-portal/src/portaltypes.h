#pragma once

#include <QDBusArgument>
#include <QDBusMetaType>
#include <QList>
#include <QMetaType>
#include <QPair>
#include <QString>

// Wire structs for the FileChooser result vardict. QtDBus needs a registered
// metatype (with its own << / >> and a signature) to marshal anything beyond
// the built-in containers, so the filter and choice tuples get real types
// instead of hoping a QVariantList infers the right D-Bus signature.

struct PortalFilterPattern {
    quint32 type = 0; // 0 = glob pattern, 1 = MIME type
    QString pattern;
    bool operator==(const PortalFilterPattern &other) const
    {
        return type == other.type && pattern == other.pattern;
    }
};

struct PortalFilter {
    QString name;
    QList<PortalFilterPattern> patterns;
    bool operator==(const PortalFilter &other) const
    {
        return name == other.name && patterns == other.patterns;
    }
};

struct PortalStringPair {
    QString first;
    QString second;
    bool operator==(const PortalStringPair &other) const
    {
        return first == other.first && second == other.second;
    }
};

Q_DECLARE_METATYPE(PortalFilterPattern)
Q_DECLARE_METATYPE(PortalFilter)
Q_DECLARE_METATYPE(QList<PortalFilterPattern>)
Q_DECLARE_METATYPE(QList<PortalFilter>)
Q_DECLARE_METATYPE(PortalStringPair)
Q_DECLARE_METATYPE(QList<PortalStringPair>)

inline const QDBusArgument &operator<<(QDBusArgument &argument, const PortalFilterPattern &value)
{
    argument.beginStructure();
    argument << value.type << value.pattern;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument, PortalFilterPattern &value)
{
    argument.beginStructure();
    argument >> value.type >> value.pattern;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator<<(QDBusArgument &argument, const PortalFilter &value)
{
    argument.beginStructure();
    argument << value.name << value.patterns;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument, PortalFilter &value)
{
    argument.beginStructure();
    argument >> value.name >> value.patterns;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator<<(QDBusArgument &argument, const PortalStringPair &value)
{
    argument.beginStructure();
    argument << value.first << value.second;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument, PortalStringPair &value)
{
    argument.beginStructure();
    argument >> value.first >> value.second;
    argument.endStructure();
    return argument;
}

// Signature strings are what QtDBus keys the meta-type registry on; registering
// keeps marshalling of a{sv} values holding these types exact.
inline void registerPortalTypes()
{
    static bool registered = false;
    if (registered)
        return;
    registered = true;
    qDBusRegisterMetaType<PortalFilterPattern>();
    qDBusRegisterMetaType<PortalFilter>();
    qDBusRegisterMetaType<QList<PortalFilterPattern>>();
    qDBusRegisterMetaType<QList<PortalFilter>>();
    qDBusRegisterMetaType<PortalStringPair>();
    qDBusRegisterMetaType<QList<PortalStringPair>>();
    QDBusMetaType::registerCustomType(QMetaType::fromType<PortalFilterPattern>(), "(us)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<PortalFilter>(), "(sa(us))");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<PortalFilterPattern>>(), "a(us)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<PortalFilter>>(), "a(sa(us))");
    QDBusMetaType::registerCustomType(QMetaType::fromType<PortalStringPair>(), "(ss)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<PortalStringPair>>(), "a(ss)");
}
