#include "graph.h"
#include "pairing.h"

#include <pipewire/context.h>
#include <pipewire/core.h>
#include <pipewire/device.h>
#include <pipewire/extensions/metadata.h>
#include <pipewire/keys.h>
#include <pipewire/link.h>
#include <pipewire/loop.h>
#include <pipewire/main-loop.h>
#include <pipewire/node.h>
#include <pipewire/port.h>
#include <pipewire/properties.h>
#include <pipewire/proxy.h>
#include <pipewire/thread-loop.h>
#include <pipewire/pipewire.h>
#include <spa/param/param-types.h>
#include <spa/param/profile.h>
#include <spa/param/props.h>
#include <spa/param/route-types.h>
#include <spa/param/route.h>
#include <spa/pod/builder.h>
#include <spa/support/loop.h>
#include <chrono>
#include <condition_variable>
#include <sys/eventfd.h>
#include <spa/pod/iter.h>
#include <spa/utils/dict.h>

#include <QJsonDocument>
#include <QSet>

#include <cerrno>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

namespace vb::audio {

namespace {

QString dictGet(const spa_dict *dict, const char *key)
{
    if (dict == nullptr)
        return {};
    const spa_dict_item *item = spa_dict_lookup_item(dict, key);
    return item && item->value ? QString::fromUtf8(item->value) : QString{};
}

QString channelName(int id)
{
    static const char *names[] = {
        "Unknown", "NA", "Mono", "FrontCenter", "FrontLeft", "FrontRight",
        "FrontLeftCenter", "FrontRightCenter", "FrontLeftWide", "FrontRightWide",
        "FrontCenterHigh", "FrontLeftHigh", "FrontRightHigh", "LFE", "LFE2",
        "LFELeft", "LFERight", "SideLeft", "SideRight", "RearCenter",
        "RearLeft", "RearRight", "RearLeftCenter", "RearRightCenter",
        "TopCenter", "TopFrontCenter", "TopFrontLeft", "TopFrontRight",
        "TopFrontLeftCenter", "TopFrontRightCenter", "TopSideLeft",
        "TopSideRight", "TopRearCenter", "TopRearLeft", "TopRearRight",
        "TopRearLeftCenter", "TopRearRightCenter", "BottomCenter",
        "BottomLeftCenter", "BottomRightCenter",
    };
    if (id < 0 || id >= int(sizeof(names) / sizeof(names[0])))
        return {};
    return QLatin1String(names[id]);
}

// PipeWire's channel enum puts FL/FR before FC and groups the surround
// positions differently from the Quickshell PwAudioChannel enum the UI reads.
// Map SPA ids to the frontend enum before storing channelMap.
int pwChannelFromSpa(int id)
{
    static const int map[] = {
        0, 1, 2, 4, 5, 3, 13, 17, 18, 6, 7, 19, 20, 21, 24, 26,
        25, 27, 33, 32, 34, 22, 23, 8, 9, 14, 11, 10, 12, 28, 29,
        30, 31, 15, 16, 37, 38, 39,
    };
    if (id < 0 || id >= int(sizeof(map) / sizeof(map[0])))
        return 0;
    return map[id];
}

QString metadataNameValue(const QString &value)
{
    const QString text = value.trimmed();
    if (text.startsWith(QLatin1Char('{'))) {
        const QJsonDocument doc = QJsonDocument::fromJson(text.toUtf8());
        if (doc.isObject()) {
            const QString name = doc.object().value(QStringLiteral("name")).toString();
            if (!name.isEmpty())
                return name;
        }
        return {};
    }
    if (text.size() >= 2 && text.startsWith(QLatin1Char('"')) && text.endsWith(QLatin1Char('"'))) {
        const QJsonDocument doc = QJsonDocument::fromJson(QByteArray("[" + text.toUtf8() + "]"));
        if (doc.isArray() && !doc.array().isEmpty() && doc.array().first().isString())
            return doc.array().first().toString();
    }
    return text;
}

} // namespace

struct Graph::Impl {
    pw_thread_loop *loop = nullptr;
    pw_context *context = nullptr;
    pw_core *core = nullptr;
    pw_registry *registry = nullptr;
    spa_hook coreHook{};
    spa_hook registryHook{};
    int syncSeq = 0;
    bool syncDone = false;
    bool enumSyncPosted = false;
    std::atomic<int> teardownSyncSeq{-1};
    std::atomic<bool> teardownSyncDone{false};
    std::atomic<bool> teardownSyncFailed{false};
    bool dead = false;
    std::atomic<bool> stopping{false};
    quint64 epoch = 1;

    struct Node {
        quint32 id = 0;
        quint64 serial = 0;
        pw_node *proxy = nullptr;
        spa_hook hook{};
        QHash<QString, QString> props;
        int state = 0;
        bool infoSeen = false; // a nodeInfo event merged info props (global props alone lack filter.smart.*)
        bool volumeKnown = false;
        double volume = 0;
        bool muted = false;
        QVector<double> channelVolumes;
        QVector<int> channelMap;
    };
    struct Profile {
        int index = -1;
        QString name;
        QString description;
        int priority = 0;
        bool available = false;
        int sinks = 0;
        int sources = 0;
    };
    struct Route {
        int index = -1;
        int direction = 0;
        int device = -1;
        QString name;
        QString description;
        int priority = 0;
        bool available = false;
        int profile = -1;
    };
    struct Device {
        quint32 id = 0;
        quint64 serial = 0;
        pw_device *proxy = nullptr;
        spa_hook hook{};
        QHash<QString, QString> props;
        QVector<Profile> profiles;
        QVector<Profile> enumProfiles;
        int currentProfile = -1;
        QString currentProfileName;
        QVector<Route> routes;
        QVector<Route> enumRoutes;
        QVector<Route> currentRoutes;
    };
    struct Port {
        quint32 id = 0;
        quint64 serial = 0;
        pw_port *proxy = nullptr;
        spa_hook hook{};
        int direction = 0;
        quint32 nodeId = 0;
        QHash<QString, QString> props;
    };
    struct Link {
        quint32 id = 0;
        quint64 serial = 0;
        pw_link *proxy = nullptr;
        spa_hook hook{};
        quint32 outNode = 0;
        quint32 outPort = 0;
        quint32 inNode = 0;
        quint32 inPort = 0;
        int state = 0;
        QHash<QString, QString> props;
        QString owner;
    };
    struct Client {
        quint32 id = 0;
        quint64 serial = 0;
        QHash<QString, QString> props;
    };
    struct Metadata {
        quint32 id = 0;
        quint64 serial = 0;
        pw_metadata *proxy = nullptr;
        spa_hook hook{};
        QString name;
        QHash<QString, QString> bySubjectKey;
    };

