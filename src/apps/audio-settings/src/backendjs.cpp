#include "backendjs.h"
#include "backendtypes.h"

#include <QJSEngine>

namespace vb::audio {

namespace {

QJSValue propertiesValue(QJSEngine *engine, const QHash<QString, QString> &properties)
{
    QJSValue out = engine->newObject();
    for (auto it = properties.constBegin(); it != properties.constEnd(); ++it)
        out.setProperty(it.key(), QJSValue(it.value()));
    return out;
}

QJSValue doubleArrayValue(QJSEngine *engine, const QVector<double> &values)
{
    QJSValue out = engine->newArray(static_cast<uint>(values.size()));
    for (qsizetype i = 0; i < values.size(); ++i)
        out.setProperty(static_cast<quint32>(i), QJSValue(values.at(i)));
    return out;
}

QJSValue intArrayValue(QJSEngine *engine, const QVector<int> &values)
{
    QJSValue out = engine->newArray(static_cast<uint>(values.size()));
    for (qsizetype i = 0; i < values.size(); ++i)
        out.setProperty(static_cast<quint32>(i), QJSValue(values.at(i)));
    return out;
}

QJSValue stringListValue(QJSEngine *engine, const QStringList &values)
{
    QJSValue out = engine->newArray(static_cast<uint>(values.size()));
    for (qsizetype i = 0; i < values.size(); ++i)
        out.setProperty(static_cast<quint32>(i), QJSValue(values.at(i)));
    return out;
}

QJSValue nodeValue(QJSEngine *engine, const GraphNode &node)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("ref"), QJSValue(node.ref));
    out.setProperty(QStringLiteral("id"), QJSValue(double(node.id)));
    out.setProperty(QStringLiteral("properties"), propertiesValue(engine, node.properties));
    out.setProperty(QStringLiteral("name"), QJSValue(node.name));
    out.setProperty(QStringLiteral("description"), QJSValue(node.description));
    out.setProperty(QStringLiteral("mediaClass"), QJSValue(node.mediaClass));
    out.setProperty(QStringLiteral("state"), QJSValue(node.state));
    out.setProperty(QStringLiteral("volumeKnown"), QJSValue(node.volumeKnown));
    out.setProperty(QStringLiteral("volume"), QJSValue(node.volume));
    out.setProperty(QStringLiteral("muted"), QJSValue(node.muted));
    out.setProperty(QStringLiteral("channelVolumes"), doubleArrayValue(engine, node.channelVolumes));
    out.setProperty(QStringLiteral("channelMap"), intArrayValue(engine, node.channelMap));
    out.setProperty(QStringLiteral("channelNames"), stringListValue(engine, node.channelNames));
    if (node.hasTargetRef)
        out.setProperty(QStringLiteral("targetRef"), QJSValue(node.targetRef));
    return out;
}

