#include "layershellintegration.h"

#include <QtWaylandClient/private/qwaylandshellintegrationplugin_p.h>

QT_BEGIN_NAMESPACE

namespace QtWaylandClient {

class VbLayerShellIntegrationPlugin : public QWaylandShellIntegrationPlugin {
    Q_OBJECT
    Q_PLUGIN_METADATA(IID QWaylandShellIntegrationFactoryInterface_iid FILE "vb-layer-shell.json")

public:
    QWaylandShellIntegration *create(const QString &key, const QStringList &paramList) override
    {
        Q_UNUSED(key);
        Q_UNUSED(paramList);
        return new VbLayerShellIntegration;
    }
};

} // namespace QtWaylandClient

QT_END_NAMESPACE

#include "main.moc"