    QHash<quint32, Node> nodes;
    QHash<quint32, Device> devices;
    QHash<quint32, Port> ports;
    QHash<quint32, Link> links;
    QHash<quint32, Client> clients;
    QHash<quint32, Metadata> metadatas;
    QHash<quint32, quint64> serials;
    // Links this process created or adopted, by owner tag. A link enters its
    // owner's set only when its global appears matching a pending creation.
    struct PendingLink {
        QString owner;
        quint32 outPort = 0;
        quint32 inPort = 0;
        void *proxy = nullptr;
    };
    QVector<PendingLink> pendingLinks;
    QHash<QString, QVector<QString>> ownedLinks; // owner -> link refs
    std::atomic<int> loopbackOwnedCount{0};
    std::atomic<int> loopbackPendingCount{0};
    // stream node id -> device node id, from "default" metadata target.object.
    QHash<quint32, quint32> streamTargets;
    QString defaultSinkName;
    QString defaultSourceName;
    QString configuredSinkName;
    QString configuredSourceName;
    QString monitorDeviceRef;
    bool loopbackEnabled = false;
    QString loopbackSourceName;
    QString loopbackSinkName;
    QString loopbackSourceRef;
    QString loopbackSinkRef;
    QVector<void *> createdLinkProxies;
    std::mutex mutex;
    // Cross-thread job queue drained by an event source on the PipeWire
    // thread. pw_loop_invoke proved unreliable for our teardown ordering;
    // this queue is FIFO, owned here, and drained to empty before the
    // context is destroyed in stop.
    std::mutex jobMutex;
    std::condition_variable jobCv;
    std::deque<std::function<void()>> jobs;
    spa_source *jobSource = nullptr;
    bool stopRequested = false;
    bool contextDestroyed = false;
};

namespace {

struct ListenerData {
    Graph::Impl *impl;
    Graph *graph;
    quint32 id;
};

QHash<QString, QString> toHash(const spa_dict *dict)
{
    QHash<QString, QString> out;
    if (dict == nullptr)
        return out;
    for (uint32_t i = 0; i < dict->n_items; ++i) {
        const spa_dict_item *item = &dict->items[i];
        if (item->key && item->value)
            out.insert(QString::fromUtf8(item->key), QString::fromUtf8(item->value));
    }
    return out;
}

void mergeProps(QHash<QString, QString> &into, const spa_dict *dict)
{
    // Global (registry) props carry node.name and friends; info props carry
    // the live subset and omit some of them. Replacing would lose the name,
    // so info props merge into the global set.
    if (dict == nullptr)
        return;
    for (uint32_t i = 0; i < dict->n_items; ++i) {
        const spa_dict_item *item = &dict->items[i];
        if (item->key && item->value)
            into.insert(QString::fromUtf8(item->key), QString::fromUtf8(item->value));
    }
}

QString refOf(const Graph::Impl *impl, quint32 id)
{
    auto it = impl->serials.constFind(id);
    if (it == impl->serials.constEnd())
        return {};
    return QStringLiteral("%1:%2:%3").arg(impl->epoch).arg(id).arg(*it);
}

bool parseRef(const Graph::Impl *impl, const QString &ref, quint32 &id, quint64 &serial)
{
    const QStringList parts = ref.split(QLatin1Char(':'));
    if (parts.size() != 3)
        return false;
    bool ok = false;
    const quint64 epoch = parts[0].toULongLong(&ok);
    if (!ok || epoch != impl->epoch)
        return false;
    id = parts[1].toUInt(&ok);
    if (!ok)
        return false;
    serial = parts[2].toULongLong(&ok);
    if (!ok)
        return false;
    auto it = impl->serials.constFind(id);
    return it != impl->serials.constEnd() && *it == serial;
}

// --- typed frontend values (built on the PipeWire thread, cheap dicts) ---

GraphNode nodeValue(const Graph::Impl *impl, const Graph::Impl::Node &node)
{
    GraphNode out;
    out.ref = refOf(impl, node.id);
    out.id = node.id;
    out.properties = node.props;
    out.name = node.props.value(QStringLiteral("node.name"));
    out.description = node.props.value(QStringLiteral("node.description"));
    out.mediaClass = node.props.value(QStringLiteral("media.class"));
    out.state = node.state;
    out.volumeKnown = node.volumeKnown;
    out.volume = node.volume;
    out.muted = node.muted;
    out.channelVolumes = node.channelVolumes;
    out.channelMap = node.channelMap;
    for (int ch : node.channelMap)
        out.channelNames.append(channelName(ch));
    const QString target = impl->streamTargets.value(node.id) == 0
        ? QString{}
        : refOf(impl, impl->streamTargets.value(node.id));
    if (!target.isEmpty()) {
        out.targetRef = target;
        out.hasTargetRef = true;
    }
    return out;
}

GraphDevice deviceValue(const Graph::Impl *impl, const Graph::Impl::Device &device)
{
    GraphDevice out;
    out.ref = refOf(impl, device.id);
    out.id = device.id;
    out.properties = device.props;
    out.name = device.props.value(QStringLiteral("device.name"));
    out.description = device.props.value(QStringLiteral("device.description"));
    out.currentProfile = device.currentProfile;
    out.currentProfileName = device.currentProfileName;
    for (const auto &p : device.profiles) {
        GraphProfile one;
        one.index = p.index;
        one.name = p.name;
        one.description = p.description;
        one.priority = p.priority;
        one.available = p.available;
        one.sinks = p.sinks;
        one.sources = p.sources;
        out.profiles.append(one);
    }
    for (const auto &r : device.routes) {
        GraphRoute one;
        one.index = r.index;
        one.direction = r.direction;
        one.device = r.device;
        one.name = r.name;
        one.description = r.description;
        one.priority = r.priority;
        one.available = r.available;
        one.profile = r.profile;
        out.routes.append(one);
    }
    for (const auto &r : device.currentRoutes)
        out.currentRoutes.append(r.index);
    return out;
}

GraphPort portValue(const Graph::Impl *impl, const Graph::Impl::Port &port)
{
    GraphPort out;
    out.ref = refOf(impl, port.id);
    out.id = port.id;
    out.nodeId = port.nodeId;
    out.nodeRef = refOf(impl, port.nodeId);
    out.direction = port.direction == SPA_DIRECTION_OUTPUT ? QStringLiteral("output") : QStringLiteral("input");
    out.name = port.props.value(QStringLiteral("port.name"));
    out.channel = port.props.value(QStringLiteral("audio.channel"));
    out.properties = port.props;
    return out;
}

GraphLink linkValue(const Graph::Impl *impl, const Graph::Impl::Link &link)
{
    GraphLink out;
    out.ref = refOf(impl, link.id);
    out.id = link.id;
    out.outputNodeId = link.outNode;
    out.outputNodeRef = refOf(impl, link.outNode);
    out.outputPortId = link.outPort;
    out.inputNodeId = link.inNode;
    out.inputNodeRef = refOf(impl, link.inNode);
    out.inputPortId = link.inPort;
    out.outputPortRef = refOf(impl, link.outPort);
    out.inputPortRef = refOf(impl, link.inPort);
    out.state = link.state;
    if (!link.owner.isEmpty()) {
        out.owner = link.owner;
        out.hasOwner = true;
    }
    return out;
}

// --- SPA pod parsing helpers ---

Graph::Impl::Profile parseProfilePod(const spa_pod *pod)
{
    Graph::Impl::Profile profile;
    const spa_pod_prop *prop = nullptr;
    SPA_POD_OBJECT_FOREACH(reinterpret_cast<const spa_pod_object *>(pod), prop) {
        switch (prop->key) {
        case SPA_PARAM_PROFILE_index: {
            int32_t v = -1;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                profile.index = v;
            break;
        }
        case SPA_PARAM_PROFILE_name: {
            const char *v = nullptr;
            if (spa_pod_get_string(&prop->value, &v) == 0 && v)
                profile.name = QString::fromUtf8(v);
            break;
        }
        case SPA_PARAM_PROFILE_description: {
            const char *v = nullptr;
            if (spa_pod_get_string(&prop->value, &v) == 0 && v)
                profile.description = QString::fromUtf8(v);
            break;
        }
        case SPA_PARAM_PROFILE_priority: {
            int32_t v = 0;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                profile.priority = v;
            break;
        }
        case SPA_PARAM_PROFILE_available: {
            uint32_t v = 0;
            if (spa_pod_get_id(&prop->value, &v) == 0)
                profile.available = v == SPA_PARAM_AVAILABILITY_yes;
            break;
        }
        case SPA_PARAM_PROFILE_classes: {
            // Struct(Int count, Struct(String class, Int n, String prop,
            // Array(Int) devices)...) — count sinks/sources from the class
            // names Audio/Sink and Audio/Source.
            const spa_pod *item = nullptr;
            SPA_POD_STRUCT_FOREACH(reinterpret_cast<const spa_pod_struct *>(&prop->value), item) {
                if (item->type != SPA_TYPE_Struct)
                    continue;
                QString cls;
                int count = 0;
                bool first = true;
                const spa_pod *field = nullptr;
                SPA_POD_STRUCT_FOREACH(reinterpret_cast<const spa_pod_struct *>(item), field) {
                    if (first) {
                        const char *v = nullptr;
                        if (spa_pod_get_string(field, &v) == 0 && v)
                            cls = QString::fromUtf8(v);
                        first = false;
                    } else if (count == 0) {
                        int32_t v = 0;
                        if (spa_pod_get_int(field, &v) == 0)
                            count = v;
                    }
                }
                if (cls == QLatin1String("Audio/Sink"))
                    profile.sinks = count;
                else if (cls == QLatin1String("Audio/Source"))
                    profile.sources = count;
            }
            break;
        }
        default:
            break;
        }
    }
    return profile;
}

Graph::Impl::Route parseRoutePod(const spa_pod *pod)
{
    Graph::Impl::Route route;
    const spa_pod_prop *prop = nullptr;
    SPA_POD_OBJECT_FOREACH(reinterpret_cast<const spa_pod_object *>(pod), prop) {
        switch (prop->key) {
        case SPA_PARAM_ROUTE_index: {
            int32_t v = -1;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                route.index = v;
            break;
        }
        case SPA_PARAM_ROUTE_direction: {
            uint32_t v = 0;
            if (spa_pod_get_id(&prop->value, &v) == 0)
                route.direction = int(v);
            break;
        }
        case SPA_PARAM_ROUTE_device: {
            int32_t v = -1;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                route.device = v;
            break;
        }
        case SPA_PARAM_ROUTE_name: {
            const char *v = nullptr;
            if (spa_pod_get_string(&prop->value, &v) == 0 && v)
                route.name = QString::fromUtf8(v);
            break;
        }
        case SPA_PARAM_ROUTE_description: {
            const char *v = nullptr;
            if (spa_pod_get_string(&prop->value, &v) == 0 && v)
                route.description = QString::fromUtf8(v);
            break;
        }
        case SPA_PARAM_ROUTE_priority: {
            int32_t v = 0;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                route.priority = v;
            break;
        }
        case SPA_PARAM_ROUTE_available: {
            uint32_t v = 0;
            if (spa_pod_get_id(&prop->value, &v) == 0)
                route.available = v == SPA_PARAM_AVAILABILITY_yes;
            break;
        }
        case SPA_PARAM_ROUTE_profile: {
            int32_t v = -1;
            if (spa_pod_get_int(&prop->value, &v) == 0)
                route.profile = v;
            break;
        }
        default:
            break;
        }
    }
    return route;
}

} // namespace

// --- callbacks (PipeWire thread) ---

namespace {

void onCoreInfo(void *data, const pw_core_info *info)
{
    Q_UNUSED(info)
    auto *graph = static_cast<Graph *>(data);
    Q_UNUSED(graph)
}

void onCoreDone(void *data, uint32_t id, int seq)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    if (id != PW_ID_CORE)
        return;
    const int waitSeq = impl->teardownSyncSeq.load(std::memory_order_acquire);
    if (waitSeq >= 0 && seq == waitSeq) {
        impl->teardownSyncDone.store(true, std::memory_order_release);
        ud->graph->wake();
    }
    if (seq != impl->syncSeq || impl->syncDone)
        return;
    // The first core sync can land before device profile and route replies.
    // Post one more sync so those replies arrive before the snapshot boundary.
    if (!impl->enumSyncPosted) {
        impl->enumSyncPosted = true;
        if (impl->core != nullptr) {
            const int nextSeq = pw_core_sync(impl->core, PW_ID_CORE, 0);
            if (nextSeq >= 0) {
                impl->syncSeq = nextSeq;
                return;
            }
        }
    }
    impl->syncDone = true;
    GraphEvent event;
    event.kind = GraphEventKind::Snapshot;
    event.ready = true;
    event.epoch = impl->epoch;
    for (auto it = impl->nodes.constBegin(); it != impl->nodes.constEnd(); ++it)
        event.nodes.append(nodeValue(impl, it.value()));
    for (auto it = impl->devices.constBegin(); it != impl->devices.constEnd(); ++it)
        event.devices.append(deviceValue(impl, it.value()));
    for (auto it = impl->ports.constBegin(); it != impl->ports.constEnd(); ++it)
        event.ports.append(portValue(impl, it.value()));
    for (auto it = impl->links.constBegin(); it != impl->links.constEnd(); ++it)
        event.links.append(linkValue(impl, it.value()));
    event.defaultSinkName = impl->defaultSinkName;
    event.defaultSourceName = impl->defaultSourceName;
    event.configuredSinkName = impl->configuredSinkName;
    event.configuredSourceName = impl->configuredSourceName;
    ud->graph->postEvent(std::move(event));
    // Ready flag for isReady polling from the Qt thread.
    QMetaObject::invokeMethod(ud->graph, [ud, impl] {
        // runs on the graph's thread only if it has one; harmless either way
        Q_UNUSED(ud)
        Q_UNUSED(impl)
    }, Qt::QueuedConnection);
}

void onCoreError(void *data, uint32_t id, int seq, int res, const char *message)
{
    Q_UNUSED(seq)
    if (id != PW_ID_CORE)
        return;
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || ud->impl->dead)
        return;
    ud->impl->dead = true;
    GraphEvent event;
    event.kind = GraphEventKind::State;
    event.state = QStringLiteral("disconnected");
    event.message = message ? QString::fromUtf8(message) : QStringLiteral("PipeWire error %1").arg(res);
    ud->graph->postEvent(std::move(event));
}

void onRegistryGlobal(void *data, uint32_t id, uint32_t permissions, const char *type, uint32_t version, const spa_dict *props);
void onRegistryGlobalRemove(void *data, uint32_t id);

void nodeInfo(void *data, const pw_node_info *info)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || info == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->nodes.find(ud->id);
    if (it == impl->nodes.end())
        return;
    it.value().infoSeen = true;
    if (info->props)
        mergeProps(it.value().props, info->props);
    it.value().state = int(info->state);
    if (!impl->syncDone) {
        // Initial props ride the snapshot; deltas start after the boundary.
        return;
    }
    GraphEvent event;
    event.kind = GraphEventKind::NodeChanged;
    event.node = nodeValue(impl, it.value());
    ud->graph->postEvent(std::move(event));
}

void nodeParam(void *data, int seq, uint32_t paramId, uint32_t index, uint32_t next, const spa_pod *param)
{
    // PipeWire callback for a node's parameter pods. Only Props updates
    // reach the graph model; each update is merged into the cached node
    // and published as a single NodeChanged event after the initial sync.
    Q_UNUSED(seq)
    Q_UNUSED(index)
    Q_UNUSED(next)
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || param == nullptr || paramId != SPA_PARAM_Props)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->nodes.find(ud->id);
    if (it == impl->nodes.end())
        return;
    Graph::Impl::Node &node = it.value();
    bool changed = false;
    // Both mute props are collected first because their order in the pod is
    // not fixed; which one wins is decided after the loop.
    bool muteSeen = false;
    bool muteValue = false;
    bool softMuteSeen = false;
    bool softMuteValue = false;
    const spa_pod_prop *prop = nullptr;
    SPA_POD_OBJECT_FOREACH(reinterpret_cast<const spa_pod_object *>(param), prop) {
        switch (prop->key) {
        case SPA_PROP_volume: {
            float v = 0;
            if (spa_pod_get_float(&prop->value, &v) == 0) {
                node.volume = v;
                node.volumeKnown = true;
                changed = true;
            }
            break;
        }
        case SPA_PROP_mute: {
            bool v = false;
            if (spa_pod_get_bool(&prop->value, &v) == 0) {
                muteSeen = true;
                muteValue = v;
            }
            break;
        }
        case SPA_PROP_softMute: {
            bool v = false;
            if (spa_pod_get_bool(&prop->value, &v) == 0) {
                softMuteSeen = true;
                softMuteValue = v;
            }
            break;
        }
        case SPA_PROP_channelVolumes: {
            const auto *array = reinterpret_cast<const spa_pod_array *>(&prop->value);
            // The array is read in place, so its element layout must match.
            if (SPA_POD_ARRAY_VALUE_TYPE(array) != SPA_TYPE_Float
                || SPA_POD_ARRAY_VALUE_SIZE(array) != sizeof(float))
                break;
            const uint32_t count = SPA_POD_ARRAY_N_VALUES(array);
            if (count == 0)
                break;
            const auto *values = static_cast<const float *>(SPA_POD_ARRAY_VALUES(array));
            QVector<double> volumes;
            volumes.reserve(int(count));
            for (uint32_t i = 0; i < count; ++i) {
                if (std::isfinite(values[i]) && values[i] >= 0.0f)
                    volumes.append(values[i]);
            }
            if (!volumes.isEmpty()) {
                node.channelVolumes = volumes;
                changed = true;
            }
            break;
        }
        case SPA_PROP_channelMap: {
            const auto *array = reinterpret_cast<const spa_pod_array *>(&prop->value);
            if (SPA_POD_ARRAY_VALUE_TYPE(array) != SPA_TYPE_Id
                || SPA_POD_ARRAY_VALUE_SIZE(array) != sizeof(uint32_t))
                break;
            const uint32_t count = SPA_POD_ARRAY_N_VALUES(array);
            if (count == 0)
                break;
            const auto *values = static_cast<const uint32_t *>(SPA_POD_ARRAY_VALUES(array));
            QVector<int> map;
            map.reserve(int(count));
            for (uint32_t i = 0; i < count; ++i)
                map.append(pwChannelFromSpa(int(values[i])));
            if (!map.isEmpty()) {
                node.channelMap = map;
                changed = true;
            }
            break;
        }
        default:
            break;
        }
    }
    // PipeWire 1.6 applies the effective mute in software and reports it via
    // softMute; fall back to mute when a node publishes only the legacy prop.
    if (softMuteSeen || muteSeen) {
        node.muted = softMuteSeen ? softMuteValue : muteValue;
        changed = true;
    }
    // Before the sync boundary the snapshot carries this state.
    if (!changed || !impl->syncDone)
        return;
    GraphEvent event;
    event.kind = GraphEventKind::NodeParams;
    event.hasId = true;
    event.ref = refOf(impl, node.id);
    event.id = node.id;
    event.volumeKnown = node.volumeKnown;
    event.volume = node.volume;
    event.muted = node.muted;
    event.channelVolumes = node.channelVolumes;
    event.channelMap = node.channelMap;
    ud->graph->postEvent(std::move(event));
}

