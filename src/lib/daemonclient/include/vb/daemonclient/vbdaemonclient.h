#pragma once

// QML face of DaemonClient, registered as VbDaemonClient in the
// Vibranium.Host plugin (see src/lib/host/ARCHITECTURE.md for the
// full API contract codes against). Bodies are JSON strings;
// QML parses what it needs and ignores unknown keys.
//
// VbDaemonClient {
// autoConnect: true // start on completion (default)
// onCommitted: (revision, domains) => {... }
// }
//
// Capitalized properties (Revision, Epoch, Settings,...) mirror
// the lowercase ones and the D-Bus property names, so QML written
// against the wire names keeps working.

#include <QObject>
#include <QQmlParserStatus>
#include <QString>
#include <QStringList>

#include "vb/daemonclient/daemonclient.h"

namespace vb::daemonclient {

class VbDaemonClient : public QObject, public QQmlParserStatus {
    Q_OBJECT
    Q_INTERFACES(QQmlParserStatus)
    Q_PROPERTY(quint64 revision READ revision NOTIFY revisionChanged)
    Q_PROPERTY(quint64 Revision READ revision NOTIFY revisionChanged)
    Q_PROPERTY(QString epoch READ epoch NOTIFY epochChanged)
    Q_PROPERTY(QString Epoch READ epoch NOTIFY epochChanged)
    Q_PROPERTY(QString settings READ settings NOTIFY settingsChanged)
    Q_PROPERTY(QString Settings READ settings NOTIFY settingsChanged)
    Q_PROPERTY(QString hypr READ hypr NOTIFY hyprChanged)
    Q_PROPERTY(QString Hypr READ hypr NOTIFY hyprChanged)
    Q_PROPERTY(QString misc READ misc NOTIFY miscChanged)
    Q_PROPERTY(QString Misc READ misc NOTIFY miscChanged)
    Q_PROPERTY(QString theme READ theme NOTIFY themeChanged)
    Q_PROPERTY(QString Theme READ theme NOTIFY themeChanged)
    Q_PROPERTY(QString wallpaper READ wallpaper NOTIFY wallpaperChanged)
    Q_PROPERTY(QString Wallpaper READ wallpaper NOTIFY wallpaperChanged)
    Q_PROPERTY(QString faults READ faults NOTIFY faultsChanged)
    Q_PROPERTY(QString Faults READ faults NOTIFY faultsChanged)
    Q_PROPERTY(bool available READ available NOTIFY availableChanged)
    Q_PROPERTY(bool ready READ ready NOTIFY readyChanged)
    Q_PROPERTY(QString source READ source NOTIFY sourceChanged)
    Q_PROPERTY(bool autoConnect READ autoConnect WRITE setAutoConnect NOTIFY autoConnectChanged)
    Q_PROPERTY(bool started READ started NOTIFY startedChanged)

public:
    explicit VbDaemonClient(QObject *parent = nullptr);
    ~VbDaemonClient() override = default;

    void classBegin() override;
    void componentComplete() override;

    quint64 revision() const { return _client.revision(); }
    QString epoch() const { return _client.epoch(); }
    QString settings() const { return _client.settings(); }
    QString hypr() const { return _client.hypr(); }
    QString misc() const { return _client.misc(); }
    QString theme() const { return _client.theme(); }
    QString wallpaper() const { return _client.wallpaper(); }
    QString faults() const { return _client.faults(); }
    bool available() const { return _client.available(); }
    bool ready() const { return _client.ready(); }
    QString source() const { return _client.source(); }
    bool autoConnect() const { return _autoConnect; }
    void setAutoConnect(bool autoConnect);
    bool started() const { return _client.isStarted(); }

    // The wrapped C++ client, for hosts that wire C++ directly.
    DaemonClient *client() { return &_client; }
    const DaemonClient *client() const { return &_client; }

    Q_INVOKABLE void start();
    Q_INVOKABLE void stop();
    Q_INVOKABLE void refresh();
    // Async; completion arrives as transactFinished. Error codes:
    // 0 none, 1 invalid, 2 conflict, 3 fault, 4 unavailable,
    // 5 unknown (DaemonClient::ErrorCode).
    Q_INVOKABLE void transact(quint64 expectedRevision, const QString &domain,
                              const QString &opsJson);
    // Publication directory override for the files fallback.
    Q_INVOKABLE void setPublicationDir(const QString &dir);

Q_SIGNALS:
    void revisionChanged();
    void epochChanged();
    void settingsChanged();
    void hyprChanged();
    void miscChanged();
    void themeChanged();
    void wallpaperChanged();
    void faultsChanged();
    void availableChanged();
    void readyChanged();
    void sourceChanged();
    void autoConnectChanged();
    void startedChanged();
    void committed(quint64 revision, const QVariantList &domains);
    void transactFinished(bool ok, quint64 revision, const QString &resultJson, int errorCode,
                          const QString &errorMessage);

private:
    DaemonClient _client;
    bool _autoConnect = true;
    bool _completed = false;
};

} // namespace vb::daemonclient