QJSValue deviceValue(QJSEngine *engine, const GraphDevice &device)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("ref"), QJSValue(device.ref));
    out.setProperty(QStringLiteral("id"), QJSValue(double(device.id)));
    out.setProperty(QStringLiteral("properties"), propertiesValue(engine, device.properties));
    out.setProperty(QStringLiteral("name"), QJSValue(device.name));
    out.setProperty(QStringLiteral("description"), QJSValue(device.description));
    out.setProperty(QStringLiteral("currentProfile"), QJSValue(device.currentProfile));
    out.setProperty(QStringLiteral("currentProfileName"), QJSValue(device.currentProfileName));
    QJSValue profiles = engine->newArray(static_cast<uint>(device.profiles.size()));
    for (qsizetype i = 0; i < device.profiles.size(); ++i) {
        const GraphProfile &p = device.profiles.at(i);
        QJSValue one = engine->newObject();
        one.setProperty(QStringLiteral("index"), QJSValue(p.index));
        one.setProperty(QStringLiteral("name"), QJSValue(p.name));
        one.setProperty(QStringLiteral("description"), QJSValue(p.description));
        one.setProperty(QStringLiteral("priority"), QJSValue(p.priority));
        one.setProperty(QStringLiteral("available"), QJSValue(p.available));
        one.setProperty(QStringLiteral("sinks"), QJSValue(p.sinks));
        one.setProperty(QStringLiteral("sources"), QJSValue(p.sources));
        profiles.setProperty(static_cast<quint32>(i), one);
    }
    out.setProperty(QStringLiteral("profiles"), profiles);
    QJSValue routes = engine->newArray(static_cast<uint>(device.routes.size()));
    for (qsizetype i = 0; i < device.routes.size(); ++i) {
        const GraphRoute &r = device.routes.at(i);
        QJSValue one = engine->newObject();
        one.setProperty(QStringLiteral("index"), QJSValue(r.index));
        one.setProperty(QStringLiteral("direction"), QJSValue(r.direction));
        one.setProperty(QStringLiteral("device"), QJSValue(r.device));
        one.setProperty(QStringLiteral("name"), QJSValue(r.name));
        one.setProperty(QStringLiteral("description"), QJSValue(r.description));
        one.setProperty(QStringLiteral("priority"), QJSValue(r.priority));
        one.setProperty(QStringLiteral("available"), QJSValue(r.available));
        one.setProperty(QStringLiteral("profile"), QJSValue(r.profile));
        routes.setProperty(static_cast<quint32>(i), one);
    }
    out.setProperty(QStringLiteral("routes"), routes);
    out.setProperty(QStringLiteral("currentRoutes"), intArrayValue(engine, device.currentRoutes));
    return out;
}

QJSValue portValue(QJSEngine *engine, const GraphPort &port)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("ref"), QJSValue(port.ref));
    out.setProperty(QStringLiteral("id"), QJSValue(double(port.id)));
    out.setProperty(QStringLiteral("nodeId"), QJSValue(double(port.nodeId)));
    out.setProperty(QStringLiteral("nodeRef"), QJSValue(port.nodeRef));
    out.setProperty(QStringLiteral("direction"), QJSValue(port.direction));
    out.setProperty(QStringLiteral("name"), QJSValue(port.name));
    out.setProperty(QStringLiteral("channel"), QJSValue(port.channel));
    out.setProperty(QStringLiteral("properties"), propertiesValue(engine, port.properties));
    return out;
}

QJSValue linkValue(QJSEngine *engine, const GraphLink &link)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("ref"), QJSValue(link.ref));
    out.setProperty(QStringLiteral("id"), QJSValue(double(link.id)));
    out.setProperty(QStringLiteral("outputNodeId"), QJSValue(double(link.outputNodeId)));
    out.setProperty(QStringLiteral("outputNodeRef"), QJSValue(link.outputNodeRef));
    out.setProperty(QStringLiteral("outputPortId"), QJSValue(double(link.outputPortId)));
    out.setProperty(QStringLiteral("inputNodeId"), QJSValue(double(link.inputNodeId)));
    out.setProperty(QStringLiteral("inputNodeRef"), QJSValue(link.inputNodeRef));
    out.setProperty(QStringLiteral("inputPortId"), QJSValue(double(link.inputPortId)));
    out.setProperty(QStringLiteral("outputPortRef"), QJSValue(link.outputPortRef));
    out.setProperty(QStringLiteral("inputPortRef"), QJSValue(link.inputPortRef));
    out.setProperty(QStringLiteral("state"), QJSValue(link.state));
    if (link.hasOwner)
        out.setProperty(QStringLiteral("owner"), QJSValue(link.owner));
    return out;
}

} // namespace

