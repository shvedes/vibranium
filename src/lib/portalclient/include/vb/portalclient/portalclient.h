#pragma once

// Async org.freedesktop.portal.FileChooser client. One live request per
// FileChooserClient; open while busy fails without side effects,
// mirroring FilePicker.ask. The frontend service is
// org.freedesktop.portal.Desktop at /org/freedesktop/portal/desktop;
// the method replies with the Request object path, whose Response
// signal carries (response, results): 0 success, 1 cancelled,
// 2 other (the portal's own numbering, kept verbatim in results).
//
// Wire structs (filters a(sa(us)), choices a(ssa(ss)s)) carry real
// metatypes with registered signatures, the same pattern the portal
// implementation uses (src/tools/file-picker-portal). A process
// links one side or the other, never both.

#include <QDBusError>
#include <QDBusArgument>
#include <QDBusMetaType>
#include <QList>
#include <QMetaType>
#include <QObject>
#include <QPair>
#include <QString>
#include <QStringList>
#include <QVariantMap>

namespace vb::portalclient {

struct FilterPattern {
    quint32 type = 0; // 0 = glob pattern, 1 = MIME type
    QString pattern;
    bool operator==(const FilterPattern &other) const
    {
        return type == other.type && pattern == other.pattern;
    }
};

struct Filter {
    QString name;
    QList<FilterPattern> patterns;
    bool operator==(const Filter &other) const
    {
        return name == other.name && patterns == other.patterns;
    }
};

struct Choice {
    QString id;
    QString label;
    QList<QPair<QString, QString>> options;
    QString selected;
};

struct Options {
    QString title;
    QString acceptLabel;
    QList<Filter> filters;
    QByteArray currentFolder; // marshalled NUL-terminated (ay)
    QString currentName;
    QByteArray currentFile; // marshalled NUL-terminated (ay)
    bool multiple = false;
    bool directory = false;
    bool modal = false;
    QList<Choice> choices;
    QString parentWindowHandle;
};

struct Result {
    int response = 2;
    QStringList uris;
    QStringList paths;
    bool writable = false;
    bool hasFilter = false;
    Filter filter;
    QVariantMap choices;
    QString error;
};

enum class Method {
    OpenFile,
    OpenMultiple,
    Folder,
    SaveFile,
    SaveFiles,
};

// Registers the wire metatypes. The client constructor calls it;
// exported for hosts that marshal options themselves.
void registerPortalTypes();

// file:// URI -> local path, decoding raw bytes first
// (QUrl::fromEncoded). Non-file and document-portal URIs still
// produce a path: the document portal mounts them as files, and
// callers open the path either way.
QString pathFromUri(const QString &uri);
QString uriForPath(const QString &path);

class FileChooserClient : public QObject {
    Q_OBJECT

public:
    explicit FileChooserClient(QObject *parent = nullptr);
    ~FileChooserClient() override;

    bool available() const { return _available; }
    bool busy() const { return _liveRequestId != 0; }
    quint64 liveRequestId() const { return _liveRequestId; }

    // Re-checks the frontend name owner + FileChooser interface
    // (async). `available` updates through availableChanged.
    void refreshAvailability();

    // Starts a request and returns its id, or 0 while busy (nothing
    // changes, same as FilePicker.ask). Completion arrives as
    // requestFinished. When the portal has no owner or the call
    // errors ServiceUnknown, the result is response 2 with error
    // "portal-unavailable" so QML wrappers can fall back instead of
    // hanging a dialog.
    quint64 open(Method method, const Options &options);

    // Calls Request.Close on the live request and finishes it with
    // response 1. A late Response for the id is dropped.
    void cancel(quint64 requestId);

Q_SIGNALS:
    void availableChanged();
    void busyChanged();
    void requestFinished(quint64 requestId, const Result &result);

private:
    void finishRequest(quint64 requestId, const Result &result);
    void callError(const QDBusError &error);
    void watchRequestPath(const QString &path);

private Q_SLOTS:
    // Reached only through the per-request bus connect.
    void onRequestResponse(uint responseCode, const QVariantMap &results,
                           const QDBusMessage &message);

private:

    QString _serviceName = QStringLiteral("org.freedesktop.portal.Desktop");
    QString _objectPath = QStringLiteral("/org/freedesktop/portal/desktop");
    QString _interface = QStringLiteral("org.freedesktop.portal.FileChooser");
    bool _available = false;
    quint64 _nextId = 1;
    quint64 _liveRequestId = 0;
    QString _liveRequestPath;
};

} // namespace vb::portalclient

Q_DECLARE_METATYPE(vb::portalclient::FilterPattern)
Q_DECLARE_METATYPE(vb::portalclient::Filter)
Q_DECLARE_METATYPE(QList<vb::portalclient::FilterPattern>)
Q_DECLARE_METATYPE(QList<vb::portalclient::Filter>)
Q_DECLARE_METATYPE(vb::portalclient::Choice)
Q_DECLARE_METATYPE(QList<vb::portalclient::Choice>)
Q_DECLARE_METATYPE(vb::portalclient::Result)

inline const QDBusArgument &operator<<(QDBusArgument &argument,
                                       const vb::portalclient::FilterPattern &value)
{
    argument.beginStructure();
    argument << value.type << value.pattern;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument,
                                       vb::portalclient::FilterPattern &value)
{
    argument.beginStructure();
    argument >> value.type >> value.pattern;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator<<(QDBusArgument &argument,
                                       const vb::portalclient::Filter &value)
{
    argument.beginStructure();
    argument << value.name << value.patterns;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument, vb::portalclient::Filter &value)
{
    argument.beginStructure();
    argument >> value.name >> value.patterns;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator<<(QDBusArgument &argument, const vb::portalclient::Choice &value)
{
    argument.beginStructure();
    argument << value.id << value.label << value.options << value.selected;
    argument.endStructure();
    return argument;
}

inline const QDBusArgument &operator>>(const QDBusArgument &argument, vb::portalclient::Choice &value)
{
    QList<QPair<QString, QString>> options;
    argument.beginStructure();
    argument >> value.id >> value.label >> options >> value.selected;
    argument.endStructure();
    value.options = options;
    return argument;
}
