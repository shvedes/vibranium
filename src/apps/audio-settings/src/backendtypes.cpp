#include "backendtypes.h"

#include <QJsonArray>

namespace vb::audio {

QString graphEventName(GraphEventKind kind)
{
    switch (kind) {
    case GraphEventKind::Snapshot:
        return QStringLiteral("graphSnapshot");
    case GraphEventKind::State:
        return QStringLiteral("graphState");
    case GraphEventKind::NodeAdded:
        return QStringLiteral("nodeAdded");
    case GraphEventKind::NodeChanged:
        return QStringLiteral("nodeChanged");
    case GraphEventKind::NodeRemoved:
        return QStringLiteral("nodeRemoved");
    case GraphEventKind::NodeParams:
        return QStringLiteral("nodeParams");
    case GraphEventKind::DeviceAdded:
        return QStringLiteral("deviceAdded");
    case GraphEventKind::DeviceChanged:
        return QStringLiteral("deviceChanged");
    case GraphEventKind::DeviceRemoved:
        return QStringLiteral("deviceRemoved");
    case GraphEventKind::PortAdded:
        return QStringLiteral("portAdded");
    case GraphEventKind::PortChanged:
        return QStringLiteral("portChanged");
    case GraphEventKind::PortRemoved:
        return QStringLiteral("portRemoved");
    case GraphEventKind::LinkAdded:
        return QStringLiteral("linkAdded");
    case GraphEventKind::LinkChanged:
        return QStringLiteral("linkChanged");
    case GraphEventKind::LinkRemoved:
        return QStringLiteral("linkRemoved");
    case GraphEventKind::ClientAdded:
        return QStringLiteral("clientAdded");
    case GraphEventKind::MetadataChanged:
        return QStringLiteral("metadataChanged");
    case GraphEventKind::Unknown:
        return {};
    }
    return {};
}

bool graphEventHasId(const GraphEvent &event, quint32 &id)
{
    if (!event.hasId)
        return false;
    id = event.id;
    return true;
}

namespace {

QJsonObject propertiesJson(const QHash<QString, QString> &properties)
{
    QJsonObject out;
    for (auto it = properties.constBegin(); it != properties.constEnd(); ++it)
        out.insert(it.key(), it.value());
    return out;
}

QJsonObject nodeJson(const GraphNode &node)
{
    QJsonObject out;
    out.insert(QStringLiteral("ref"), node.ref);
    out.insert(QStringLiteral("id"), double(node.id));
    out.insert(QStringLiteral("properties"), propertiesJson(node.properties));
    out.insert(QStringLiteral("name"), node.name);
    out.insert(QStringLiteral("description"), node.description);
    out.insert(QStringLiteral("mediaClass"), node.mediaClass);
    out.insert(QStringLiteral("state"), node.state);
    out.insert(QStringLiteral("volumeKnown"), node.volumeKnown);
    out.insert(QStringLiteral("volume"), node.volume);
    out.insert(QStringLiteral("muted"), node.muted);
    QJsonArray channels;
    for (double v : node.channelVolumes)
        channels.append(v);
    out.insert(QStringLiteral("channelVolumes"), channels);
    QJsonArray map;
    for (int ch : node.channelMap)
        map.append(ch);
    out.insert(QStringLiteral("channelMap"), map);
    QJsonArray names;
    for (const QString &name : node.channelNames)
        names.append(name);
    out.insert(QStringLiteral("channelNames"), names);
    if (node.hasTargetRef)
        out.insert(QStringLiteral("targetRef"), node.targetRef);
    return out;
}

QJsonObject deviceJson(const GraphDevice &device)
{
    QJsonObject out;
    out.insert(QStringLiteral("ref"), device.ref);
    out.insert(QStringLiteral("id"), double(device.id));
    out.insert(QStringLiteral("properties"), propertiesJson(device.properties));
    out.insert(QStringLiteral("name"), device.name);
    out.insert(QStringLiteral("description"), device.description);
    out.insert(QStringLiteral("currentProfile"), device.currentProfile);
    out.insert(QStringLiteral("currentProfileName"), device.currentProfileName);
    QJsonArray profiles;
    for (const GraphProfile &p : device.profiles) {
        QJsonObject one;
        one.insert(QStringLiteral("index"), p.index);
        one.insert(QStringLiteral("name"), p.name);
        one.insert(QStringLiteral("description"), p.description);
        one.insert(QStringLiteral("priority"), p.priority);
        one.insert(QStringLiteral("available"), p.available);
        one.insert(QStringLiteral("sinks"), p.sinks);
        one.insert(QStringLiteral("sources"), p.sources);
        profiles.append(one);
    }
    out.insert(QStringLiteral("profiles"), profiles);
    QJsonArray routes;
    for (const GraphRoute &r : device.routes) {
        QJsonObject one;
        one.insert(QStringLiteral("index"), r.index);
        one.insert(QStringLiteral("direction"), r.direction);
        one.insert(QStringLiteral("device"), r.device);
        one.insert(QStringLiteral("name"), r.name);
        one.insert(QStringLiteral("description"), r.description);
        one.insert(QStringLiteral("priority"), r.priority);
        one.insert(QStringLiteral("available"), r.available);
        one.insert(QStringLiteral("profile"), r.profile);
        routes.append(one);
    }
    out.insert(QStringLiteral("routes"), routes);
    QJsonArray current;
    for (int index : device.currentRoutes)
        current.append(index);
    out.insert(QStringLiteral("currentRoutes"), current);
    return out;
}

QJsonObject portJson(const GraphPort &port)
{
    QJsonObject out;
    out.insert(QStringLiteral("ref"), port.ref);
    out.insert(QStringLiteral("id"), double(port.id));
    out.insert(QStringLiteral("nodeId"), double(port.nodeId));
    out.insert(QStringLiteral("nodeRef"), port.nodeRef);
    out.insert(QStringLiteral("direction"), port.direction);
    out.insert(QStringLiteral("name"), port.name);
    out.insert(QStringLiteral("channel"), port.channel);
    out.insert(QStringLiteral("properties"), propertiesJson(port.properties));
    return out;
}

QJsonObject linkJson(const GraphLink &link)
{
    QJsonObject out;
    out.insert(QStringLiteral("ref"), link.ref);
    out.insert(QStringLiteral("id"), double(link.id));
    out.insert(QStringLiteral("outputNodeId"), double(link.outputNodeId));
    out.insert(QStringLiteral("outputNodeRef"), link.outputNodeRef);
    out.insert(QStringLiteral("outputPortId"), double(link.outputPortId));
    out.insert(QStringLiteral("inputNodeId"), double(link.inputNodeId));
    out.insert(QStringLiteral("inputNodeRef"), link.inputNodeRef);
    out.insert(QStringLiteral("inputPortId"), double(link.inputPortId));
    out.insert(QStringLiteral("outputPortRef"), link.outputPortRef);
    out.insert(QStringLiteral("inputPortRef"), link.inputPortRef);
    out.insert(QStringLiteral("state"), link.state);
    if (link.hasOwner)
        out.insert(QStringLiteral("owner"), link.owner);
    return out;
}

} // namespace

QJsonObject graphEventToJsonObject(const GraphEvent &event)
{
    QJsonObject out;
    out.insert(QStringLiteral("event"), graphEventName(event.kind));
    switch (event.kind) {
    case GraphEventKind::Snapshot: {
        out.insert(QStringLiteral("ready"), event.ready);
        out.insert(QStringLiteral("epoch"), double(event.epoch));
        QJsonArray nodes;
        for (const GraphNode &node : event.nodes)
            nodes.append(nodeJson(node));
        out.insert(QStringLiteral("nodes"), nodes);
        QJsonArray devices;
        for (const GraphDevice &device : event.devices)
            devices.append(deviceJson(device));
        out.insert(QStringLiteral("devices"), devices);
        QJsonArray ports;
        for (const GraphPort &port : event.ports)
            ports.append(portJson(port));
        out.insert(QStringLiteral("ports"), ports);
        QJsonArray links;
        for (const GraphLink &link : event.links)
            links.append(linkJson(link));
        out.insert(QStringLiteral("links"), links);
        out.insert(QStringLiteral("defaultSinkName"), event.defaultSinkName);
        out.insert(QStringLiteral("defaultSourceName"), event.defaultSourceName);
        out.insert(QStringLiteral("configuredSinkName"), event.configuredSinkName);
        out.insert(QStringLiteral("configuredSourceName"), event.configuredSourceName);
        break;
    }
    case GraphEventKind::State:
        out.insert(QStringLiteral("state"), event.state);
        out.insert(QStringLiteral("message"), event.message);
        break;
    case GraphEventKind::NodeAdded:
    case GraphEventKind::NodeChanged:
        out.insert(QStringLiteral("node"), nodeJson(event.node));
        break;
    case GraphEventKind::NodeRemoved:
    case GraphEventKind::DeviceRemoved:
    case GraphEventKind::PortRemoved:
    case GraphEventKind::ClientAdded:
        out.insert(QStringLiteral("id"), double(event.id));
        break;
    case GraphEventKind::NodeParams: {
        out.insert(QStringLiteral("ref"), event.ref);
        out.insert(QStringLiteral("id"), double(event.id));
        out.insert(QStringLiteral("volumeKnown"), event.volumeKnown);
        out.insert(QStringLiteral("volume"), event.volume);
        out.insert(QStringLiteral("muted"), event.muted);
        QJsonArray volumes;
        for (double v : event.channelVolumes)
            volumes.append(v);
        out.insert(QStringLiteral("channelVolumes"), volumes);
        QJsonArray map;
        for (int ch : event.channelMap)
            map.append(ch);
        out.insert(QStringLiteral("channelMap"), map);
        break;
    }
    case GraphEventKind::DeviceAdded:
    case GraphEventKind::DeviceChanged:
        out.insert(QStringLiteral("device"), deviceJson(event.device));
        break;
    case GraphEventKind::PortAdded:
    case GraphEventKind::PortChanged:
        out.insert(QStringLiteral("port"), portJson(event.port));
        break;
    case GraphEventKind::LinkAdded:
    case GraphEventKind::LinkChanged:
        out.insert(QStringLiteral("link"), linkJson(event.link));
        break;
    case GraphEventKind::LinkRemoved:
        out.insert(QStringLiteral("id"), double(event.id));
        out.insert(QStringLiteral("owner"), event.owner);
        out.insert(QStringLiteral("ref"), event.ref);
        break;
    case GraphEventKind::MetadataChanged:
        out.insert(QStringLiteral("metadataName"), event.metadataName);
        out.insert(QStringLiteral("subject"), double(event.subject));
        out.insert(QStringLiteral("key"), event.key);
        out.insert(QStringLiteral("value"), event.value);
        break;
    case GraphEventKind::Unknown:
        break;
    }
    return out;
}

QJsonObject serviceEventToJsonObject(const AudioEvent &event)
{
    if (event.kind == AudioEvent::Kind::EqState) {
        QJsonObject out = event.eqState;
        out.insert(QStringLiteral("event"), QStringLiteral("eqState"));
        return out;
    }
    return graphEventToJsonObject(event.graph);
}

} // namespace vb::audio