QJSValue graphEventToJsValue(QJSEngine *engine, const GraphEvent &event)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("event"), QJSValue(graphEventName(event.kind)));
    switch (event.kind) {
    case GraphEventKind::Snapshot: {
        out.setProperty(QStringLiteral("ready"), QJSValue(event.ready));
        out.setProperty(QStringLiteral("epoch"), QJSValue(double(event.epoch)));
        QJSValue nodes = engine->newArray(static_cast<uint>(event.nodes.size()));
        for (qsizetype i = 0; i < event.nodes.size(); ++i)
            nodes.setProperty(static_cast<quint32>(i), nodeValue(engine, event.nodes.at(i)));
        out.setProperty(QStringLiteral("nodes"), nodes);
        QJSValue devices = engine->newArray(static_cast<uint>(event.devices.size()));
        for (qsizetype i = 0; i < event.devices.size(); ++i)
            devices.setProperty(static_cast<quint32>(i), deviceValue(engine, event.devices.at(i)));
        out.setProperty(QStringLiteral("devices"), devices);
        QJSValue ports = engine->newArray(static_cast<uint>(event.ports.size()));
        for (qsizetype i = 0; i < event.ports.size(); ++i)
            ports.setProperty(static_cast<quint32>(i), portValue(engine, event.ports.at(i)));
        out.setProperty(QStringLiteral("ports"), ports);
        QJSValue links = engine->newArray(static_cast<uint>(event.links.size()));
        for (qsizetype i = 0; i < event.links.size(); ++i)
            links.setProperty(static_cast<quint32>(i), linkValue(engine, event.links.at(i)));
        out.setProperty(QStringLiteral("links"), links);
        out.setProperty(QStringLiteral("defaultSinkName"), QJSValue(event.defaultSinkName));
        out.setProperty(QStringLiteral("defaultSourceName"), QJSValue(event.defaultSourceName));
        out.setProperty(QStringLiteral("configuredSinkName"), QJSValue(event.configuredSinkName));
        out.setProperty(QStringLiteral("configuredSourceName"), QJSValue(event.configuredSourceName));
        break;
    }
    case GraphEventKind::State:
        out.setProperty(QStringLiteral("state"), QJSValue(event.state));
        out.setProperty(QStringLiteral("message"), QJSValue(event.message));
        break;
    case GraphEventKind::NodeAdded:
    case GraphEventKind::NodeChanged:
        out.setProperty(QStringLiteral("node"), nodeValue(engine, event.node));
        break;
    case GraphEventKind::NodeRemoved:
    case GraphEventKind::DeviceRemoved:
    case GraphEventKind::PortRemoved:
    case GraphEventKind::ClientAdded:
        out.setProperty(QStringLiteral("id"), QJSValue(double(event.id)));
        break;
    case GraphEventKind::NodeParams:
        out.setProperty(QStringLiteral("ref"), QJSValue(event.ref));
        out.setProperty(QStringLiteral("id"), QJSValue(double(event.id)));
        out.setProperty(QStringLiteral("volumeKnown"), QJSValue(event.volumeKnown));
        out.setProperty(QStringLiteral("volume"), QJSValue(event.volume));
        out.setProperty(QStringLiteral("muted"), QJSValue(event.muted));
        out.setProperty(QStringLiteral("channelVolumes"), doubleArrayValue(engine, event.channelVolumes));
        out.setProperty(QStringLiteral("channelMap"), intArrayValue(engine, event.channelMap));
        break;
    case GraphEventKind::DeviceAdded:
    case GraphEventKind::DeviceChanged:
        out.setProperty(QStringLiteral("device"), deviceValue(engine, event.device));
        break;
    case GraphEventKind::PortAdded:
    case GraphEventKind::PortChanged:
        out.setProperty(QStringLiteral("port"), portValue(engine, event.port));
        break;
    case GraphEventKind::LinkAdded:
    case GraphEventKind::LinkChanged:
        out.setProperty(QStringLiteral("link"), linkValue(engine, event.link));
        break;
    case GraphEventKind::LinkRemoved:
        out.setProperty(QStringLiteral("id"), QJSValue(double(event.id)));
        out.setProperty(QStringLiteral("owner"), QJSValue(event.owner));
        out.setProperty(QStringLiteral("ref"), QJSValue(event.ref));
        break;
    case GraphEventKind::MetadataChanged:
        out.setProperty(QStringLiteral("metadataName"), QJSValue(event.metadataName));
        out.setProperty(QStringLiteral("subject"), QJSValue(double(event.subject)));
        out.setProperty(QStringLiteral("key"), QJSValue(event.key));
        out.setProperty(QStringLiteral("value"), QJSValue(event.value));
        break;
    case GraphEventKind::Unknown:
        break;
    }
    return out;
}

} // namespace vb::audio