void deviceInfo(void *data, const pw_device_info *info)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || info == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->devices.find(ud->id);
    if (it == impl->devices.end())
        return;
    if (info->props)
        mergeProps(it.value().props, info->props);
    if (!impl->syncDone)
        return;
    GraphEvent event;
    event.kind = GraphEventKind::DeviceChanged;
    event.device = deviceValue(impl, it.value());
    ud->graph->postEvent(std::move(event));
}

void deviceParam(void *data, int seq, uint32_t paramId, uint32_t index, uint32_t next, const spa_pod *param)
{
    Q_UNUSED(seq)
    Q_UNUSED(index)
    Q_UNUSED(next)
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || param == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->devices.find(ud->id);
    if (it == impl->devices.end())
        return;
    Graph::Impl::Device &device = it.value();
    bool publish = impl->syncDone;
    if (paramId == SPA_PARAM_EnumProfile) {
        // PipeWire streams enumerated entries with next = index + 1 and sends
        // no end marker, so keep the growing list for the snapshot and for
        // later deviceChanged events.
        device.enumProfiles.append(parseProfilePod(param));
        device.profiles = device.enumProfiles;
    } else if (paramId == SPA_PARAM_EnumRoute) {
        device.enumRoutes.append(parseRoutePod(param));
        device.routes = device.enumRoutes;
    } else if (paramId == SPA_PARAM_Profile) {
        const Graph::Impl::Profile current = parseProfilePod(param);
        device.currentProfile = current.index;
        device.currentProfileName = current.name;
    } else if (paramId == SPA_PARAM_Route) {
        const Graph::Impl::Route current = parseRoutePod(param);
        bool replaced = false;
        for (auto &r : device.currentRoutes) {
            if (r.index == current.index && r.direction == current.direction) {
                r = current;
                replaced = true;
                break;
            }
        }
        if (!replaced)
            device.currentRoutes.append(current);
    } else {
        return;
    }
    if (!publish)
        return;
    GraphEvent event;
    event.kind = GraphEventKind::DeviceChanged;
    event.device = deviceValue(impl, device);
    ud->graph->postEvent(std::move(event));
}

void portInfo(void *data, const pw_port_info *info)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || info == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->ports.find(ud->id);
    if (it == impl->ports.end())
        return;
    if (info->props)
        mergeProps(it.value().props, info->props);
    it.value().direction = int(info->direction);
    const QString nodeIdText = it.value().props.value(QStringLiteral("node.id"));
    if (!nodeIdText.isEmpty()) {
        bool ok = false;
        const uint32_t nodeId = nodeIdText.toUInt(&ok);
        if (ok)
            it.value().nodeId = nodeId;
    }
    if (!impl->syncDone)
        return;
    GraphEvent event;
    event.kind = GraphEventKind::PortChanged;
    event.port = portValue(impl, it.value());
    ud->graph->postEvent(std::move(event));
}

void adoptPendingLinks(Graph::Impl *impl);
void recountLoopbackLinks(Graph::Impl *impl);

void linkInfo(void *data, const pw_link_info *info)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || info == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    auto it = impl->links.find(ud->id);
    if (it == impl->links.end())
        return;
    Graph::Impl::Link &link = it.value();
    link.outNode = info->output_node_id;
    link.outPort = info->output_port_id;
    link.inNode = info->input_node_id;
    link.inPort = info->input_port_id;
    link.state = int(info->state);
    if (info->props)
        mergeProps(link.props, info->props);
    adoptPendingLinks(impl);
    if (!impl->syncDone)
        return;
    GraphEvent event;
    event.kind = GraphEventKind::LinkChanged;
    event.link = linkValue(impl, link);
    ud->graph->postEvent(std::move(event));
}

int metadataProperty(void *data, uint32_t subject, const char *key, const char *type, const char *value)
{
    Q_UNUSED(type)
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || key == nullptr)
        return 0;
    Graph::Impl *impl = ud->impl;
    auto it = impl->metadatas.find(ud->id);
    if (it == impl->metadatas.end())
        return 0;
    Graph::Impl::Metadata &meta = it.value();
    const QString k = QString::fromUtf8(key);
    const QString storageKey = QStringLiteral("%1:%2").arg(subject).arg(k);
    if (value == nullptr)
        meta.bySubjectKey.remove(storageKey);
    else
        meta.bySubjectKey.insert(storageKey, QString::fromUtf8(value));

    if (meta.name == QLatin1String("default")) {
        if (subject == 0) {
            const QString parsed = metadataNameValue(value ? QString::fromUtf8(value) : QString{});
            if (k == QLatin1String("default.configured.audio.sink"))
                impl->configuredSinkName = parsed;
            else if (k == QLatin1String("default.configured.audio.source"))
                impl->configuredSourceName = parsed;
            else if (k == QLatin1String("default.audio.sink"))
                impl->defaultSinkName = parsed;
            else if (k == QLatin1String("default.audio.source"))
                impl->defaultSourceName = parsed;
        } else if (k == QLatin1String("target.object") || k == QLatin1String("target.node")) {
            if (value == nullptr) {
                impl->streamTargets.remove(subject);
            } else {
                bool ok = false;
                const uint32_t target = metadataNameValue(QString::fromUtf8(value)).toUInt(&ok);
                if (ok && target != 0)
                    impl->streamTargets.insert(subject, target);
            }
        }
    }
    if (impl->syncDone) {
        GraphEvent event;
        event.kind = GraphEventKind::MetadataChanged;
        event.metadataName = meta.name;
        event.subject = subject;
        event.key = k;
        event.value = value ? QString::fromUtf8(value) : QString{};
        ud->graph->postEvent(std::move(event));
    }
    return 0;
}

void onRegistryGlobal(void *data, uint32_t id, uint32_t permissions, const char *type, uint32_t version, const spa_dict *props)
{
    Q_UNUSED(permissions)
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr || type == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    const QString iface = QString::fromUtf8(type);
    Graph *graph = ud->graph;

    auto nextSerial = [&]() -> quint64 {
        const quint64 serial = impl->serials.value(id, 0) + 1;
        impl->serials.insert(id, serial);
        return serial;
    };

    if (iface == QLatin1String(PW_TYPE_INTERFACE_Node)) {
        auto *proxy = static_cast<pw_node *>(pw_registry_bind(impl->registry, id, type, std::min(version, uint32_t(PW_VERSION_NODE)), sizeof(ListenerData)));
        if (proxy == nullptr)
            return;
        Graph::Impl::Node node;
        node.id = id;
        node.serial = nextSerial();
        node.proxy = proxy;
        node.props = toHash(props);
        impl->nodes.insert(id, node);
        auto *listenerData = new ListenerData{impl, graph, id};
        static const pw_node_events events{0, nodeInfo, nodeParam};
        pw_node_add_listener(proxy, &impl->nodes[id].hook, &events, listenerData);
        uint32_t ids[] = {SPA_PARAM_Props};
        pw_node_subscribe_params(proxy, ids, 1);
        pw_node_enum_params(proxy, 1, SPA_PARAM_Props, 0, 1, nullptr);
        if (impl->syncDone) {
            GraphEvent event;
            event.kind = GraphEventKind::NodeAdded;
            event.node = nodeValue(impl, impl->nodes[id]);
            graph->postEvent(std::move(event));
        }
    } else if (iface == QLatin1String(PW_TYPE_INTERFACE_Device)) {
        auto *proxy = static_cast<pw_device *>(pw_registry_bind(impl->registry, id, type, std::min(version, uint32_t(PW_VERSION_DEVICE)), sizeof(ListenerData)));
        if (proxy == nullptr)
            return;
        Graph::Impl::Device device;
        device.id = id;
        device.serial = nextSerial();
        device.proxy = proxy;
        device.props = toHash(props);
        impl->devices.insert(id, device);
        auto *listenerData = new ListenerData{impl, graph, id};
        static const pw_device_events events{0, deviceInfo, deviceParam};
        pw_device_add_listener(proxy, &impl->devices[id].hook, &events, listenerData);
        uint32_t ids[] = {SPA_PARAM_Profile, SPA_PARAM_Route};
        pw_device_subscribe_params(proxy, ids, 2);
        device.enumProfiles.clear();
        device.enumRoutes.clear();
        pw_device_enum_params(proxy, 0, SPA_PARAM_EnumProfile, 0, 0, nullptr);
        pw_device_enum_params(proxy, 0, SPA_PARAM_EnumRoute, 0, 0, nullptr);
        if (impl->syncDone) {
            GraphEvent event;
            event.kind = GraphEventKind::DeviceAdded;
            event.device = deviceValue(impl, impl->devices[id]);
            graph->postEvent(std::move(event));
        }
    } else if (iface == QLatin1String(PW_TYPE_INTERFACE_Port)) {
        auto *proxy = static_cast<pw_port *>(pw_registry_bind(impl->registry, id, type, std::min(version, uint32_t(PW_VERSION_PORT)), sizeof(ListenerData)));
        if (proxy == nullptr)
            return;
        Graph::Impl::Port port;
        port.id = id;
        port.serial = nextSerial();
        port.proxy = proxy;
        port.props = toHash(props);
        const QString nodeIdText = port.props.value(QStringLiteral("node.id"));
        if (!nodeIdText.isEmpty()) {
            bool ok = false;
            port.nodeId = nodeIdText.toUInt(&ok);
        }
        port.direction = port.props.value(QStringLiteral("port.direction")) == QLatin1String("out")
            ? SPA_DIRECTION_OUTPUT
            : SPA_DIRECTION_INPUT;
        impl->ports.insert(id, port);
        auto *listenerData = new ListenerData{impl, graph, id};
        static const pw_port_events events{0, portInfo, nullptr};
        pw_port_add_listener(proxy, &impl->ports[id].hook, &events, listenerData);
        if (impl->syncDone) {
            GraphEvent event;
            event.kind = GraphEventKind::PortAdded;
            event.port = portValue(impl, impl->ports[id]);
            graph->postEvent(std::move(event));
        }
    } else if (iface == QLatin1String(PW_TYPE_INTERFACE_Link)) {
        auto *proxy = static_cast<pw_link *>(pw_registry_bind(impl->registry, id, type, std::min(version, uint32_t(PW_VERSION_LINK)), sizeof(ListenerData)));
        if (proxy == nullptr)
            return;
        Graph::Impl::Link link;
        link.id = id;
        link.serial = nextSerial();
        link.proxy = proxy;
        link.props = toHash(props);
        impl->links.insert(id, link);
        auto *listenerData = new ListenerData{impl, graph, id};
        static const pw_link_events events{0, linkInfo};
        pw_link_add_listener(proxy, &impl->links[id].hook, &events, listenerData);
        // The link's endpoints arrive with its first info event, which the
        // listener above receives next; ownership matching happens in
        // postLinkInfo below via a queued pass — handled by re-checking at
        // snapshot/delta time in adoptPendingLinks.
        if (impl->syncDone) {
            GraphEvent event;
            event.kind = GraphEventKind::LinkAdded;
            event.link = linkValue(impl, impl->links[id]);
            graph->postEvent(std::move(event));
        }
    } else if (iface == QLatin1String(PW_TYPE_INTERFACE_Client)) {
        Graph::Impl::Client client;
        client.id = id;
        client.serial = nextSerial();
        client.props = toHash(props);
        impl->clients.insert(id, client);
        if (impl->syncDone) {
            GraphEvent event;
            event.kind = GraphEventKind::ClientAdded;
            event.hasId = true;
            event.id = id;
            graph->postEvent(std::move(event));
        }
    } else if (iface == QLatin1String(PW_TYPE_INTERFACE_Metadata)) {
        auto *proxy = static_cast<pw_metadata *>(pw_registry_bind(impl->registry, id, type, std::min(version, uint32_t(PW_VERSION_METADATA)), sizeof(ListenerData)));
        if (proxy == nullptr)
            return;
        Graph::Impl::Metadata meta;
        meta.id = id;
        meta.serial = nextSerial();
        meta.proxy = proxy;
        meta.name = dictGet(props, PW_KEY_METADATA_NAME);
        impl->metadatas.insert(id, meta);
        auto *listenerData = new ListenerData{impl, graph, id};
        static const pw_metadata_events events{0, metadataProperty};
        pw_metadata_add_listener(proxy, &impl->metadatas[id].hook, &events, listenerData);
    } else {
        (void)nextSerial();
    }
}

