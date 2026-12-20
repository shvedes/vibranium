#pragma once

// org.freedesktop.Application adaptor.
// Activate/Open/ActivateAction arrive here; each handler captures
// the activation token from platform_data, mirrors it into
// XDG_ACTIVATION_TOKEN (where Qt's Wayland platform reads it when a
// window calls requestActivate), and re-emits a signal the
// application connects to its own window logic. The adaptor needs
// no UI: it is constructible and registrable before any window
// exists, which activation requires (the first Activate creates the
// window).

#include <QDBusAbstractAdaptor>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariantList>
#include <QVariantMap>

class QWindow;

namespace vb::session {

class ApplicationAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.freedesktop.Application")
    Q_PROPERTY(QString activationToken READ activationToken NOTIFY activationTokenChanged)

public:
    explicit ApplicationAdaptor(QObject *parent);
    ~ApplicationAdaptor() override = default;

    QString activationToken() const { return _activationToken; }

public Q_SLOTS:
    void Activate(const QVariantMap &platform_data);
    void Open(const QStringList &uris, const QVariantMap &platform_data);
    void ActivateAction(const QString &action_name, const QVariantList &parameter,
                        const QVariantMap &platform_data);

Q_SIGNALS:
    void activateRequested(const QVariantMap &platformData);
    void openRequested(const QStringList &uris, const QVariantMap &platformData);
    void activateActionRequested(const QString &actionName, const QVariantList &parameter,
                                 const QVariantMap &platformData);
    void activationTokenChanged();

private:
    void captureToken(const QVariantMap &platformData);

    QString _activationToken;
};

// Focus helper for Activate/Open handlers: stores the token from
// platform_data["activation-token"] into the XDG_ACTIVATION_TOKEN
// environment variable and calls requestActivate on `window` when
// one is given. This is the exact route Qt 6 supports on Wayland.
// Returns true when a token was present. Safe with a null window
// (the token is still captured for the window created next).
bool requestActivateWindow(QWindow *window, const QVariantMap &platformData);

} // namespace vb::session
