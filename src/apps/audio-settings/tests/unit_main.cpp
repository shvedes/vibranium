// Native behavioural tests for the audio-settings backend cores: port
// pairing (the conservative rule the graph/monitor writes depend on) and
// the equalizer ladder/preset semantics ported from EqualizerModel.js.

#include "backendjs.h"
#include "backendtypes.h"
#include "equalizer.h"
#include "pairing.h"

#include <QCoreApplication>
#include <QJSEngine>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>

#include <cmath>
#include <cstdio>

using namespace vb::audio;
using namespace vb::audio::equalizer;

static int failures = 0;
static int checks = 0;

#define CHECK(cond, msg)                                                                                              \
    do {                                                                                                              \
        ++checks;                                                                                                     \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, msg);                                                 \
        }                                                                                                             \
    } while (0)

static PortRef port(quint32 node, quint32 id, const QString &name, const QString &channel = {})
{
    PortRef ref;
    ref.nodeId = node;
    ref.portId = id;
    ref.nodeName = QStringLiteral("node%1").arg(node);
    ref.portName = name;
    ref.channel = channel;
    return ref;
}

static QJsonArray arrayOf(const QVector<double> &values)
{
    QJsonArray out;
    for (double v : values)
        out.append(v);
    return out;
}

static QString canonicalJson(const QJsonObject &object)
{
    return QString::fromUtf8(QJsonDocument(object).toJson(QJsonDocument::Compact));
}

static QJsonObject fixture(const char *text)
{
    const QJsonDocument document = QJsonDocument::fromJson(QByteArray(text));
    CHECK(document.isObject(), "graph event fixture parses as an object");
    return document.object();
}