void onRegistryGlobalRemove(void *data, uint32_t id)
{
    auto *ud = static_cast<ListenerData *>(data);
    if (ud == nullptr || ud->impl == nullptr)
        return;
    Graph::Impl *impl = ud->impl;
    // Prune owned-link records for the vanished object and report removals
    // for the kinds the frontend draws.
    const bool wasNode = impl->nodes.contains(id);
    const bool wasDevice = impl->devices.contains(id);
    const bool wasPort = impl->ports.contains(id);
    const bool wasLink = impl->links.contains(id);
    QString removedOwner;
    const QString removedRef = wasLink ? refOf(impl, id) : QString();
    if (wasLink)
        removedOwner = impl->links.value(id).owner;
    auto eraseProxy = [&](auto &map) {
        auto it = map.find(id);
        if (it == map.end())
            return;
        if (it.value().proxy)
            pw_proxy_destroy(reinterpret_cast<pw_proxy *>(it.value().proxy));
        map.remove(id);
    };
    if (wasNode)
        eraseProxy(impl->nodes);
    if (wasDevice)
        eraseProxy(impl->devices);
    if (wasPort)
        eraseProxy(impl->ports);
    if (wasLink)
        eraseProxy(impl->links);
    impl->clients.remove(id);
    if (auto it = impl->metadatas.find(id); it != impl->metadatas.end()) {
        if (it.value().proxy)
            pw_proxy_destroy(reinterpret_cast<pw_proxy *>(it.value().proxy));
        impl->metadatas.remove(id);
    }
    if (wasLink) {
        for (auto ownedIt = impl->ownedLinks.begin(); ownedIt != impl->ownedLinks.end();) {
            ownedIt.value().removeAll(removedRef);
            if (ownedIt.value().isEmpty())
                ownedIt = impl->ownedLinks.erase(ownedIt);
            else
                ++ownedIt;
        }
        recountLoopbackLinks(impl);
    }
    impl->serials.remove(id);
    impl->streamTargets.remove(id);
    if (wasLink && impl->syncDone) {
        GraphEvent event;
        event.kind = GraphEventKind::LinkRemoved;
        event.hasId = true;
        event.id = id;
        event.owner = removedOwner;
        event.ref = removedRef;
        ud->graph->postEvent(std::move(event));
    }
    if (wasNode && impl->syncDone) {
        GraphEvent event;
        event.kind = GraphEventKind::NodeRemoved;
        event.hasId = true;
        event.id = id;
        ud->graph->postEvent(std::move(event));
    }
    if (wasDevice && impl->syncDone) {
        GraphEvent event;
        event.kind = GraphEventKind::DeviceRemoved;
        event.hasId = true;
        event.id = id;
        ud->graph->postEvent(std::move(event));
    }
    if (wasPort && impl->syncDone) {
        GraphEvent event;
        event.kind = GraphEventKind::PortRemoved;
        event.hasId = true;
        event.id = id;
        ud->graph->postEvent(std::move(event));
    }
}

void jobEvent(void *data, uint64_t count)
{
    Q_UNUSED(count)
    auto *impl = static_cast<Graph::Impl *>(data);
    if (impl == nullptr)
        return;
    for (;;) {
        std::function<void()> job;
        {
            std::lock_guard<std::mutex> lock(impl->jobMutex);
            if (impl->jobs.empty())
                break;
            job = std::move(impl->jobs.front());
            impl->jobs.pop_front();
        }
        if (job)
            job();
    }
    bool destroyNow = false;
    {
        std::lock_guard<std::mutex> lock(impl->jobMutex);
        destroyNow = impl->stopRequested && !impl->contextDestroyed && impl->context != nullptr;
        if (destroyNow)
            impl->contextDestroyed = true;
    }
    if (destroyNow) {
        for (void *proxy : impl->createdLinkProxies)
            pw_proxy_destroy(reinterpret_cast<pw_proxy *>(proxy));
        impl->createdLinkProxies.clear();
        pw_context_destroy(impl->context);
        impl->context = nullptr;
        impl->core = nullptr;
        impl->registry = nullptr;
        {
            std::lock_guard<std::mutex> lock(impl->jobMutex);
            impl->jobs.clear();
        }
        impl->jobCv.notify_all();
    }
}
void cancelPendingProxy(Graph::Impl *impl, const Graph::Impl::PendingLink &entry)
{
    if (entry.proxy == nullptr)
        return;
    impl->createdLinkProxies.removeAll(entry.proxy);
    pw_proxy_destroy(reinterpret_cast<pw_proxy *>(entry.proxy));
}

void recountLoopbackLinks(Graph::Impl *impl)
{
    impl->loopbackOwnedCount.store(impl->ownedLinks.value(QStringLiteral("loopback")).size(),
                                   std::memory_order_release);
    int pending = 0;
    for (const Graph::Impl::PendingLink &entry : impl->pendingLinks) {
        if (entry.owner == QLatin1String("loopback"))
            ++pending;
    }
    impl->loopbackPendingCount.store(pending, std::memory_order_release);
}

void adoptPendingLinks(Graph::Impl *impl)
{
    // Called on the PipeWire thread after link info lands: match pending
    // creations to live links by port pair and record ownership.
    for (auto it = impl->pendingLinks.begin(); it != impl->pendingLinks.end();) {
        bool matched = false;
        for (auto linkIt = impl->links.begin(); linkIt != impl->links.end(); ++linkIt) {
            Graph::Impl::Link &link = linkIt.value();
            if (link.outPort != it->outPort || link.inPort != it->inPort)
                continue;
            if (!link.owner.isEmpty() && link.owner != it->owner)
                continue;
            link.owner = it->owner;
            const QString ref = refOf(impl, link.id);
            if (!ref.isEmpty() && !impl->ownedLinks[it->owner].contains(ref))
                impl->ownedLinks[it->owner].append(ref);
            matched = true;
            break;
        }
        if (matched)
            it = impl->pendingLinks.erase(it);
        else
            ++it;
    }
    recountLoopbackLinks(impl);
}

} // namespace

// --- Graph lifecycle ---

Graph::Graph(QObject *parent)
    : QObject(parent)
    , _impl(new Impl)
{
    int fds[2];
    if (::pipe2(fds, O_CLOEXEC | O_NONBLOCK) == 0) {
        _wakeRead = fds[0];
        _wakeWrite = fds[1];
        _wakeNotifier = new QSocketNotifier(_wakeRead, QSocketNotifier::Read, this);
        connect(_wakeNotifier, &QSocketNotifier::activated, this, [this](QSocketDescriptor) {
            char buf[256];
            while (::read(_wakeRead, buf, sizeof(buf)) > 0) {
            }
            drainEvents();
        });
    }
}

Graph::~Graph()
{
    stop();
    if (_wakeRead >= 0)
        ::close(_wakeRead);
    if (_wakeWrite >= 0)
        ::close(_wakeWrite);
    delete _impl;
}

bool Graph::start(QString &error)
{
    if (_running)
        return true;
    static int argc = 1;
    static char appName[] = "vb-app-audio-settings";
    static char *argv[] = {appName, nullptr};
    static char **argvPtr = argv;
    pw_init(&argc, &argvPtr);

    Impl *impl = _impl;
    impl->loop = pw_thread_loop_new("vb-app-audio-settings", nullptr);
    if (impl->loop == nullptr) {
        error = QStringLiteral("could not create the PipeWire thread loop");
        return false;
    }
    impl->context = pw_context_new(pw_thread_loop_get_loop(impl->loop), pw_properties_new(nullptr, nullptr), 0);
    if (impl->context == nullptr) {
        error = QStringLiteral("could not create the PipeWire context");
        pw_thread_loop_destroy(impl->loop);
        impl->loop = nullptr;
        return false;
    }
    if (pw_thread_loop_start(impl->loop) != 0) {
        error = QStringLiteral("could not start the PipeWire thread loop");
        pw_context_destroy(impl->context);
        impl->context = nullptr;
        pw_thread_loop_destroy(impl->loop);
        impl->loop = nullptr;
        return false;
    }
    impl->jobSource = spa_loop_utils_add_event(pw_thread_loop_get_loop(impl->loop)->utils, jobEvent, impl);
    if (impl->jobSource == nullptr) {
        error = QStringLiteral("could not create the PipeWire job source");
        pw_context_destroy(impl->context);
        impl->context = nullptr;
        pw_thread_loop_destroy(impl->loop);
        impl->loop = nullptr;
        return false;
    }
    _running = true;
    impl->stopping.store(false);

    auto *coreData = new ListenerData{impl, this, PW_ID_CORE};
    pw_thread_loop_lock(impl->loop);
    impl->core = pw_context_connect(impl->context, nullptr, 0);
    if (impl->core == nullptr) {
        pw_thread_loop_unlock(impl->loop);
        GraphEvent event;
        event.kind = GraphEventKind::State;
        event.state = QStringLiteral("disconnected");
        event.message = QStringLiteral("PipeWire is unavailable");
        postEvent(std::move(event));
        return true;
    }
    static const pw_core_events coreEvents{PW_VERSION_CORE_EVENTS, onCoreInfo, onCoreDone, nullptr, onCoreError, nullptr, nullptr, nullptr, nullptr};
    pw_core_add_listener(impl->core, &impl->coreHook, &coreEvents, coreData);
    impl->registry = pw_core_get_registry(impl->core, PW_VERSION_REGISTRY, sizeof(ListenerData));
    if (impl->registry != nullptr) {
        auto *regData = new ListenerData{impl, this, 0};
        static const pw_registry_events registryEvents{PW_VERSION_REGISTRY_EVENTS, onRegistryGlobal, onRegistryGlobalRemove};
        pw_registry_add_listener(impl->registry, &impl->registryHook, &registryEvents, regData);
    }
    impl->syncSeq = pw_core_sync(impl->core, PW_ID_CORE, 0);
    pw_thread_loop_unlock(impl->loop);
    return true;
}


