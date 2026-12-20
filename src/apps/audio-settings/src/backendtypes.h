#pragma once

#include <QHash>
#include <QJsonObject>
#include <QJSValue>
#include <QString>
#include <QStringList>
#include <QVector>

class QJSEngine;

namespace vb::audio {

struct GraphNode {
    QString ref;
    quint32 id = 0;
    QHash<QString, QString> properties;
    QString name;
    QString description;
    QString mediaClass;
    int state = 0;
    bool volumeKnown = false;
    double volume = 0;
    bool muted = false;
    QVector<double> channelVolumes;
    QVector<int> channelMap;
    QStringList channelNames;
    QString targetRef;
    bool hasTargetRef = false;
};

struct GraphProfile {
    int index = -1;
    QString name;
    QString description;
    int priority = 0;
    bool available = false;
    int sinks = 0;
    int sources = 0;
};

struct GraphRoute {
    int index = -1;
    int direction = 0;
    int device = -1;
    QString name;
    QString description;
    int priority = 0;
    bool available = false;
    int profile = -1;
};

struct GraphDevice {
    QString ref;
    quint32 id = 0;
    QHash<QString, QString> properties;
    QString name;
    QString description;
    int currentProfile = -1;
    QString currentProfileName;
    QVector<GraphProfile> profiles;
    QVector<GraphRoute> routes;
    QVector<int> currentRoutes;
};

struct GraphPort {
    QString ref;
    quint32 id = 0;
    quint32 nodeId = 0;
    QString nodeRef;
    QString direction;
    QString name;
    QString channel;
    QHash<QString, QString> properties;
};

struct GraphLink {
    QString ref;
    quint32 id = 0;
    quint32 outputNodeId = 0;
    QString outputNodeRef;
    quint32 outputPortId = 0;
    quint32 inputNodeId = 0;
    QString inputNodeRef;
    quint32 inputPortId = 0;
    QString outputPortRef;
    QString inputPortRef;
    int state = 0;
    QString owner;
    bool hasOwner = false;
};

enum class GraphEventKind {
    Unknown,
    Snapshot,
    State,
    NodeAdded,
    NodeChanged,
    NodeRemoved,
    NodeParams,
    DeviceAdded,
    DeviceChanged,
    DeviceRemoved,
    PortAdded,
    PortChanged,
    PortRemoved,
    LinkAdded,
    LinkChanged,
    LinkRemoved,
    ClientAdded,
    MetadataChanged,
};

QString graphEventName(GraphEventKind kind);

struct GraphEvent {
    GraphEventKind kind = GraphEventKind::Unknown;

    // Snapshot
    bool ready = false;
    quint64 epoch = 0;
    QVector<GraphNode> nodes;
    QVector<GraphDevice> devices;
    QVector<GraphPort> ports;
    QVector<GraphLink> links;
    QString defaultSinkName;
    QString defaultSourceName;
    QString configuredSinkName;
    QString configuredSourceName;

    // State
    QString state;
    QString message;

    // Node/device/port/link payloads and removals
    GraphNode node;
    GraphDevice device;
    GraphPort port;
    GraphLink link;
    bool hasId = false;
    quint32 id = 0;
    QString ref;
    QString owner;

    // Node parameter updates
    double volume = 0;
    bool muted = false;
    QVector<double> channelVolumes;
    QVector<int> channelMap;

    // Metadata changes
    QString metadataName;
    quint32 subject = 0;
    QString key;
    QString value;
};

struct AudioEvent {
    enum class Kind { Graph, EqState };
    Kind kind = Kind::EqState;
    GraphEvent graph;
    QJsonObject eqState;

    static AudioEvent fromGraph(const GraphEvent &event)
    {
        AudioEvent out;
        out.kind = Kind::Graph;
        out.graph = event;
        return out;
    }
    static AudioEvent fromEqState(const QJsonObject &state)
    {
        AudioEvent out;
        out.kind = Kind::EqState;
        out.eqState = state;
        return out;
    }
};

bool graphEventHasId(const GraphEvent &event, quint32 &id);
QJsonObject graphEventToJsonObject(const GraphEvent &event);
QJsonObject serviceEventToJsonObject(AudioEvent event);
QJSValue graphEventToJsValue(QJSEngine *engine, const GraphEvent &event);

} // namespace vb::audio