static void checkGraphEventParity(QJSEngine &engine, const GraphEvent &event, const QJsonObject &fixture,
                                  const char *name)
{
    const QString expected = canonicalJson(fixture);
    const QString external = canonicalJson(graphEventToJsonObject(event));
    const QJsonValue fromJs = QJsonValue::fromVariant(graphEventToJsValue(&engine, event).toVariant());
    const QString bridge = canonicalJson(fromJs.toObject());
    const QByteArray label = QByteArray(name);
    CHECK(external == expected, (label + " external JSON parity").constData());
    CHECK(bridge == expected, (label + " bridge QJSValue parity").constData());
}

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);

    // --- pairing: stereo suffixes ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_FL")), port(1, 11, QStringLiteral("output_FR"))},
                                    {port(2, 20, QStringLiteral("playback_FL")), port(2, 21, QStringLiteral("playback_FR"))});
        CHECK(p.pairs.size() == 2 && p.refused.isEmpty(), "stereo suffix pairing");
        CHECK(p.pairs[0].output.portId == 10 && p.pairs[0].input.portId == 20, "FL pairs FL");
        CHECK(p.pairs[1].output.portId == 11 && p.pairs[1].input.portId == 21, "FR pairs FR");
    }
    // --- pairing: explicit channel metadata beats names ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("capture_1"), QStringLiteral("FL")),
                                     port(1, 11, QStringLiteral("capture_2"), QStringLiteral("FR"))},
                                    {port(2, 20, QStringLiteral("playback_1"), QStringLiteral("FrontLeft")),
                                     port(2, 21, QStringLiteral("playback_2"), QStringLiteral("FrontRight"))});
        CHECK(p.pairs.size() == 2, "channel metadata pairing across spellings");
    }
    // --- pairing: mono solo with no keys is the unambiguous one-to-one ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_1"))}, {port(2, 20, QStringLiteral("input_1"))});
        CHECK(p.pairs.size() == 1 && p.refused.isEmpty(), "solo unnumbered pairing");
    }
    // --- pairing: suffix on one side only refuses, never guesses ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_1"))},
                                    {port(2, 20, QStringLiteral("playback_FL"))});
        CHECK(p.pairs.isEmpty() && p.refused.size() == 2, "one-sided suffix refuses both ports");
    }
    // --- pairing: missing channel refuses that port only ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_FL")), port(1, 11, QStringLiteral("output_FR"))},
                                    {port(2, 20, QStringLiteral("playback_FL"))});
        CHECK(p.pairs.size() == 1 && p.refused.size() == 1, "partial pairing refuses the unmatched channel");
        CHECK(!p.refused[0].reason.isEmpty(), "refusal names its reason");
    }
    CHECK(pairPossible({port(1, 10, QStringLiteral("output_FL"))}, {port(2, 20, QStringLiteral("playback_FR"))}) == false,
          "pairPossible false for disjoint channels");
    CHECK(channelKeyFor(port(1, 10, QStringLiteral("capture_82"))) == QStringLiteral("82"), "numeric suffix key");

    // --- equalizer: ladder shape ---
    CHECK(frequenciesFor(32).size() == 32 && frequenciesFor(32).first() == 16 && frequenciesFor(32).last() == 20000,
          "ISO ladder endpoints");
    CHECK(frequenciesFor(32)[3] == 31.5, "ISO ladder keeps 31.5");
    CHECK(std::abs(autoQualities(32).first() - 4.34) < 0.01, "auto Q at 32 bands");
    CHECK(flatLadder(32).size() == 32, "flat ladder size");
    CHECK(clampGain(99) == 24 && clampGain(-99) == -24 && clampGain(1.24) == 1.0 && clampGain(1.26) == 1.5,
          "gain snap and clamp");
    CHECK(clampLimiter(3) == 0 && clampLimiter(-30) == -24, "limiter range");
    CHECK(std::abs(preampLinear(0) - 1) < 1e-9 && std::abs(limiterAmplitude(-6) - 0.5011872) < 1e-6,
          "linear conversions");

    // --- equalizer: sorting repairs a shuffled ladder ---
    {
        QJsonArray bands{1.0, 2.0};
        QJsonArray freqs{200.0, 16.0};
        QJsonArray quals{4.3, 4.3};
        // Pad to a valid 32-band document with defaults elsewhere.
        for (int i = 2; i < 32; ++i) {
            bands.append(0.0);
            freqs.append(frequenciesFor(32)[i]);
            quals.append(4.34);
        }
        const Ladder sorted = sortLadder(bands, freqs, quals);
        CHECK(sorted.frequencies.first() == 16 && sorted.bands.first() == 2.0, "sortLadder orders by frequency");
        bool keptWithGain = false;
        for (int i = 0; i < sorted.frequencies.size(); ++i) {
            if (sorted.frequencies[i] == 200 && sorted.bands[i] == 1.0)
                keptWithGain = true;
        }
        CHECK(keptWithGain, "sortLadder keeps the retuned band with its gain");
    }

    // --- equalizer: preset validation (the cases that must refuse) ---
    {
        QJsonObject doc;
        doc.insert(QStringLiteral("version"), 1);
        CHECK(!parsePreset(doc).ok, "preset without bands refuses");
        doc.insert(QStringLiteral("bands"), arrayOf(flatLadder(32)));
        doc.insert(QStringLiteral("frequencies"), arrayOf(frequenciesFor(32)));
        doc.insert(QStringLiteral("qualities"), arrayOf(autoQualities(32)));
        PresetCurve curve = parsePreset(doc);
        CHECK(curve.ok && curve.ladder.bands.size() == 32, "flat preset validates");
        doc.insert(QStringLiteral("version"), 2);
        CHECK(!parsePreset(doc).ok, "unsupported version refuses");
        doc.remove(QStringLiteral("version"));
        QJsonArray bad = arrayOf(flatLadder(32));
        bad[3] = 99.0;
        doc.insert(QStringLiteral("bands"), bad);
        CHECK(!parsePreset(doc).ok, "out-of-range gain refuses");
        QJsonArray shortBands = arrayOf(flatLadder(16));
        doc.insert(QStringLiteral("bands"), shortBands);
        CHECK(!parsePreset(doc).ok, "short bands refuse");
        doc.insert(QStringLiteral("bands"), arrayOf(flatLadder(32)));
        doc.insert(QStringLiteral("limiter"), 2.0);
        CHECK(!parsePreset(doc).ok, "limiter above 0 refuses");
    }

    // --- equalizer: preset round trip is stable ---
    {
        Ladder ladder{flatLadder(32), frequenciesFor(32), autoQualities(32)};
        ladder.bands[5] = 3.5;
        const QString text = presetDocument(ladder, -3.0, 1.5);
        const PresetCurve back = parsePresetText(text);
        CHECK(back.ok, "preset document revalidates");
        CHECK(back.ladder.bands[5] == 3.5 && back.limiter == -3.0 && back.preamp == 1.5, "preset round trip values");
        CHECK(sameLadder(back.ladder, ladder), "sameLadder after round trip");
        const QJsonDocument parsed = QJsonDocument::fromJson(text.toUtf8());
        CHECK(parsed.object().value(QStringLiteral("version")).toInt() == 1, "preset version is 1");
    }

    // --- equalizer: names and favorites ---
    CHECK(presetId(QStringLiteral("  My Preset.json ")) == QStringLiteral("My Preset"), "presetId trims suffix");
    CHECK(presetId(QStringLiteral("../evil")).isEmpty(), "presetId refuses separators");
    CHECK(presetId(QStringLiteral(".hidden")).isEmpty(), "presetId refuses leading dot");
    CHECK(presetFromFileName(QStringLiteral("Rock.json")) == QStringLiteral("Rock"), "presetFromFileName");
    CHECK(presetFromFileName(QStringLiteral("notes.txt")).isEmpty(), "presetFromFileName refuses non-json");
    {
        QJsonArray favs{QStringLiteral("b"), QStringLiteral("A"), QStringLiteral("b"), 3.0};
        const QStringList normalized = normalizeFavorites(favs);
        CHECK(normalized.size() == 2 && normalized[0] == QStringLiteral("A"), "favorites dedupe and sort");
    }

    // --- equalizer: chain config shape ---
    {
        Ladder ladder{flatLadder(32), frequenciesFor(32), autoQualities(32)};
        ladder.bands[0] = 2.0;
        const QString enabled = chainConfig(QStringLiteral("alsa_output.test"), ladder, true, -6.0, 0.0);
        CHECK(enabled.contains(QStringLiteral("name = b0L")) && enabled.contains(QStringLiteral("label = clamp"))
                  && enabled.contains(QStringLiteral("label = linear")),
              "chain config carries biquads, clamp and linear stages");
        CHECK(enabled.contains(QStringLiteral("vibranium_eq")) && enabled.contains(QStringLiteral("alsa_output.test")),
              "chain config names the sink and target");
        CHECK(!enabled.contains(QStringLiteral("filter.smart.disabled")), "enabled chain has no disabled marker");
        const QString disabled = chainConfig(QStringLiteral("alsa_output.test"), ladder, false, 0.0, 0.0);
        CHECK(disabled.contains(QStringLiteral("filter.smart.disabled = true")), "disabled chain bakes the power off");
        CHECK(enabled.contains(QStringLiteral("\"Gain\" = 2.00")), "chain config bakes band gain");
        CHECK(enabled.contains(QStringLiteral("\"Max\" = 0.501187")), "chain config bakes limiter ceiling");
    }

    // --- equalizer: resample keeps the shape ---
    {
        const QVector<double> out = resample(arrayOf(flatLadder(32)), 10);
        CHECK(out.size() == 10, "resample to 10 bands");
    }

    // --- graph events: fixture parity through both typed adapters ---
    {
        QJSEngine engine;
        const QJsonObject nodeFixture = fixture(R"({
            "ref":"1:42:1","id":42,
            "properties":{"media.class":"Audio/Sink","node.name":"alsa_output.test"},
            "name":"alsa_output.test","description":"Test Output","mediaClass":"Audio/Sink",
            "state":2,"volumeKnown":true,"volume":0.75,"muted":false,
            "channelVolumes":[0.5,0.75],"channelMap":[3,4],
            "channelNames":["FrontCenter","FrontLeft"],"targetRef":"1:9:1"
        })");
        const QJsonObject deviceFixture = fixture(R"({
            "ref":"1:20:1","id":20,
            "properties":{"device.description":"Test Output","device.name":"alsa_output.test"},
            "name":"alsa_output.test","description":"Test Output",
            "currentProfile":0,"currentProfileName":"output:analog-stereo",
            "profiles":[{"index":0,"name":"output:analog-stereo","description":"Analog Stereo",
                          "priority":100,"available":true,"sinks":1,"sources":0}],
            "routes":[{"index":1,"direction":1,"device":5,"name":"analog-output",
                        "description":"Analog","priority":50,"available":true,"profile":0}],
            "currentRoutes":[1]
        })");
        const QJsonObject portFixture = fixture(R"({
            "ref":"1:50:1","id":50,"nodeId":42,"nodeRef":"1:42:1","direction":"output",
            "name":"out_FL","channel":"FL",
            "properties":{"audio.channel":"FL","port.name":"out_FL"}
        })");
        const QJsonObject linkFixture = fixture(R"({
            "ref":"1:60:1","id":60,
            "outputNodeId":42,"outputNodeRef":"1:42:1","outputPortId":50,
            "inputNodeId":43,"inputNodeRef":"1:43:1","inputPortId":51,
            "outputPortRef":"1:50:1","inputPortRef":"1:51:1","state":3,"owner":"loopback"
        })");

        GraphNode node;
        node.ref = QStringLiteral("1:42:1");
        node.id = 42;
        node.properties.insert(QStringLiteral("media.class"), QStringLiteral("Audio/Sink"));
        node.properties.insert(QStringLiteral("node.name"), QStringLiteral("alsa_output.test"));
        node.name = QStringLiteral("alsa_output.test");
        node.description = QStringLiteral("Test Output");
        node.mediaClass = QStringLiteral("Audio/Sink");
        node.state = 2;
        node.volumeKnown = true;
        node.volume = 0.75;
        node.channelVolumes = {0.5, 0.75};
        node.channelMap = {3, 4};
        node.channelNames = {QStringLiteral("FrontCenter"), QStringLiteral("FrontLeft")};
        node.targetRef = QStringLiteral("1:9:1");
        node.hasTargetRef = true;

        GraphDevice device;
        device.ref = QStringLiteral("1:20:1");
        device.id = 20;
        device.properties.insert(QStringLiteral("device.description"), QStringLiteral("Test Output"));
        device.properties.insert(QStringLiteral("device.name"), QStringLiteral("alsa_output.test"));
        device.name = QStringLiteral("alsa_output.test");
        device.description = QStringLiteral("Test Output");
        device.currentProfile = 0;
        device.currentProfileName = QStringLiteral("output:analog-stereo");
        GraphProfile profile;
        profile.index = 0;
        profile.name = QStringLiteral("output:analog-stereo");
        profile.description = QStringLiteral("Analog Stereo");
        profile.priority = 100;
        profile.available = true;
        profile.sinks = 1;
        device.profiles.append(profile);
        GraphRoute route;
        route.index = 1;
        route.direction = 1;
        route.device = 5;
        route.name = QStringLiteral("analog-output");
        route.description = QStringLiteral("Analog");
        route.priority = 50;
        route.available = true;
        route.profile = 0;
        device.routes.append(route);
        device.currentRoutes = {1};

        GraphPort port;
        port.ref = QStringLiteral("1:50:1");
        port.id = 50;
        port.nodeId = 42;
        port.nodeRef = QStringLiteral("1:42:1");
        port.direction = QStringLiteral("output");
        port.name = QStringLiteral("out_FL");
        port.channel = QStringLiteral("FL");
        port.properties.insert(QStringLiteral("audio.channel"), QStringLiteral("FL"));
        port.properties.insert(QStringLiteral("port.name"), QStringLiteral("out_FL"));

        GraphLink link;
        link.ref = QStringLiteral("1:60:1");
        link.id = 60;
        link.outputNodeId = 42;
        link.outputNodeRef = QStringLiteral("1:42:1");
        link.outputPortId = 50;
        link.inputNodeId = 43;
        link.inputNodeRef = QStringLiteral("1:43:1");
        link.inputPortId = 51;
        link.outputPortRef = QStringLiteral("1:50:1");
        link.inputPortRef = QStringLiteral("1:51:1");
        link.state = 3;
        link.owner = QStringLiteral("loopback");
        link.hasOwner = true;

        GraphEvent snapshot;
        snapshot.kind = GraphEventKind::Snapshot;
        snapshot.ready = true;
        snapshot.epoch = 7;
        snapshot.nodes.append(node);
        snapshot.devices.append(device);
        snapshot.ports.append(port);
        snapshot.links.append(link);
        snapshot.defaultSinkName = QStringLiteral("alsa_output.test");
        snapshot.defaultSourceName = QStringLiteral("mic");
        snapshot.configuredSinkName = QStringLiteral("alsa_output.test");
        snapshot.configuredSourceName = QStringLiteral("mic");
        QJsonObject snapshotFixture{
            {QStringLiteral("event"), QStringLiteral("graphSnapshot")},
            {QStringLiteral("ready"), true},
            {QStringLiteral("epoch"), 7.0},
            {QStringLiteral("nodes"), QJsonArray{nodeFixture}},
            {QStringLiteral("devices"), QJsonArray{deviceFixture}},
            {QStringLiteral("ports"), QJsonArray{portFixture}},
            {QStringLiteral("links"), QJsonArray{linkFixture}},
            {QStringLiteral("defaultSinkName"), QStringLiteral("alsa_output.test")},
            {QStringLiteral("defaultSourceName"), QStringLiteral("mic")},
            {QStringLiteral("configuredSinkName"), QStringLiteral("alsa_output.test")},
            {QStringLiteral("configuredSourceName"), QStringLiteral("mic")},
        };
        checkGraphEventParity(engine, snapshot, snapshotFixture, "graphSnapshot");

        GraphEvent state;
        state.kind = GraphEventKind::State;
        state.state = QStringLiteral("disconnected");
        state.message = QStringLiteral("gone");
        checkGraphEventParity(engine, state,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("graphState")},
                                          {QStringLiteral("state"), QStringLiteral("disconnected")},
                                          {QStringLiteral("message"), QStringLiteral("gone")}},
                              "graphState");

        GraphEvent nodeAdded;
        nodeAdded.kind = GraphEventKind::NodeAdded;
        nodeAdded.node = node;
        checkGraphEventParity(engine, nodeAdded,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("nodeAdded")},
                                          {QStringLiteral("node"), nodeFixture}},
                              "nodeAdded");
        GraphEvent nodeChanged = nodeAdded;
        nodeChanged.kind = GraphEventKind::NodeChanged;
        checkGraphEventParity(engine, nodeChanged,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("nodeChanged")},
                                          {QStringLiteral("node"), nodeFixture}},
                              "nodeChanged");
        GraphEvent nodeRemoved;
        nodeRemoved.kind = GraphEventKind::NodeRemoved;
        nodeRemoved.hasId = true;
        nodeRemoved.id = 42;
        checkGraphEventParity(engine, nodeRemoved,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("nodeRemoved")},
                                          {QStringLiteral("id"), 42.0}},
                              "nodeRemoved");

        GraphEvent nodeParams;
        nodeParams.kind = GraphEventKind::NodeParams;
        nodeParams.hasId = true;
        nodeParams.ref = node.ref;
        nodeParams.id = node.id;
        nodeParams.volumeKnown = true;
        nodeParams.volume = 0.75;
        nodeParams.muted = true;
        nodeParams.channelVolumes = {0.5, 0.75};
        nodeParams.channelMap = {3, 4};
        QJsonObject nodeParamsFixture{
            {QStringLiteral("event"), QStringLiteral("nodeParams")},
            {QStringLiteral("ref"), QStringLiteral("1:42:1")},
            {QStringLiteral("id"), 42.0},
            {QStringLiteral("volumeKnown"), true},
            {QStringLiteral("volume"), 0.75},
            {QStringLiteral("muted"), true},
            {QStringLiteral("channelVolumes"), QJsonArray{0.5, 0.75}},
            {QStringLiteral("channelMap"), QJsonArray{3, 4}},
        };
        CHECK([&] {
            quint32 id = 0;
            return graphEventHasId(nodeParams, id) && id == 42;
        }(), "nodeParams exposes its node id for pending routing");
        checkGraphEventParity(engine, nodeParams, nodeParamsFixture, "nodeParams");

        GraphEvent deviceAdded;
        deviceAdded.kind = GraphEventKind::DeviceAdded;
        deviceAdded.device = device;
        checkGraphEventParity(engine, deviceAdded,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("deviceAdded")},
                                          {QStringLiteral("device"), deviceFixture}},
                              "deviceAdded");
        GraphEvent deviceChanged = deviceAdded;
        deviceChanged.kind = GraphEventKind::DeviceChanged;
        checkGraphEventParity(engine, deviceChanged,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("deviceChanged")},
                                          {QStringLiteral("device"), deviceFixture}},
                              "deviceChanged");
        GraphEvent deviceRemoved;
        deviceRemoved.kind = GraphEventKind::DeviceRemoved;
        deviceRemoved.hasId = true;
        deviceRemoved.id = 20;
        checkGraphEventParity(engine, deviceRemoved,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("deviceRemoved")},
                                          {QStringLiteral("id"), 20.0}},
                              "deviceRemoved");

        GraphEvent portAdded;
        portAdded.kind = GraphEventKind::PortAdded;
        portAdded.port = port;
        checkGraphEventParity(engine, portAdded,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("portAdded")},
                                          {QStringLiteral("port"), portFixture}},
                              "portAdded");
        GraphEvent portChanged = portAdded;
        portChanged.kind = GraphEventKind::PortChanged;
        checkGraphEventParity(engine, portChanged,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("portChanged")},
                                          {QStringLiteral("port"), portFixture}},
                              "portChanged");
        GraphEvent portRemoved;
        portRemoved.kind = GraphEventKind::PortRemoved;
        portRemoved.hasId = true;
        portRemoved.id = 50;
        checkGraphEventParity(engine, portRemoved,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("portRemoved")},
                                          {QStringLiteral("id"), 50.0}},
                              "portRemoved");

        GraphEvent linkAdded;
        linkAdded.kind = GraphEventKind::LinkAdded;
        linkAdded.link = link;
        checkGraphEventParity(engine, linkAdded,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("linkAdded")},
                                          {QStringLiteral("link"), linkFixture}},
                              "linkAdded");
        GraphLink unowned = link;
        unowned.owner.clear();
        unowned.hasOwner = false;
        QJsonObject unownedFixture = linkFixture;
        unownedFixture.remove(QStringLiteral("owner"));
        GraphEvent linkChanged;
        linkChanged.kind = GraphEventKind::LinkChanged;
        linkChanged.link = unowned;
        checkGraphEventParity(engine, linkChanged,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("linkChanged")},
                                          {QStringLiteral("link"), unownedFixture}},
                              "linkChanged without owner");
        GraphEvent linkRemoved;
        linkRemoved.kind = GraphEventKind::LinkRemoved;
        linkRemoved.hasId = true;
        linkRemoved.id = 60;
        linkRemoved.owner = QStringLiteral("loopback");
        linkRemoved.ref = QStringLiteral("1:60:1");
        checkGraphEventParity(engine, linkRemoved,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("linkRemoved")},
                                          {QStringLiteral("id"), 60.0},
                                          {QStringLiteral("owner"), QStringLiteral("loopback")},
                                          {QStringLiteral("ref"), QStringLiteral("1:60:1")}},
                              "linkRemoved");

        GraphEvent clientAdded;
        clientAdded.kind = GraphEventKind::ClientAdded;
        clientAdded.hasId = true;
        clientAdded.id = 99;
        checkGraphEventParity(engine, clientAdded,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("clientAdded")},
                                          {QStringLiteral("id"), 99.0}},
                              "clientAdded");

        GraphEvent metadataChanged;
        metadataChanged.kind = GraphEventKind::MetadataChanged;
        metadataChanged.metadataName = QStringLiteral("default");
        metadataChanged.subject = 42;
        metadataChanged.key = QStringLiteral("target.object");
        metadataChanged.value = QStringLiteral("9");
        checkGraphEventParity(engine, metadataChanged,
                              QJsonObject{{QStringLiteral("event"), QStringLiteral("metadataChanged")},
                                          {QStringLiteral("metadataName"), QStringLiteral("default")},
                                          {QStringLiteral("subject"), 42.0},
                                          {QStringLiteral("key"), QStringLiteral("target.object")},
                                          {QStringLiteral("value"), QStringLiteral("9")}},
                              "metadataChanged");

        const QJsonObject eqFixture{{"event", QStringLiteral("eqState")}, {"live", true}};
        CHECK(canonicalJson(serviceEventToJsonObject(AudioEvent::fromEqState({{"live", true}})))
                  == canonicalJson(eqFixture),
              "eqState external boundary keeps its event name");
    }

    std::printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