void Graph::stop()
{
    if (!_running)
        return;
    _running = false;
    _ready.store(false);
    Impl *impl = _impl;
    impl->stopping.store(true);
    pw_thread_loop *loop = impl->loop;
    if (loop != nullptr) {
        {
            std::lock_guard<std::mutex> lock(impl->jobMutex);
            impl->stopRequested = true;
        }
        spa_loop_utils_signal_event(pw_thread_loop_get_loop(loop)->utils, impl->jobSource);
        {
            std::unique_lock<std::mutex> lock(impl->jobMutex);
            impl->jobCv.wait_for(lock, std::chrono::seconds(2), [impl] { return impl->contextDestroyed; });
        }
        pw_thread_loop_stop(loop);
        if (impl->jobSource != nullptr) {
            spa_loop_utils_destroy_source(pw_thread_loop_get_loop(loop)->utils, impl->jobSource);
            impl->jobSource = nullptr;
        }
        pw_thread_loop_destroy(loop);
    }
    impl->loop = nullptr;
    impl->stopping.store(false);
    {
        std::lock_guard<std::mutex> lock(impl->jobMutex);
        impl->stopRequested = false;
        impl->contextDestroyed = false;
        impl->jobs.clear();
    }
    impl->nodes.clear();
    impl->devices.clear();
    impl->ports.clear();
    impl->links.clear();
    impl->clients.clear();
    impl->metadatas.clear();
    impl->serials.clear();
    impl->pendingLinks.clear();
    impl->ownedLinks.clear();
    impl->loopbackOwnedCount.store(0, std::memory_order_release);
    impl->loopbackPendingCount.store(0, std::memory_order_release);
    impl->streamTargets.clear();
    impl->syncDone = false;
    impl->enumSyncPosted = false;
    impl->teardownSyncSeq.store(-1, std::memory_order_release);
    impl->teardownSyncDone.store(false, std::memory_order_release);
    impl->teardownSyncFailed.store(false, std::memory_order_release);
    impl->dead = false;
}

bool Graph::syncAndWait(int timeoutMs)
{
    Impl *impl = _impl;
    if (!_running || impl == nullptr || _wakeRead < 0)
        return false;
    impl->teardownSyncDone.store(false, std::memory_order_release);
    impl->teardownSyncFailed.store(false, std::memory_order_release);
    impl->teardownSyncSeq.store(-1, std::memory_order_release);
    // Queued behind any earlier job (for example a link disconnect), so the
    // sync reply also orders the server's handling of that job.
    submit([this, impl] {
        if (impl->core == nullptr) {
            impl->teardownSyncFailed.store(true, std::memory_order_release);
            wake();
            return;
        }
        const int seq = pw_core_sync(impl->core, PW_ID_CORE, 0);
        if (seq < 0) {
            impl->teardownSyncFailed.store(true, std::memory_order_release);
            wake();
            return;
        }
        impl->teardownSyncSeq.store(seq, std::memory_order_release);
    });
    const auto deadline = std::chrono::steady_clock::now()
        + std::chrono::milliseconds(timeoutMs > 0 ? timeoutMs : 0);
    for (;;) {
        if (impl->teardownSyncDone.load(std::memory_order_acquire)) {
            impl->teardownSyncSeq.store(-1, std::memory_order_release);
            return true;
        }
        if (impl->teardownSyncFailed.load(std::memory_order_acquire))
            break;
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline)
            break;
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        const int waitMs = remaining > 0 ? int(remaining) : 1;
        pollfd fd{_wakeRead, POLLIN, 0};
        const int rc = ::poll(&fd, 1, waitMs);
        if (rc > 0 && (fd.revents & POLLIN)) {
            char buf[256];
            while (::read(_wakeRead, buf, sizeof(buf)) > 0) {
            }
        } else if (rc < 0 && errno != EINTR) {
            break;
        }
    }
    impl->teardownSyncSeq.store(-1, std::memory_order_release);
    return false;
}

void Graph::wake()
{
    if (_wakeWrite >= 0) {
        const char byte = 1;
        const ssize_t ignored = ::write(_wakeWrite, &byte, 1);
        Q_UNUSED(ignored)
    }
}

void Graph::postEvent(GraphEvent event)
{
    {
        std::lock_guard<std::mutex> lock(_queueMutex);
        Queued queued;
        queued.hasEvent = true;
        queued.event = std::move(event);
        _queue.push_back(std::move(queued));
    }
    wake();
}

void Graph::postDone(Done done, bool ok, QString code, QString message, QJsonObject result)
{
    if (!done)
        return;
    {
        std::lock_guard<std::mutex> lock(_queueMutex);
        Queued queued;
        queued.hasDone = true;
        queued.done = std::move(done);
        queued.ok = ok;
        queued.code = std::move(code);
        queued.message = std::move(message);
        queued.result = std::move(result);
        _queue.push_back(std::move(queued));
    }
    wake();
}

void Graph::drainEvents()
{
    std::deque<Queued> items;
    {
        std::lock_guard<std::mutex> lock(_queueMutex);
        items.swap(_queue);
    }
        for (Queued &item : items) {
        if (item.hasEvent) {
            if (item.event.kind == GraphEventKind::Snapshot)
                _ready.store(true);
            if (item.event.kind == GraphEventKind::State
                && item.event.state == QLatin1String("disconnected"))
                _ready.store(false);

            if (_sink)
                _sink(item.event);
        }

        if (item.hasDone && item.done)
            item.done(item.ok, item.code, item.message, item.result);
    }
}

void Graph::submit(std::function<void()> job)
{
    Impl *impl = _impl;
    if (impl->jobSource == nullptr) {
        // Before the loop thread exists (startup only): run inline.
        job();
        return;
    }
    {
        std::lock_guard<std::mutex> lock(impl->jobMutex);
        if (impl->contextDestroyed) {
            // Teardown already ran on the PipeWire thread; dropping the job
            // is safer than running it against a destroyed context.
            return;
        }
        impl->jobs.push_back(std::move(job));
    }
    spa_loop_utils_signal_event(pw_thread_loop_get_loop(impl->loop)->utils, impl->jobSource);
}

// --- operations ---

namespace {

Graph::Impl::Node *resolveNode(Graph::Impl *impl, const QString &ref)
{
    quint32 id = 0;
    quint64 serial = 0;
    if (!parseRef(impl, ref, id, serial))
        return nullptr;
    auto it = impl->nodes.find(id);
    return it == impl->nodes.end() ? nullptr : &it.value();
}

Graph::Impl::Device *resolveDevice(Graph::Impl *impl, const QString &ref)
{
    quint32 id = 0;
    quint64 serial = 0;
    if (!parseRef(impl, ref, id, serial))
        return nullptr;
    auto it = impl->devices.find(id);
    if (it != impl->devices.end())
        return &it.value();
    // Accept a node ref: follow its device.id property.
    auto nodeIt = impl->nodes.find(id);
    if (nodeIt == impl->nodes.end())
        return nullptr;
    bool ok = false;
    const quint32 deviceId = nodeIt.value().props.value(QStringLiteral("device.id")).toUInt(&ok);
    if (!ok)
        return nullptr;
    auto devIt = impl->devices.find(deviceId);
    return devIt == impl->devices.end() ? nullptr : &devIt.value();
}

pw_metadata *findMetadata(Graph::Impl *impl, const QString &name)
{
    for (auto it = impl->metadatas.begin(); it != impl->metadatas.end(); ++it) {
        if (it.value().name == name && it.value().proxy)
            return it.value().proxy;
    }
    return nullptr;
}

// Current value of one metadata property as observed from property
// events (empty when never observed). Rewriting a value the metadata
// already holds is not free: WirePlumber's smart-filter policy
// re-evaluates the filter device on every write, recreating its
// session item — and its mpris-pause hook then pauses every player
// linked through the filter (the "launching Audio Settings pauses
// playback" bug). Writers below compare before writing.
QString metadataProp(Graph::Impl *impl, const QString &name, quint32 subject, const char *key)
{
    for (auto it = impl->metadatas.begin(); it != impl->metadatas.end(); ++it) {
        if (it.value().name == name)
            return it.value().bySubjectKey.value(QStringLiteral("%1:%2").arg(subject).arg(key));
    }
    return {};
}

bool filterTargetMatches(const QString &current, const QString &targetName)
{
    const int first = current.indexOf(QLatin1Char('"'));
    const int last = current.lastIndexOf(QLatin1Char('"'));
    if (first >= 0 && last > first)
        return current.mid(first + 1, last - first - 1) == targetName;
    return current.trimmed() == targetName;
}

bool filterDisabledMatches(const QString &current, bool disabled)
{
    QString value = current.trimmed();
    if (value.size() >= 2 && value.startsWith(QLatin1Char('"')) && value.endsWith(QLatin1Char('"')))
        value = value.mid(1, value.size() - 2);
    return value == QLatin1String(disabled ? "true" : "false");
}

void destroyLinkByRef(Graph::Impl *impl, const QString &ref)
{
    quint32 id = 0;
    quint64 serial = 0;
    if (!parseRef(impl, ref, id, serial))
        return;
    if (impl->registry)
        pw_registry_destroy(impl->registry, id);
}

struct PortCandidate {
    PortRef ref;
};

QVector<PortRef> portsOf(Graph::Impl *impl, quint32 nodeId, bool output, const QString &prefix)
{
    QVector<PortRef> out;
    for (auto it = impl->ports.constBegin(); it != impl->ports.constEnd(); ++it) {
        const Graph::Impl::Port &port = it.value();
        if (port.nodeId != nodeId)
            continue;
        const bool isOutput = port.direction == SPA_DIRECTION_OUTPUT;
        if (isOutput != output)
            continue;
        const QString name = port.props.value(QStringLiteral("port.name"));
        if (!prefix.isEmpty() && !name.startsWith(prefix))
            continue;
        PortRef ref;
        ref.nodeId = nodeId;
        ref.portId = port.id;
        ref.nodeName = impl->nodes.value(nodeId).props.value(QStringLiteral("node.name"));
        ref.portName = name;
        ref.channel = port.props.value(QStringLiteral("audio.channel"));
        out.append(ref);
    }
    std::sort(out.begin(), out.end(), [](const PortRef &a, const PortRef &b) { return a.portName < b.portName; });
    return out;
}

bool createLink(Graph::Impl *impl, const PortRef &out, const PortRef &in, const QString &owner, QString &error)
{
    if (impl->core == nullptr) {
        error = QStringLiteral("not connected");
        return false;
    }
    pw_properties *props = pw_properties_new(PW_KEY_LINK_OUTPUT_NODE, QString::number(out.nodeId).toUtf8().constData(),
                                             PW_KEY_LINK_OUTPUT_PORT, QString::number(out.portId).toUtf8().constData(),
                                             PW_KEY_LINK_INPUT_NODE, QString::number(in.nodeId).toUtf8().constData(),
                                             PW_KEY_LINK_INPUT_PORT, QString::number(in.portId).toUtf8().constData(),
                                             PW_KEY_OBJECT_LINGER, "true", nullptr);
    void *proxy = pw_core_create_object(impl->core, "link-factory", PW_TYPE_INTERFACE_Link, PW_VERSION_LINK,
                                        &props->dict, 0);
    pw_properties_free(props);
    if (proxy == nullptr) {
        error = QStringLiteral("PipeWire refused the link");
        return false;
    }
    // Keep the creation proxy alive until stop: destroying it here would
    // cancel the very object it just created. The link global itself is
    // bound and owned through the registry like every other link.
    impl->createdLinkProxies.append(proxy);
    impl->pendingLinks.push_back({owner, out.portId, in.portId, proxy});
    recountLoopbackLinks(impl);
    return true;
}

void disconnectOwnedLinks(Graph::Impl *impl, const QString &owner)
{
    const QVector<QString> refs = impl->ownedLinks.value(owner);
    for (const QString &ref : refs) {
        // A link another owner has since adopted is no longer ours to cut.
        quint32 id = 0;
        quint64 serial = 0;
        if (parseRef(impl, ref, id, serial)) {
            auto it = impl->links.constFind(id);
            if (it != impl->links.constEnd() && !it.value().owner.isEmpty()
                && it.value().owner != owner)
                continue;
        }
        destroyLinkByRef(impl, ref);
    }
    impl->ownedLinks.remove(owner);
    // Cancel any still-pending creations for this owner so they cannot
    // materialize as orphan links after the owner is disabled.
    QVector<Graph::Impl::PendingLink> kept;
    for (const auto &pending : impl->pendingLinks) {
        if (pending.owner == owner) {
            cancelPendingProxy(impl, pending);
            continue;
        }
        kept.append(pending);
    }
    impl->pendingLinks = kept;
    recountLoopbackLinks(impl);
}

} // namespace

