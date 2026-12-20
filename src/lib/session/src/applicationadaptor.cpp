#include "vb/session/applicationadaptor.h"

#include <QWindow>

namespace vb::session {

ApplicationAdaptor::ApplicationAdaptor(QObject *parent)
    : QDBusAbstractAdaptor(parent)
{
}

void ApplicationAdaptor::captureToken(const QVariantMap &platformData)
{
    const QString token = platformData.value(QStringLiteral("activation-token")).toString();
    if (token.isEmpty() || token == _activationToken)
        return;
    _activationToken = token;
    // Qt's Wayland platform reads this variable when a window calls
    // requestActivate; setting it here is the whole passthrough.
    qputenv("XDG_ACTIVATION_TOKEN", token.toUtf8());
    Q_EMIT activationTokenChanged();
}

void ApplicationAdaptor::Activate(const QVariantMap &platform_data)
{
    captureToken(platform_data);
    Q_EMIT activateRequested(platform_data);
}

void ApplicationAdaptor::Open(const QStringList &uris, const QVariantMap &platform_data)
{
    captureToken(platform_data);
    Q_EMIT openRequested(uris, platform_data);
}

void ApplicationAdaptor::ActivateAction(const QString &action_name,
                                        const QVariantList &parameter,
                                        const QVariantMap &platform_data)
{
    captureToken(platform_data);
    Q_EMIT activateActionRequested(action_name, parameter, platform_data);
}

bool requestActivateWindow(QWindow *window, const QVariantMap &platformData)
{
    const QString token = platformData.value(QStringLiteral("activation-token")).toString();
    if (token.isEmpty())
        return false;
    qputenv("XDG_ACTIVATION_TOKEN", token.toUtf8());
    if (window != nullptr)
        window->requestActivate();
    return true;
}

} // namespace vb::session
