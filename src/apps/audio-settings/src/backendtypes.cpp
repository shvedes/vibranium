#include "backendtypes.h"

#include <QJSEngine>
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

QJsonObject serviceEventToJsonObject(AudioEvent event)
{
    if (event.kind == AudioEvent::Kind::EqState) {
        QJsonObject out = event.eqState;
        out.insert(QStringLiteral("event"), QStringLiteral("eqState"));
        return out;
    }
    return graphEventToJsonObject(event.graph);
}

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