void Graph::setVolume(const VolumeRequest &request, Done done)
{
    submit([this, request, done] {
        Impl *impl = _impl;
        Impl::Node *node = resolveNode(impl, request.ref);
        if (node == nullptr || node->proxy == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The node is no longer available."));
            return;
        }
        char buffer[8192];
        spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
        spa_pod_frame frame;
        spa_pod_builder_push_object(&builder, &frame, SPA_TYPE_OBJECT_Props, SPA_PARAM_Props);
        if (request.hasChannels) {
            // channelVolumes are the single effective level; keep the legacy
            // global gain at unity so it cannot multiply the level again.
            spa_pod_builder_prop(&builder, SPA_PROP_volume, 0);
            spa_pod_builder_float(&builder, 1.0f);
            spa_pod_builder_prop(&builder, SPA_PROP_channelVolumes, 0);
            float values[64];
            const int n = std::min<int>(int(request.channels.size()), 64);
            for (int i = 0; i < n; ++i)
                values[i] = float(request.channels[i]);
            spa_pod_builder_array(&builder, sizeof(float), SPA_TYPE_Float, n, values);
        } else if (request.hasVolume) {
            spa_pod_builder_prop(&builder, SPA_PROP_volume, 0);
            spa_pod_builder_float(&builder, float(request.volume));
        }
        if (request.hasMuted) {
            // Set both: older PipeWire reads mute, while PipeWire 1.6 applies
            // the effective mute through softMute (wpctl writes both).
            spa_pod_builder_prop(&builder, SPA_PROP_mute, 0);
            spa_pod_builder_bool(&builder, request.muted);
            spa_pod_builder_prop(&builder, SPA_PROP_softMute, 0);
            spa_pod_builder_bool(&builder, request.muted);
        }
        spa_pod_builder_pop(&builder, &frame);
        const int result = pw_node_set_param(node->proxy, SPA_PARAM_Props, 0, reinterpret_cast<spa_pod *>(buffer));
        if (result < 0) {
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the volume change."));
            return;
        }
        // A hardware device's real mute lives on its active route (route.hw-mute).
        // Node props alone mute only the software side, so also write the route
        // mute on the parent device, as wpctl does.
        if (request.hasMuted) {
            const QString deviceIdText = node->props.value(QStringLiteral("device.id"));
            bool deviceIdOk = false;
            const quint32 deviceId = deviceIdText.toUInt(&deviceIdOk);
            auto deviceIt = deviceIdOk ? impl->devices.find(deviceId) : impl->devices.end();
            if (deviceIt != impl->devices.end() && deviceIt.value().proxy != nullptr) {
                const QString mediaClass = node->props.value(QStringLiteral("media.class"));
                const int direction = mediaClass.startsWith(QLatin1String("Audio/Source"))
                    ? SPA_DIRECTION_INPUT
                    : (mediaClass.startsWith(QLatin1String("Audio/Sink")) ? SPA_DIRECTION_OUTPUT : -1);
                const Graph::Impl::Route *route = nullptr;
                if (direction >= 0) {
                    for (const auto &candidate : deviceIt.value().currentRoutes) {
                        if (candidate.direction == direction) {
                            route = &candidate;
                            break;
                        }
                    }
                }
                if (route != nullptr) {
                    char routeBuffer[1024];
                    spa_pod_builder routeBuilder = SPA_POD_BUILDER_INIT(routeBuffer, sizeof(routeBuffer));
                    spa_pod_frame routeFrame;
                    spa_pod_frame propsFrame;
                    spa_pod_builder_push_object(&routeBuilder, &routeFrame,
                                                SPA_TYPE_OBJECT_ParamRoute, SPA_PARAM_Route);
                    spa_pod_builder_prop(&routeBuilder, SPA_PARAM_ROUTE_index, 0);
                    spa_pod_builder_int(&routeBuilder, route->index);
                    spa_pod_builder_prop(&routeBuilder, SPA_PARAM_ROUTE_direction, 0);
                    spa_pod_builder_id(&routeBuilder, uint32_t(route->direction));
                    spa_pod_builder_prop(&routeBuilder, SPA_PARAM_ROUTE_device, 0);
                    spa_pod_builder_int(&routeBuilder, route->device);
                    spa_pod_builder_prop(&routeBuilder, SPA_PARAM_ROUTE_props, 0);
                    spa_pod_builder_push_object(&routeBuilder, &propsFrame,
                                                SPA_TYPE_OBJECT_Props, SPA_PARAM_Route);
                    spa_pod_builder_prop(&routeBuilder, SPA_PROP_mute, 0);
                    spa_pod_builder_bool(&routeBuilder, request.muted);
                    spa_pod_builder_pop(&routeBuilder, &propsFrame);
                    spa_pod_builder_pop(&routeBuilder, &routeFrame);
                    pw_device_set_param(deviceIt.value().proxy, SPA_PARAM_Route, 0,
                                        reinterpret_cast<spa_pod *>(routeBuffer));
                }
            }
        }
        postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::setDefault(const QString &ref, bool isSink, Done done)
{
    submit([this, ref, isSink, done] {
        Impl *impl = _impl;
        Impl::Node *node = resolveNode(impl, ref);
        if (node == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The device is no longer available."));
            return;
        }
        pw_metadata *metadata = findMetadata(impl, QStringLiteral("default"));
        if (metadata == nullptr) {
            postDone(done, false, QStringLiteral("unavailable"), QStringLiteral("No default-device metadata is available."));
            return;
        }
        const QString name = node->props.value(QStringLiteral("node.name"));
        // WirePlumber's configured default is a JSON string naming the node.
        const QByteArray quoted = QJsonDocument(QJsonArray{name}).toJson(QJsonDocument::Compact);
        const QString jsonValue = QString::fromUtf8(quoted.mid(1, quoted.size() - 2));
        const char *key = isSink ? "default.configured.audio.sink" : "default.configured.audio.source";
        const int result = pw_metadata_set_property(metadata, 0, key, "Spa:String:JSON", jsonValue.toUtf8().constData());
        if (result < 0)
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the default change."));
        else
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::routeStream(const QString &streamRef, const QString &deviceRef, bool capture, Done done)
{
    Q_UNUSED(capture)
    submit([this, streamRef, deviceRef, done] {
        Impl *impl = _impl;
        Impl::Node *stream = resolveNode(impl, streamRef);
        Impl::Node *device = resolveNode(impl, deviceRef);
        if (stream == nullptr || device == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The stream or device is no longer available."));
            return;
        }
        pw_metadata *metadata = findMetadata(impl, QStringLiteral("default"));
        if (metadata == nullptr) {
            postDone(done, false, QStringLiteral("unavailable"), QStringLiteral("Routing metadata is unavailable."));
            return;
        }
        const QByteArray value = QString::number(device->id).toUtf8();
        const int result = pw_metadata_set_property(metadata, stream->id, "target.object", "Spa:Int", value.constData());
        if (result != 0)
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the route."));
        else {
            impl->streamTargets.insert(stream->id, device->id);
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
        }
    });
}

void Graph::setProfile(const QString &deviceRef, int profileIndex, Done done)
{
    submit([this, deviceRef, profileIndex, done] {
        Impl *impl = _impl;
        Impl::Device *device = resolveDevice(impl, deviceRef);
        if (device == nullptr || device->proxy == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The device is no longer available."));
            return;
        }
        bool known = device->profiles.isEmpty();
        for (const auto &p : device->profiles) {
            if (p.index == profileIndex)
                known = true;
        }
        if (!known) {
            postDone(done, false, QStringLiteral("invalid-argument"), QStringLiteral("No such profile on this device."));
            return;
        }
        char buffer[4096];
        spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
        spa_pod_frame frame;
        spa_pod_builder_push_object(&builder, &frame, SPA_TYPE_OBJECT_ParamProfile, SPA_PARAM_Profile);
        spa_pod_builder_prop(&builder, SPA_PARAM_PROFILE_index, 0);
        spa_pod_builder_int(&builder, profileIndex);
        spa_pod_builder_prop(&builder, SPA_PARAM_PROFILE_save, 0);
        spa_pod_builder_bool(&builder, true);
        spa_pod_builder_pop(&builder, &frame);
        const int result = pw_device_set_param(device->proxy, SPA_PARAM_Profile, 0, reinterpret_cast<spa_pod *>(buffer));
        if (result < 0)
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the profile change."));
        else
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::setRoute(const QString &deviceRef, int routeIndex, int direction, Done done)
{
    submit([this, deviceRef, routeIndex, direction, done] {
        Impl *impl = _impl;
        Impl::Device *device = resolveDevice(impl, deviceRef);
        if (device == nullptr || device->proxy == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The device is no longer available."));
            return;
        }
        char buffer[4096];
        spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
        spa_pod_frame frame;
        spa_pod_builder_push_object(&builder, &frame, SPA_TYPE_OBJECT_ParamRoute, SPA_PARAM_Route);
        spa_pod_builder_prop(&builder, SPA_PARAM_ROUTE_index, 0);
        spa_pod_builder_int(&builder, routeIndex);
        spa_pod_builder_prop(&builder, SPA_PARAM_ROUTE_direction, 0);
        spa_pod_builder_id(&builder, uint32_t(direction));
        spa_pod_builder_prop(&builder, SPA_PARAM_ROUTE_device, 0);
        spa_pod_builder_int(&builder, int(device->id));
        spa_pod_builder_prop(&builder, SPA_PARAM_ROUTE_save, 0);
        spa_pod_builder_bool(&builder, true);
        spa_pod_builder_pop(&builder, &frame);
        const int result = pw_device_set_param(device->proxy, SPA_PARAM_Route, 0, reinterpret_cast<spa_pod *>(buffer));
        if (result < 0)
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the route change."));
        else
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::connectPorts(const QJsonArray &pairs, const QString &owner, Done done)
{
    submit([this, pairs, owner, done] {
        Impl *impl = _impl;
        adoptPendingLinks(impl);
        int created = 0;
        QStringList failures;
        QJsonArray createdRefs;
        for (const QJsonValue &entry : pairs) {
            const QJsonObject pair = entry.toObject();
            quint32 outNode = 0, inNode = 0;
            quint64 s1 = 0, s2 = 0;
            const QString outRef = pair.value(QStringLiteral("outputNodeRef")).toString();
            const QString inRef = pair.value(QStringLiteral("inputNodeRef")).toString();
            if (!parseRef(impl, outRef, outNode, s1) || !parseRef(impl, inRef, inNode, s2)) {
                failures.append(QStringLiteral("a node is no longer available"));
                continue;
            }
            PortRef out;
            out.nodeId = outNode;
            out.portId = uint32_t(pair.value(QStringLiteral("outputPortId")).toDouble());
            PortRef in;
            in.nodeId = inNode;
            in.portId = uint32_t(pair.value(QStringLiteral("inputPortId")).toDouble());
            QString error;
            if (createLink(impl, out, in, owner, error))
                ++created;
            else
                failures.append(error);
        }
        adoptPendingLinks(impl);
        QJsonObject result;
        result.insert(QStringLiteral("created"), created);
        result.insert(QStringLiteral("failed"), failures.size());
        QJsonArray failureArray;
        for (const QString &failure : failures)
            failureArray.append(failure);
        result.insert(QStringLiteral("failures"), failureArray);
        // Partial failure: roll back only links this operation just made.
        if (!failures.isEmpty() && created > 0) {
            // The pending records for this owner from this batch are the
            // last `created` entries whose owner matches; cancel pending
            // creations and destroy any link globals already bound for them.
            QVector<Graph::Impl::PendingLink> keptPending;
            for (const Graph::Impl::PendingLink &entry : impl->pendingLinks) {
                if (entry.owner == owner)
                    cancelPendingProxy(impl, entry);
                else
                    keptPending.append(entry);
            }
            impl->pendingLinks = keptPending;
            recountLoopbackLinks(impl);
            QVector<QString> refs = impl->ownedLinks.value(owner);
            // ownedLinks accumulates across operations for graph-owned sets;
            // rollback here removes only links whose globals are newest is
            // not tracked, so instead destroy links matching the batch pairs
            // that are not part of any earlier confirmed set: conservatively,
            // destroy links created in this batch by port pair.
            Q_UNUSED(refs);
            for (const QJsonValue &entry : pairs) {
                const QJsonObject pair = entry.toObject();
                const quint32 outPort = uint32_t(pair.value(QStringLiteral("outputPortId")).toDouble());
                const quint32 inPort = uint32_t(pair.value(QStringLiteral("inputPortId")).toDouble());
                for (auto linkIt = impl->links.begin(); linkIt != impl->links.end(); ++linkIt) {
                    if (linkIt.value().outPort == outPort && linkIt.value().inPort == inPort
                        && linkIt.value().owner == owner) {
                        destroyLinkByRef(impl, refOf(impl, linkIt.value().id));
                        linkIt.value().owner.clear();
                    }
                }
            }
            result.insert(QStringLiteral("rolledBack"), true);
        }
        postDone(done, failures.isEmpty(), failures.isEmpty() ? QString{} : QStringLiteral("failed"),
                 failures.isEmpty() ? QString{} : failures.join(QStringLiteral("; ")), result);
    });
}

void Graph::disconnectLinks(const QJsonArray &linkRefs, Done done)
{
    submit([this, linkRefs, done] {
        Impl *impl = _impl;
        int removed = 0;
        for (const QJsonValue &entry : linkRefs) {
            const QString ref = entry.isString() ? entry.toString() : entry.toObject().value(QStringLiteral("ref")).toString();
            quint32 id = 0;
            quint64 serial = 0;
            if (!parseRef(impl, ref, id, serial) || !impl->links.contains(id))
                continue;
            destroyLinkByRef(impl, ref);
            ++removed;
        }
        postDone(done, removed > 0, removed > 0 ? QString{} : QStringLiteral("not-found"),
                 removed > 0 ? QString{} : QStringLiteral("No such link."),
                 QJsonObject{{QStringLiteral("removed"), removed}});
    });
}

void Graph::disconnectOwned(const QString &owner, Done done)
{
    submit([this, owner, done] {
        disconnectOwnedLinks(_impl, owner);
        postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::monitorStop(Done done)
{
    disconnectOwned(QStringLiteral("monitor"), std::move(done));
}

void Graph::monitorStart(const QString &deviceRef, const QString &sinkRef, Done done)
{
    submit([this, deviceRef, sinkRef, done] {
        Impl *impl = _impl;
        Impl::Node *device = resolveNode(impl, deviceRef);
        QString sinkName = impl->defaultSinkName;
        Impl::Node *sink = sinkRef.isEmpty() ? nullptr : resolveNode(impl, sinkRef);
        if (sink == nullptr && !sinkRef.isEmpty()) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The output device is no longer available."));
            return;
        }
        if (sink == nullptr) {
            // Effective default sink by name.
            for (auto it = impl->nodes.begin(); it != impl->nodes.end(); ++it) {
                if (it.value().props.value(QStringLiteral("node.name")) == sinkName
                    && it.value().props.value(QStringLiteral("media.class")) == QLatin1String("Audio/Sink")) {
                    sink = &it.value();
                    break;
                }
            }
        }
        if (device == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The input device is no longer available."));
            return;
        }
        if (sink == nullptr) {
            postDone(done, false, QStringLiteral("unavailable"), QStringLiteral("no output device to monitor into"));
            return;
        }
        const QVector<PortRef> outs = portsOf(impl, device->id, true, QStringLiteral("capture_"));
        const QVector<PortRef> ins = portsOf(impl, sink->id, false, QStringLiteral("playback_"));
        if (outs.isEmpty()) {
            postDone(done, false, QStringLiteral("unavailable"),
                     QStringLiteral("%1 has no capture ports to hear it from").arg(device->props.value(QStringLiteral("node.name"))));
            return;
        }
        if (ins.isEmpty()) {
            postDone(done, false, QStringLiteral("unavailable"),
                     QStringLiteral("%1 has no playback ports to play it on").arg(sink->props.value(QStringLiteral("node.name"))));
            return;
        }
        const Pairing pairing = pairPorts(outs, ins);
        if (pairing.pairs.isEmpty()) {
            QStringList reasons;
            for (const PortRefusal &refusal : pairing.refused)
                reasons.append(refusal.reason);
            postDone(done, false, QStringLiteral("unavailable"), reasons.join(QStringLiteral("; ")));
            return;
        }
        adoptPendingLinks(impl);
        disconnectOwnedLinks(impl, QStringLiteral("monitor"));
        int created = 0;
        QStringList failures;
        for (const PortPair &pair : pairing.pairs) {
            // Adopt an identical existing link instead of duplicating it.
            bool existing = false;
            for (auto it = impl->links.constBegin(); it != impl->links.constEnd(); ++it) {
                if (it.value().outPort == pair.output.portId && it.value().inPort == pair.input.portId) {
                    const_cast<Impl::Link &>(it.value()).owner = QStringLiteral("monitor");
                    impl->ownedLinks[QStringLiteral("monitor")].append(refOf(impl, it.value().id));
                    existing = true;
                    break;
                }
            }
            if (existing) {
                ++created;
                continue;
            }
            QString error;
            if (createLink(impl, pair.output, pair.input, QStringLiteral("monitor"), error))
                ++created;
            else
                failures.append(error);
        }
        adoptPendingLinks(impl);
        if (!failures.isEmpty() && created > 0) {
            // Roll back the half route this operation made.
            disconnectOwnedLinks(impl, QStringLiteral("monitor"));
            postDone(done, false, QStringLiteral("failed"), failures.join(QStringLiteral("; ")));
            return;
        }
        impl->monitorDeviceRef = deviceRef;
        QJsonObject result;
        result.insert(QStringLiteral("created"), created);
        result.insert(QStringLiteral("sinkName"), sink->props.value(QStringLiteral("node.name")));
        result.insert(QStringLiteral("deviceRef"), deviceRef);
        postDone(done, failures.isEmpty(), failures.isEmpty() ? QString{} : QStringLiteral("failed"),
                 failures.join(QStringLiteral("; ")), result);
    });
}

void Graph::loopbackSet(bool enabled, Done done)
{
    loopbackSet(enabled, {}, {}, std::move(done));
}

void Graph::loopbackSet(bool enabled, const QString &sourceRef, const QString &sinkRef, Done done)
{
    submit([this, enabled, sourceRef, sinkRef, done] {
        Impl *impl = _impl;
        if (!enabled) {
            impl->loopbackEnabled = false;
            impl->loopbackSourceRef.clear();
            impl->loopbackSinkRef.clear();
            impl->loopbackSourceName.clear();
            impl->loopbackSinkName.clear();
            disconnectOwnedLinks(impl, QStringLiteral("loopback"));
            postDone(done, true, {}, {},
                     QJsonObject{{QStringLiteral("submitted"), true},
                                 {QStringLiteral("ownedLinks"), 0}});
            return;
        }
        auto nodeForRef = [&](const QString &ref, bool wantSource) -> Impl::Node * {
            quint32 id = 0;
            quint64 serial = 0;
            if (!parseRef(impl, ref, id, serial))
                return nullptr;
            auto it = impl->nodes.find(id);
            if (it == impl->nodes.end())
                return nullptr;
            const QString mediaClass = it.value().props.value(QStringLiteral("media.class"));
            if (wantSource) {
                if (!mediaClass.startsWith(QStringLiteral("Audio/Source")))
                    return nullptr;
            } else if (mediaClass != QLatin1String("Audio/Sink")) {
                return nullptr;
            }
            return &it.value();
        };
        Impl::Node *source = nullptr;
        Impl::Node *sink = nullptr;
        if (!sourceRef.isEmpty() || !sinkRef.isEmpty()) {
            if (sourceRef.isEmpty() || sinkRef.isEmpty()) {
                postDone(done, false, QStringLiteral("not-found"),
                         QStringLiteral("The loopback endpoint reference is no longer valid."));
                return;
            }
            source = nodeForRef(sourceRef, true);
            sink = nodeForRef(sinkRef, false);
            if (source == nullptr || sink == nullptr) {
                postDone(done, false, QStringLiteral("not-found"),
                         QStringLiteral("The loopback endpoint reference is no longer valid."));
                return;
            }
        } else {
            // Resolve current defaults by name.
            for (auto it = impl->nodes.begin(); it != impl->nodes.end(); ++it) {
                const QString name = it.value().props.value(QStringLiteral("node.name"));
                if (name == impl->defaultSourceName
                    && it.value().props.value(QStringLiteral("media.class")).startsWith(QStringLiteral("Audio/Source")))
                    source = &it.value();
                if (name == impl->defaultSinkName
                    && it.value().props.value(QStringLiteral("media.class")) == QLatin1String("Audio/Sink"))
                    sink = &it.value();
            }
            if (source == nullptr || sink == nullptr) {
                postDone(done, false, QStringLiteral("unavailable"),
                         QStringLiteral("Default devices are not available for the loopback route."));
                return;
            }
        }
        const QVector<PortRef> outs = portsOf(impl, source->id, true, QStringLiteral("capture_"));
        const QVector<PortRef> ins = portsOf(impl, sink->id, false, QStringLiteral("playback_"));
        const Pairing pairing = pairPorts(outs, ins);
        if (pairing.pairs.isEmpty()) {
            QStringList reasons;
            for (const PortRefusal &refusal : pairing.refused)
                reasons.append(refusal.reason);
            postDone(done, false, QStringLiteral("unavailable"),
                     reasons.isEmpty() ? QStringLiteral("The loopback endpoints have no matching ports.")
                                       : reasons.join(QStringLiteral("; ")));
            return;
        }
        const QString nextSourceRef = refOf(impl, source->id);
        const QString nextSinkRef = refOf(impl, sink->id);
        const QString sourceName = source->props.value(QStringLiteral("node.name"));
        const QString sinkName = sink->props.value(QStringLiteral("node.name"));
        adoptPendingLinks(impl);
        const QVector<QString> oldOwned = impl->ownedLinks.value(QStringLiteral("loopback"));
        QVector<QString> keptOwned;
        QSet<QString> targetKeys;
        QVector<QString> createdKeys;
        int targetLinks = 0;
        int createdLinks = 0;
        QStringList failures;
        for (const PortPair &pair : pairing.pairs) {
            const QString key = QStringLiteral("%1:%2").arg(pair.output.portId).arg(pair.input.portId);
            targetKeys.insert(key);
            bool existing = false;
            for (auto it = impl->links.begin(); it != impl->links.end(); ++it) {
                if (it.value().outPort != pair.output.portId || it.value().inPort != pair.input.portId)
                    continue;
                it.value().owner = QStringLiteral("loopback");
                const QString ref = refOf(impl, it.value().id);
                if (!ref.isEmpty() && !keptOwned.contains(ref))
                    keptOwned.append(ref);
                existing = true;
                break;
            }
            if (existing) {
                ++targetLinks;
                continue;
            }
            bool pending = false;
            for (const Impl::PendingLink &entry : impl->pendingLinks) {
                if (entry.owner == QLatin1String("loopback")
                    && entry.outPort == pair.output.portId && entry.inPort == pair.input.portId) {
                    pending = true;
                    break;
                }
            }
            if (pending) {
                ++targetLinks;
                continue;
            }
            QString error;
            if (createLink(impl, pair.output, pair.input, QStringLiteral("loopback"), error)) {
                ++targetLinks;
                ++createdLinks;
                createdKeys.append(key);
            } else {
                failures.append(error);
            }
        }
        if (!failures.isEmpty()) {
            // Roll back only the links this operation created; prior owned
            // links stay untouched for the next reconcile.
            QVector<Impl::PendingLink> keptPending;
            for (const Impl::PendingLink &entry : impl->pendingLinks) {
                const QString key = QStringLiteral("%1:%2").arg(entry.outPort).arg(entry.inPort);
                if (entry.owner == QLatin1String("loopback") && createdKeys.contains(key)) {
                    cancelPendingProxy(impl, entry);
                    continue;
                }
                keptPending.append(entry);
            }
            impl->pendingLinks = keptPending;
            for (auto it = impl->links.begin(); it != impl->links.end(); ++it) {
                const QString key = QStringLiteral("%1:%2").arg(it.value().outPort).arg(it.value().inPort);
                if (it.value().owner == QLatin1String("loopback") && createdKeys.contains(key)) {
                    const QString ref = refOf(impl, it.value().id);
                    keptOwned.removeAll(ref);
                    destroyLinkByRef(impl, ref);
                }
            }
            if (keptOwned.isEmpty())
                impl->ownedLinks.remove(QStringLiteral("loopback"));
            else
                impl->ownedLinks[QStringLiteral("loopback")] = keptOwned;
            recountLoopbackLinks(impl);
            impl->loopbackEnabled = false;
            postDone(done, false, QStringLiteral("failed"), failures.join(QStringLiteral("; ")),
                     QJsonObject{{QStringLiteral("created"), targetLinks},
                                 {QStringLiteral("ownedLinks"), keptOwned.size()},
                                 {QStringLiteral("sourceRef"), nextSourceRef},
                                 {QStringLiteral("sinkRef"), nextSinkRef},
                                 {QStringLiteral("sourceName"), sourceName},
                                 {QStringLiteral("sinkName"), sinkName}});
            return;
        }
        // Remove only owned loopback links that are no longer targets.
        for (const QString &ref : oldOwned) {
            if (!keptOwned.contains(ref))
                destroyLinkByRef(impl, ref);
        }
        // Cancel pending loopback creations for paths that are no longer targets.
        QVector<Impl::PendingLink> keptPending;
        for (const Impl::PendingLink &entry : impl->pendingLinks) {
            if (entry.owner == QLatin1String("loopback")) {
                const QString key = QStringLiteral("%1:%2").arg(entry.outPort).arg(entry.inPort);
                if (!targetKeys.contains(key)) {
                    cancelPendingProxy(impl, entry);
                    continue;
                }
            }
            keptPending.append(entry);
        }
        impl->pendingLinks = keptPending;
        if (keptOwned.isEmpty())
            impl->ownedLinks.remove(QStringLiteral("loopback"));
        else
            impl->ownedLinks[QStringLiteral("loopback")] = keptOwned;
        adoptPendingLinks(impl);
        impl->loopbackEnabled = true;
        impl->loopbackSourceName = sourceName;
        impl->loopbackSinkName = sinkName;
        impl->loopbackSourceRef = nextSourceRef;
        impl->loopbackSinkRef = nextSinkRef;
        postDone(done, true, {}, {},
                 QJsonObject{{QStringLiteral("submitted"), true},
                             {QStringLiteral("created"), targetLinks},
                             {QStringLiteral("newLinks"), createdLinks},
                             {QStringLiteral("ownedLinks"), impl->ownedLinks.value(QStringLiteral("loopback")).size()},
                             {QStringLiteral("sourceRef"), nextSourceRef},
                             {QStringLiteral("sinkRef"), nextSinkRef},
                             {QStringLiteral("sourceName"), sourceName},
                             {QStringLiteral("sinkName"), sinkName}});
    });
}

void Graph::moveAppStreams(const QString &deviceRef, Done done)
{
    submit([this, deviceRef, done] {
        Impl *impl = _impl;
        Impl::Node *device = resolveNode(impl, deviceRef);
        if (device == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The output device is no longer available."));
            return;
        }
        pw_metadata *metadata = findMetadata(impl, QStringLiteral("default"));
        if (metadata == nullptr) {
            postDone(done, false, QStringLiteral("unavailable"), QStringLiteral("Routing metadata is unavailable."));
            return;
        }
        const QByteArray value = QString::number(device->id).toUtf8();
        int moved = 0;
        for (auto it = impl->nodes.begin(); it != impl->nodes.end(); ++it) {
            Impl::Node &node = it.value();
            if (node.props.value(QStringLiteral("media.class")) != QLatin1String("Stream/Output/Audio"))
                continue;
            if (node.props.value(QStringLiteral("node.name")) == QLatin1String("vibranium_eq_output"))
                continue;
            // A server-side stream has no application to attribute; moving
            // it is the session manager's business, as it was when the pass
            // read Pulse client fields.
            if (node.props.value(QStringLiteral("application.name")).isEmpty())
                continue;
            if (pw_metadata_set_property(metadata, node.id, "target.object", "Spa:Int", value.constData()) == 0) {
                impl->streamTargets.insert(node.id, device->id);
                ++moved;
            }
        }
        postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("moved"), moved}});
    });
}

void Graph::setFilterControls(const QString &nodeRef, const QHash<QString, double> &controls, Done done)
{
    submit([this, nodeRef, controls, done] {
        Impl *impl = _impl;
        Impl::Node *node = resolveNode(impl, nodeRef);
        if (node == nullptr || node->proxy == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The filter node is no longer available."));
            return;
        }
        char buffer[16384];
        spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
        spa_pod_frame frame;
        spa_pod_frame structFrame;
        // filter-chain controls ride SPA_PROP_params: a Struct of flat
        // (String name, Float value) pairs inside the Props object. This is
        // the shape pw-cli builds for `{ params = [... ] }`.
        spa_pod_builder_push_object(&builder, &frame, SPA_TYPE_OBJECT_Props, SPA_PARAM_Props);
        spa_pod_builder_prop(&builder, SPA_PROP_params, 0);
        spa_pod_builder_push_struct(&builder, &structFrame);
        for (auto it = controls.constBegin(); it != controls.constEnd(); ++it) {
            spa_pod_builder_string(&builder, it.key().toUtf8().constData());
            spa_pod_builder_float(&builder, float(it.value()));
        }
        spa_pod_builder_pop(&builder, &structFrame);
        spa_pod_builder_pop(&builder, &frame);
        const int result = pw_node_set_param(node->proxy, SPA_PARAM_Props, 0, reinterpret_cast<spa_pod *>(buffer));
        if (result < 0)
            postDone(done, false, QStringLiteral("failed"), QStringLiteral("PipeWire refused the filter parameters."));
        else
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), true}});
    });
}

void Graph::setFilterDisabled(const QString &nodeRef, bool disabled, Done done)
{
    submit([this, nodeRef, disabled, done] {
        Impl *impl = _impl;
        Impl::Node *node = resolveNode(impl, nodeRef);
        pw_metadata *metadata = resolveNode(impl, nodeRef) ? findMetadata(impl, QStringLiteral("filters")) : nullptr;
        if (node == nullptr || metadata == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The filter node or its metadata is unavailable."));
            return;
        }
        // Unchanged values are not rewritten (see metadataProp): the
        // write itself churns the filter device in WirePlumber.
        if (filterDisabledMatches(metadataProp(impl, QStringLiteral("filters"), node->id,
                                               "filter.smart.disabled"),
                                  disabled)) {
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), false},
                                                      {QStringLiteral("skipped"), true}});
            return;
        }
        // The shell has always written this as a JSON boolean string, which
        // is the spelling WirePlumber's smart-filter policy parses.
        const int result = pw_metadata_set_property(metadata, node->id, "filter.smart.disabled",
                                                    "Spa:String:JSON", disabled ? "true" : "false");
        postDone(done, result >= 0, result >= 0 ? QString{} : QStringLiteral("failed"),
                 result >= 0 ? QString{} : QStringLiteral("PipeWire refused the filter power change."));
    });
}

void Graph::setFilterTarget(const QString &nodeRef, const QString &targetName, Done done)
{
    submit([this, nodeRef, targetName, done] {
        Impl *impl = _impl;
        Impl::Node *node = resolveNode(impl, nodeRef);
        pw_metadata *metadata = node ? findMetadata(impl, QStringLiteral("filters")) : nullptr;
        if (node == nullptr || metadata == nullptr) {
            postDone(done, false, QStringLiteral("not-found"), QStringLiteral("The filter node or its metadata is unavailable."));
            return;
        }
        // Unchanged values are not rewritten (see metadataProp).
        if (filterTargetMatches(metadataProp(impl, QStringLiteral("filters"), node->id,
                                             "filter.smart.target"),
                                targetName)) {
            postDone(done, true, {}, {}, QJsonObject{{QStringLiteral("submitted"), false},
                                                      {QStringLiteral("skipped"), true}});
            return;
        }
        // The exact spelling the shell has always written through
        // pw-metadata: a spa-dict text naming the target node.
        const QString json = QStringLiteral("{ node.name = \"%1\" }").arg(targetName);
        const int result = pw_metadata_set_property(metadata, node->id, "filter.smart.target", "Spa:String:JSON", json.toUtf8().constData());
        postDone(done, result >= 0, result >= 0 ? QString{} : QStringLiteral("failed"),
                 result >= 0 ? QString{} : QStringLiteral("PipeWire refused the filter target change."));
    });
}

// --- Qt-thread queries ---

bool Graph::findFilterNode(QString &refOut, QString &nodeIdOut, bool &hasLimiter, bool &hasPreamp,
                           bool &infoReady)
{
    hasLimiter = false;
    hasPreamp = false;
    infoReady = false;
    std::lock_guard<std::mutex> lock(_impl->mutex);
    for (auto it = _impl->nodes.constBegin(); it != _impl->nodes.constEnd(); ++it) {
        const Impl::Node &node = it.value();
        if (node.props.value(QStringLiteral("node.name")) != QLatin1String("vibranium_eq"))
            continue;
        const QString mediaClass = node.props.value(QStringLiteral("media.class"));
        if (mediaClass.contains(QStringLiteral("Stream")))
            continue;
        refOut = refOf(_impl, node.id);
        nodeIdOut = QString::number(node.id);
        // The limiter/preamp markers ride node *info* props, not the
        // registry-global props this node was created from: until an
        // info event merged them, their absence proves nothing.
        infoReady = node.infoSeen;
        hasLimiter = node.props.value(QStringLiteral("filter.smart.limiter")) == QLatin1String("true");
        hasPreamp = node.props.value(QStringLiteral("filter.smart.preamp")) == QLatin1String("true");
        return true;
    }
    return false;
}

bool Graph::nodePresent(const QString &name) const
{
    std::lock_guard<std::mutex> lock(_impl->mutex);
    for (auto it = _impl->nodes.constBegin(); it != _impl->nodes.constEnd(); ++it) {
        if (it.value().props.value(QStringLiteral("node.name")) == name)
            return true;
    }
    return false;
}

QString Graph::defaultSinkName() const
{
    std::lock_guard<std::mutex> lock(_impl->mutex);
    return _impl->defaultSinkName;
}

QString Graph::defaultSourceName() const
{
    std::lock_guard<std::mutex> lock(_impl->mutex);
    return _impl->defaultSourceName;
}

QString Graph::refForNodeId(quint32 id) const
{
    std::lock_guard<std::mutex> lock(_impl->mutex);
    return refOf(_impl, id);
}

int Graph::ownedLinkCount(const QString &owner) const
{
    if (owner == QLatin1String("loopback"))
        return _impl->loopbackOwnedCount.load(std::memory_order_acquire);
    std::lock_guard<std::mutex> lock(_impl->mutex);
    return _impl->ownedLinks.value(owner).size();
}

int Graph::loopbackPendingCount() const
{
    return _impl->loopbackPendingCount.load(std::memory_order_acquire);
}

} // namespace vb::audio
